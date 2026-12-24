import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Mission Board Derived State & Activity Coalescing Logic

public enum OrbitBoardDerivedStateLogic {
    public struct CoalescedActivityItem: Identifiable, Equatable, Sendable {
        public var id: UInt64 { leadEvent.seq }
        public let leadEvent: FfiWorkspaceEvent
        public let count: Int
        public let distinctFiles: [String]

        public init(leadEvent: FfiWorkspaceEvent, count: Int, distinctFiles: [String]) {
            self.leadEvent = leadEvent
            self.count = count
            self.distinctFiles = distinctFiles
        }
    }

    public struct Snapshot: Equatable, Sendable {
        public let peers: [FfiAgentCard]
        public let activeConflicts: [FfiWorkspaceEvent]
        public let touchedFiles: [String]
        public let sortedRecentEvents: [FfiWorkspaceEvent]
        public let coalescedEvents: [CoalescedActivityItem]

        public init(
            peers: [FfiAgentCard] = [],
            activeConflicts: [FfiWorkspaceEvent] = [],
            touchedFiles: [String] = [],
            sortedRecentEvents: [FfiWorkspaceEvent] = [],
            coalescedEvents: [CoalescedActivityItem] = []
        ) {
            self.peers = peers
            self.activeConflicts = activeConflicts
            self.touchedFiles = touchedFiles
            self.sortedRecentEvents = sortedRecentEvents
            self.coalescedEvents = coalescedEvents
        }
    }

    /// Coalesces consecutive workspace events emitted by the same actor with the same event kind
    /// so bursts of file edits or board updates render as a single calm row with a `×N` count.
    public static func coalesceActivityEvents(_ sortedEvents: [FfiWorkspaceEvent]) -> [CoalescedActivityItem] {
        guard !sortedEvents.isEmpty else { return [] }
        var groups: [CoalescedActivityItem] = []

        var idx = 0
        while idx < sortedEvents.count {
            let lead = sortedEvents[idx]
            let leadActor = actorIdentity(for: lead)
            var count = 1
            var files: [String] = []
            if let f = lead.filePath, !f.isEmpty {
                files.append(f)
            }

            var probe = idx + 1
            while probe < sortedEvents.count {
                let next = sortedEvents[probe]
                let nextActor = actorIdentity(for: next)
                guard next.kind == lead.kind,
                      !leadActor.isEmpty,
                      nextActor == leadActor,
                      lead.kind != .conflictWarning else
                {
                    break
                }
                count += 1
                if let f = next.filePath, !f.isEmpty, !files.contains(f) {
                    files.append(f)
                }
                probe += 1
            }

            groups.append(
                CoalescedActivityItem(
                    leadEvent: lead,
                    count: count,
                    distinctFiles: files
                )
            )
            idx = probe
        }

        return groups
    }

    private static func actorIdentity(for event: FfiWorkspaceEvent) -> String {
        if let handle = event.agentHandle?.trimmingCharacters(in: .whitespacesAndNewlines), !handle.isEmpty {
            return "handle:\(handle)"
        }
        if let aid = event.agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !aid.isEmpty {
            return "agent:\(aid)"
        }
        return ""
    }

    public static func derive(
        workspaceId: String,
        agents: [FfiAgentCard],
        events: [FfiWorkspaceEvent]
    ) -> Snapshot {
        guard !workspaceId.isEmpty else { return Snapshot() }

        let peers = agents
            .filter { $0.archivedAtRfc3339 == nil && $0.workspaceId == workspaceId }
            .sorted { $0.updatedAtRfc3339 > $1.updatedAtRfc3339 }

        var resolvedSeqByPath: [String: UInt64] = [:]
        var latestWarningByPath: [String: FfiWorkspaceEvent] = [:]
        for ev in events {
            let key = OrbitPathLogic.normalizePath(ev.filePath ?? ev.summary)
            switch ev.kind {
            case .conflictResolved:
                resolvedSeqByPath[key] = max(resolvedSeqByPath[key] ?? 0, ev.seq)
            case .conflictWarning:
                if let prev = latestWarningByPath[key], prev.seq > ev.seq {
                    continue
                }
                latestWarningByPath[key] = ev
            default:
                break
            }
        }
        let activeConflicts = latestWarningByPath.compactMap { key, ev in
            let resolvedSeq = resolvedSeqByPath[key] ?? 0
            return ev.seq > resolvedSeq ? ev : nil
        }.sorted { $0.seq > $1.seq }

        let sortedAll = events.sorted { $0.seq > $1.seq }
        var seen = Set<String>()
        var touchedFiles: [String] = []
        for ev in sortedAll {
            guard let path = ev.filePath, !path.isEmpty else { continue }
            if seen.insert(path).inserted {
                touchedFiles.append(path)
                if touchedFiles.count >= 24 { break }
            }
        }

        let recentSlice = Array(sortedAll.prefix(60))
        let coalesced = Array(coalesceActivityEvents(recentSlice).prefix(32))

        return Snapshot(
            peers: peers,
            activeConflicts: activeConflicts,
            touchedFiles: touchedFiles,
            sortedRecentEvents: Array(sortedAll.prefix(40)),
            coalescedEvents: coalesced
        )
    }
}

// MARK: - Mission Board Workbench View (`BOARD.md`, Reactive Scoped Store Binding)

enum OrbitBoardViewMode: String, CaseIterable, Hashable {
    case structured
    case markdown
}

struct OrbitMacWorkspaceBoardWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.tab = tab
        self.paneSlot = paneSlot
    }

    @Environment(\.colorScheme) var colorScheme
    @State var viewMode: OrbitBoardViewMode = .structured
    @State var boardDraft: String = ""
    @State var hasUnsavedBoardDraft: Bool = false
    @State var loadedRevision: UInt64? = nil
    @State var hasCasConflict: Bool = false
    @State var serverConflictRevision: UInt64? = nil
    @State var isSavingBoard: Bool = false

    @State var cachedParsedBoard = OrbitParsedBoardDocument(extractedGoal: nil, sections: [])
    @State var cachedDerived = OrbitBoardDerivedStateLogic.Snapshot()

    @State var isEditingTitle: Bool = false
    @State var titleDraft: String = ""
    @State var isEditingGoal: Bool = false
    @State var goalDraft: String = ""

    @State var isResetSheetOpen: Bool = false
    @State var resetNewGoalDraft: String = ""
    @State var resetKeepNotesDraft: String = ""

    @State var isActivityExpanded: Bool = true

    var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    var resolvedHostId: String {
        scopeContext.hostId
    }

    var resolvedWorkspaceId: String {
        scopeContext.workspaceId ?? store.resolveWorkspaceId(
            hostId: scopeContext.hostId,
            agentId: scopeContext.agentId,
            cwd: scopeContext.validCwd
        ) ?? ""
    }

    var activeWorkspace: FfiWorkspaceSummary? {
        let hid = resolvedHostId
        let wid = resolvedWorkspaceId
        guard !hid.isEmpty, !wid.isEmpty else { return nil }
        return store.fleet.hostDetailsById[hid]?.workspaces.first(where: { $0.workspaceId == wid })
    }

    var workspaceEvents: [FfiWorkspaceEvent] {
        let hid = resolvedHostId
        let wid = resolvedWorkspaceId
        guard !hid.isEmpty, !wid.isEmpty else { return [] }
        return store.fleet.hostDetailsById[hid]?.workspaceEvents[wid] ?? []
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = resolvedHostId
        let workspaceId = resolvedWorkspaceId
        let board = store.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
        let boardPhase = store.workspaceBoardPhase(hostId: hostId, workspaceId: workspaceId)
        let isBoardDirty = hasUnsavedBoardDraft && boardDraft != (board?.content ?? "")
        let hostDetail = store.fleet.hostDetailsById[hostId]
        let boardParseKey = "\(hostId)::\(workspaceId)::\(board?.revision ?? 0)::\(board?.content.utf8.count ?? 0)"
        let derivedStateKey = "\(hostId)::\(workspaceId)::\(hostDetail?.revision ?? 0)::\(workspaceEvents.count)"

        VStack(spacing: 0) {
            boardHeader(
                palette: palette,
                hostId: hostId,
                workspaceId: workspaceId,
                board: board,
                isBoardDirty: isBoardDirty
            )

            if hasCasConflict {
                casConflictBanner(
                    palette: palette,
                    hostId: hostId,
                    workspaceId: workspaceId,
                    board: board
                )
                OrbitMacHairline()
            }

            if workspaceId.isEmpty {
                OrbitInspectorStateView(
                    kind: .empty,
                    systemImage: "rectangle.3.group",
                    title: OrbitL10n.tr("No Mission Workspace bound"),
                    message: OrbitL10n.tr("Open a project session inside a Mission Workspace to collaborate on BOARD.md."),
                    palette: palette
                )
            } else if boardPhase == .loading && board == nil {
                OrbitInspectorStateView(
                    kind: .loading,
                    title: OrbitL10n.tr("Loading BOARD.md…"),
                    palette: palette
                )
            } else if viewMode == .markdown {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text(isBoardDirty ? OrbitL10n.tr("Unsaved changes") : OrbitL10n.tr("Editing BOARD.md"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isBoardDirty ? palette.warning : palette.fgMuted)
                        Spacer()
                        Button(OrbitL10n.tr("Cancel")) {
                            boardDraft = board?.content ?? ""
                            loadedRevision = board?.revision
                            hasUnsavedBoardDraft = false
                            hasCasConflict = false
                            viewMode = .structured
                        }
                        .controlSize(.small)

                        Button(isSavingBoard ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save")) {
                            Task { @MainActor in
                                await saveBoardWithCas(
                                    hostId: hostId,
                                    workspaceId: workspaceId,
                                    forceOverwrite: false
                                )
                            }
                        }
                        .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                        .disabled(isSavingBoard || !isBoardDirty)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(palette.elevated)
                    OrbitMacHairline()

                    TextEditor(
                        text: Binding(
                            get: { boardDraft },
                            set: { next in
                                boardDraft = next
                                hasUnsavedBoardDraft = (next != (board?.content ?? ""))
                            }
                        )
                    )
                    .font(.system(size: max(11, preferences.density.codeFontSize), design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .background(palette.code)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        missionGoalCard(
                            palette: palette,
                            hostId: hostId,
                            workspaceId: workspaceId,
                            goal: activeWorkspace?.missionGoal ?? cachedParsedBoard.extractedGoal ?? ""
                        )

                        if !cachedDerived.activeConflicts.isEmpty {
                            conflictAlertsSection(
                                palette: palette,
                                hostId: hostId,
                                workspaceId: workspaceId,
                                conflicts: cachedDerived.activeConflicts
                            )
                        }

                        if cachedParsedBoard.sections.isEmpty {
                            OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                                HStack(spacing: 8) {
                                    Text(OrbitL10n.tr("No structured BOARD.md entries yet."))
                                        .font(.system(size: 13))
                                        .foregroundStyle(palette.fgMuted)
                                    Spacer()
                                    Button(OrbitL10n.tr("Edit Markdown")) {
                                        if !hasUnsavedBoardDraft {
                                            boardDraft = board?.content ?? ""
                                            loadedRevision = board?.revision
                                        }
                                        viewMode = .markdown
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(12)
                            }
                        } else {
                            ForEach(cachedParsedBoard.sections) { section in
                                OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(spacing: 6) {
                                            Image(systemName: iconForBoardSection(section.kind))
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(palette.fgSecondary)
                                            Text(section.displayTitle)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(palette.fgPrimary)
                                            Spacer()
                                        }
                                        OrbitInspectorAsyncMarkdownView(
                                            markdown: section.markdown,
                                            density: preferences.density,
                                            compact: true,
                                            store: store,
                                            cacheKey: "board::\(workspaceId)::r\(board?.revision ?? 0)::\(section.id)",
                                            scope: scopeContext,
                                            preferLightweightTables: true
                                        )
                                    }
                                    .padding(12)
                                }
                            }
                        }

                        activePeersSection(
                            palette: palette,
                            hostId: hostId,
                            workspaceId: workspaceId,
                            peers: cachedDerived.peers
                        )

                        if !cachedDerived.touchedFiles.isEmpty {
                            touchedFilesSection(palette: palette, files: cachedDerived.touchedFiles)
                        }

                        activityFeedSection(
                            palette: palette,
                            totalCount: workspaceEvents.count,
                            coalescedEvents: cachedDerived.coalescedEvents
                        )
                    }
                    .padding(12)
                    .background(OrbitMacMarkdownScrollViewBridge().allowsHitTesting(false))
                }
                .background(palette.drawer)
            }
        }
        .sheet(isPresented: $isResetSheetOpen) {
            resetBoardSheet(palette: palette, hostId: hostId, workspaceId: workspaceId)
        }
        .onChange(of: boardParseKey, initial: true) { _, _ in
            let currentBoard = store.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
            cachedParsedBoard = OrbitBoardParser.parse(currentBoard?.content ?? "")
            // Never clobber an unsaved user draft when toggling Cards ↔ Markdown or receiving server refreshes.
            if !hasUnsavedBoardDraft {
                boardDraft = currentBoard?.content ?? ""
                loadedRevision = currentBoard?.revision
            }
        }
        .onChange(of: derivedStateKey, initial: true) { _, _ in
            cachedDerived = OrbitBoardDerivedStateLogic.derive(
                workspaceId: workspaceId,
                agents: store.fleet.hostDetailsById[hostId]?.agents ?? [],
                events: workspaceEvents
            )
        }
        .task(id: "\(hostId)::\(workspaceId)") {
            guard !hostId.isEmpty, !workspaceId.isEmpty else { return }
            hasCasConflict = false
            hasUnsavedBoardDraft = false
            isEditingTitle = false
            isEditingGoal = false
            let initialBoard = store.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
            boardDraft = initialBoard?.content ?? ""
            loadedRevision = initialBoard?.revision
            store.requestWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
            await fetchWorkspaceEventsScoped(hostId: hostId, workspaceId: workspaceId)
        }
    }

    // MARK: - Single 36pt Quiet Header (Zero Resting Refresh Button)

    @ViewBuilder
    private func boardHeader(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String,
        board: FfiWorkspaceBoardSnapshot?,
        isBoardDirty: Bool
    ) -> some View {
        let modeBinding = Binding<OrbitBoardViewMode>(
            get: { viewMode },
            set: { next in
                if next == .markdown && viewMode != .markdown && !hasUnsavedBoardDraft {
                    boardDraft = board?.content ?? ""
                    loadedRevision = board?.revision
                }
                viewMode = next
            }
        )

        OrbitInspectorPaneHeader(palette: palette) {
            if isEditingTitle {
                TextField(OrbitL10n.tr("Workspace title"), text: $titleDraft)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .orbitQuietFieldChrome(palette: palette, height: 24, cornerRadius: 5, horizontalPadding: 6)
                    .frame(minWidth: 72, maxWidth: .infinity)
                    .onSubmit { commitTitleRename(hostId: hostId, workspaceId: workspaceId) }
                    .onExitCommand { isEditingTitle = false }
            } else {
                Text(activeWorkspace?.title ?? "BOARD.md")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                if let rev = board?.revision {
                    Text("r\(rev)")
                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                        .foregroundStyle(palette.fgMuted)
                }

                if isBoardDirty {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)
                }
            }
        } trailing: {
            if isEditingTitle {
                Button(OrbitL10n.tr("Save")) {
                    commitTitleRename(hostId: hostId, workspaceId: workspaceId)
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .fixedSize()

                Button(OrbitL10n.tr("Cancel")) {
                    isEditingTitle = false
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize()
            } else if !workspaceId.isEmpty {
                OrbitInspectorSegmentedControl(
                    options: [
                        (value: OrbitBoardViewMode.structured, label: OrbitL10n.tr("Cards")),
                        (value: OrbitBoardViewMode.markdown, label: OrbitL10n.tr("Markdown")),
                    ],
                    selection: modeBinding,
                    palette: palette
                )

                Menu {
                    if activeWorkspace != nil {
                        Button {
                            titleDraft = activeWorkspace?.title ?? ""
                            isEditingTitle = true
                        } label: {
                            Label(OrbitL10n.tr("Rename Workspace…"), systemImage: "pencil")
                        }
                        Divider()
                    }

                    Button(role: .destructive) {
                        resetNewGoalDraft = activeWorkspace?.missionGoal ?? ""
                        resetKeepNotesDraft = ""
                        isResetSheetOpen = true
                    } label: {
                        Label(OrbitL10n.tr("Reset Board…"), systemImage: "arrow.counterclockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 26, height: 26)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Board Options"))
            }
        }
    }

    @ViewBuilder
    private func casConflictBanner(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String,
        board: FfiWorkspaceBoardSnapshot?
    ) -> some View {
        let infoRow = HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.warning)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(OrbitL10n.tr("BOARD.md CAS Revision Conflict"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Text(
                    OrbitL10n.fmt(
                        "Server advanced to r%llu while editing r%llu.",
                        serverConflictRevision ?? (board?.revision ?? 0),
                        loadedRevision ?? 0
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.fgSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }

        let actionsRow = HStack(spacing: 6) {
            Button(OrbitL10n.tr("Copy Mine")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(boardDraft, forType: .string)
                store.showToast(OrbitL10n.tr("Copied your draft to clipboard"), style: .info)
            }
            .controlSize(.mini)

            Button(OrbitL10n.tr("Reload Latest")) {
                boardDraft = board?.content ?? ""
                loadedRevision = board?.revision
                hasUnsavedBoardDraft = false
                hasCasConflict = false
            }
            .controlSize(.mini)

            Button(OrbitL10n.tr("Overwrite")) {
                Task { @MainActor in
                    await saveBoardWithCas(hostId: hostId, workspaceId: workspaceId, forceOverwrite: true)
                }
            }
            .buttonStyle(OrbitMacProminentCapsuleButtonStyle(tint: palette.warning))
        }
        .fixedSize()

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                infoRow
                Spacer(minLength: 4)
                actionsRow
            }
            VStack(alignment: .leading, spacing: 8) {
                infoRow
                HStack {
                    Spacer(minLength: 0)
                    actionsRow
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.warning.opacity(0.12))
    }

    // MARK: - Scoped Persistence & Mutations

    func fetchWorkspaceEventsScoped(hostId: String, workspaceId: String) async {
        guard let core = store.session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.fetchWorkspaceEvents(hostId: hostId, workspaceId: workspaceId, limit: 60)
        }
        await store.fleet.refreshHostDetail(hostId: hostId, core: core)
    }

    func saveBoardWithCas(hostId: String, workspaceId: String, forceOverwrite: Bool) async {
        guard let core = store.session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        isSavingBoard = true
        defer { isSavingBoard = false }
        let expectedRev: UInt64? = forceOverwrite ? nil : loadedRevision
        let content = boardDraft
        let boardKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: workspaceId)
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateWorkspaceBoardCas(
                    req: FfiUpdateWorkspaceBoardCasRequest(
                        hostId: hostId,
                        workspaceId: workspaceId,
                        content: content,
                        section: nil,
                        expectedRevision: expectedRev,
                        updatedBy: "macos-user"
                    )
                )
            }
            store.workbench.setWorkspaceBoard(outcome.board, forKey: boardKey)
            store.workbench.workspaceBoardPhaseByKey[boardKey] = .loaded
            let activeHost = store.activeScope?.hostId ?? store.activeComposerHostId
            if hostId == activeHost && store.activeWorkspaceId == workspaceId {
                store.activeWorkspaceBoard = outcome.board
            }
            if outcome.conflict {
                hasCasConflict = true
                serverConflictRevision = outcome.board.revision
                store.showToast(OrbitL10n.tr("BOARD.md conflict — choose Reload Latest or Overwrite"), style: .warning)
            } else {
                hasCasConflict = false
                serverConflictRevision = nil
                loadedRevision = outcome.board.revision
                boardDraft = outcome.board.content
                hasUnsavedBoardDraft = false
                viewMode = .structured
                store.showToast(OrbitL10n.tr("Saved BOARD.md"), style: .success)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    func commitTitleRename(hostId: String, workspaceId: String) {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingTitle = false
        guard !trimmed.isEmpty, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        store.renameWorkspace(hostId: hostId, workspaceId: workspaceId, title: trimmed)
    }

    func commitGoalUpdate(hostId: String, workspaceId: String) {
        let trimmed = goalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingGoal = false
        guard let core = store.session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        Task { @MainActor in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.updateWorkspaceGoal(hostId: hostId, workspaceId: workspaceId, goal: trimmed)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Updated mission goal"), style: .success)
        }
    }
}
