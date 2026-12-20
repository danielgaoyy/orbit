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
                      lead.kind != .conflictWarning else {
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

private enum OrbitBoardViewMode: String, CaseIterable, Hashable {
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

    @Environment(\.colorScheme) private var colorScheme
    @State private var viewMode: OrbitBoardViewMode = .structured
    @State private var boardDraft: String = ""
    @State private var loadedRevision: UInt64? = nil
    @State private var hasCasConflict: Bool = false
    @State private var serverConflictRevision: UInt64? = nil
    @State private var isSavingBoard: Bool = false

    @State private var cachedParsedBoard = OrbitParsedBoardDocument(extractedGoal: nil, sections: [])
    @State private var cachedDerived = OrbitBoardDerivedStateLogic.Snapshot()

    @State private var isEditingTitle: Bool = false
    @State private var titleDraft: String = ""
    @State private var isEditingGoal: Bool = false
    @State private var goalDraft: String = ""

    @State private var isResetSheetOpen: Bool = false
    @State private var resetNewGoalDraft: String = ""
    @State private var resetKeepNotesDraft: String = ""

    @State private var isActivityExpanded: Bool = true

    private var scopeContext: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var resolvedHostId: String {
        scopeContext.hostId
    }

    private var resolvedWorkspaceId: String {
        scopeContext.workspaceId ?? store.resolveWorkspaceId(
            hostId: scopeContext.hostId,
            agentId: scopeContext.agentId,
            cwd: scopeContext.validCwd
        ) ?? ""
    }

    private var activeWorkspace: FfiWorkspaceSummary? {
        let hid = resolvedHostId
        let wid = resolvedWorkspaceId
        guard !hid.isEmpty, !wid.isEmpty else { return nil }
        return store.fleet.hostDetailsById[hid]?.workspaces.first(where: { $0.workspaceId == wid })
    }

    private var workspaceEvents: [FfiWorkspaceEvent] {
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
        let isBoardDirty = viewMode == .markdown && boardDraft != (board?.content ?? "")
        let hostDetail = store.fleet.hostDetailsById[hostId]
        let boardParseKey = "\(hostId)::\(workspaceId)::\(board?.revision ?? 0)::\(board?.content.utf8.count ?? 0)::\(board?.content.hashValue ?? 0)"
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
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isSavingBoard || !isBoardDirty)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(palette.elevated)
                    OrbitMacHairline()

                    TextEditor(text: $boardDraft)
                        .font(.system(size: max(12, preferences.density.codeFontSize), design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .background(palette.code)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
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
                                        boardDraft = board?.content ?? ""
                                        loadedRevision = board?.revision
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
                                            scope: scopeContext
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
            if viewMode != .markdown {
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
            isEditingTitle = false
            isEditingGoal = false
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
                if next == .markdown && viewMode != .markdown {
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
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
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
                        .font(.system(size: 12, weight: .medium))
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
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.warning)
            VStack(alignment: .leading, spacing: 1) {
                Text(OrbitL10n.tr("BOARD.md CAS Revision Conflict"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(
                    OrbitL10n.fmt(
                        "Server advanced to r%llu while editing r%llu.",
                        serverConflictRevision ?? (board?.revision ?? 0),
                        loadedRevision ?? 0
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.fgSecondary)
            }
            Spacer(minLength: 4)
            Button(OrbitL10n.tr("Copy Mine")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(boardDraft, forType: .string)
                store.showToast(OrbitL10n.tr("Copied your draft to clipboard"), style: .info)
            }
            .controlSize(.mini)

            Button(OrbitL10n.tr("Reload Latest")) {
                boardDraft = board?.content ?? ""
                loadedRevision = board?.revision
                hasCasConflict = false
            }
            .controlSize(.mini)

            Button(OrbitL10n.tr("Overwrite")) {
                Task { @MainActor in
                    await saveBoardWithCas(hostId: hostId, workspaceId: workspaceId, forceOverwrite: true)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.warning)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.warning.opacity(0.12))
    }

    @ViewBuilder
    private func missionGoalCard(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String,
        goal: String
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "target")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                    Text(OrbitL10n.tr("Mission Goal"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer()
                    if !isEditingGoal {
                        Button(OrbitL10n.tr("Edit")) {
                            goalDraft = goal
                            isEditingGoal = true
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    }
                }

                if isEditingGoal {
                    TextField(OrbitL10n.tr("Describe the shared mission goal…"), text: $goalDraft, axis: .vertical)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2...5)
                        .orbitQuietFieldChrome(
                            palette: palette,
                            height: nil,
                            cornerRadius: 6,
                            horizontalPadding: 8,
                            verticalPadding: 6
                        )
                    HStack(spacing: 6) {
                        Spacer()
                        Button(OrbitL10n.tr("Cancel")) { isEditingGoal = false }
                            .controlSize(.small)
                        Button(OrbitL10n.tr("Save Goal")) {
                            commitGoalUpdate(hostId: hostId, workspaceId: workspaceId)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else {
                    Text(goal.isEmpty ? OrbitL10n.tr("No mission goal set yet. Click Edit to define the shared objective.") : goal)
                        .font(.system(size: 13))
                        .foregroundStyle(goal.isEmpty ? palette.fgMuted : palette.fgSecondary)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func conflictAlertsSection(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String,
        conflicts: [FfiWorkspaceEvent]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(
                    OrbitL10n.fmt("File Conflicts (%d)", conflicts.count),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.danger)
                Spacer()
                if conflicts.count > 1 {
                    Button(OrbitL10n.tr("Mark All Resolved")) {
                        store.resolveWorkspaceConflict(hostId: hostId, workspaceId: workspaceId, filePath: nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            ForEach(conflicts, id: \.seq) { conflict in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let path = conflict.filePath, !path.isEmpty {
                            Text(path)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                        }
                        Text(conflict.summary)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    Spacer(minLength: 6)
                    Button(OrbitL10n.tr("Resolve")) {
                        store.resolveWorkspaceConflict(
                            hostId: hostId,
                            workspaceId: workspaceId,
                            filePath: conflict.filePath
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
                .padding(10)
                .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.danger.opacity(0.28), lineWidth: 0.5)
                )
            }
        }
    }

    @ViewBuilder
    private func activePeersSection(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String,
        peers: [FfiAgentCard]
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        OrbitL10n.fmt("Active Peers (%d)", peers.count),
                        systemImage: "person.2"
                    )
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    Spacer()
                    Button {
                        let cwd = activeWorkspace?.cwd ?? scopeContext.validCwd ?? store.activeCwd
                        store.spawnWorkspacePeer(hostId: hostId, workspaceId: workspaceId, cwd: cwd)
                    } label: {
                        Label(OrbitL10n.tr("Spawn Peer"), systemImage: "plus")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if peers.isEmpty {
                    Text(OrbitL10n.tr("No active peers in this mission workspace."))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                } else {
                    let peerAvatars = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))
                    VStack(spacing: 4) {
                        ForEach(peers, id: \.agentId) { peer in
                            let label = peer.handle.map { "@\($0)" } ?? (peer.title.isEmpty ? peer.agentId : peer.title)
                            let isCurrentMain = store.activeScope?.agentId == peer.agentId && store.activeScope?.hostId == hostId
                            let peerStatus = orbitPeerAvatarStatus(for: peer)
                            HStack(spacing: 8) {
                                OrbitSubagentAvatarView(
                                    seed: peer.agentId,
                                    size: 22,
                                    assetOverride: peerAvatars[peer.agentId],
                                    status: peerStatus,
                                    showStatusBadge: peerStatus.isTerminal
                                )
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(label)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    HStack(spacing: 4) {
                                        OrbitProviderIcon(provider: peer.provider, size: 11)
                                        if let branch = peer.worktreeBranch, !branch.isEmpty {
                                            Text(branch)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                Spacer(minLength: 4)
                                if isCurrentMain {
                                    Text(OrbitL10n.tr("Main"))
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(palette.subtleFill, in: Capsule())
                                } else {
                                    Button(OrbitL10n.tr("Split")) {
                                        scopeContext.openInspectorTab(
                                            .peerSplit,
                                            title: label,
                                            targetId: "\(hostId)::\(peer.agentId)",
                                            store: store
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(palette.drawer, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if !isCurrentMain {
                                    scopeContext.openInspectorTab(
                                        .peerSplit,
                                        title: label,
                                        targetId: "\(hostId)::\(peer.agentId)",
                                        store: store
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func touchedFilesSection(palette: OrbitPalette, files: [String]) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    OrbitL10n.fmt("Touched Files (%d)", files.count),
                    systemImage: "doc"
                )
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(files, id: \.self) { path in
                        Button {
                            scopeContext.openInspectorTab(
                                .fileViewer,
                                title: OrbitPathLogic.basename(path),
                                targetId: path,
                                store: store
                            )
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                Text(OrbitPathLogic.basename(path))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(path)
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func activityFeedSection(
        palette: OrbitPalette,
        totalCount: Int,
        coalescedEvents: [OrbitBoardDerivedStateLogic.CoalescedActivityItem]
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    isActivityExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isActivityExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.fmt("Activity (%d)", totalCount))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)

                if isActivityExpanded {
                    if coalescedEvents.isEmpty {
                        Text(OrbitL10n.tr("No workspace activity recorded yet."))
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgMuted)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(coalescedEvents) { item in
                                let ev = item.leadEvent
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: iconForWorkspaceEvent(ev.kind))
                                        .font(.system(size: 11))
                                        .foregroundStyle(colorForWorkspaceEvent(ev.kind, palette: palette))
                                        .padding(.top, 2)
                                        .frame(width: 14)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 5) {
                                            if let handle = ev.agentHandle, !handle.isEmpty {
                                                Text("@\(handle)")
                                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                    .foregroundStyle(palette.fgPrimary)
                                            }
                                            Text(ev.summary)
                                                .font(.system(size: 13))
                                                .foregroundStyle(palette.fgSecondary)
                                                .lineLimit(2)
                                            if item.count > 1 {
                                                Text("×\(item.count)")
                                                    .font(.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit())
                                                    .foregroundStyle(palette.fgMuted)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(palette.subtleFill, in: Capsule())
                                            }
                                        }

                                        if !item.distinctFiles.isEmpty {
                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 5) {
                                                    ForEach(Array(item.distinctFiles.prefix(4)), id: \.self) { file in
                                                        Button {
                                                            scopeContext.openInspectorTab(
                                                                .fileViewer,
                                                                title: OrbitPathLogic.basename(file),
                                                                targetId: file,
                                                                store: store
                                                            )
                                                        } label: {
                                                            Text(OrbitPathLogic.basename(file))
                                                                .font(.system(size: 11, design: .monospaced))
                                                                .foregroundStyle(palette.fgMuted)
                                                                .padding(.horizontal, 6)
                                                                .padding(.vertical, 2)
                                                                .background(palette.drawer, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                                        }
                                                        .buttonStyle(.plain)
                                                        .help(file)
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    Text(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: ev.createdAtRfc3339))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func resetBoardSheet(
        palette: OrbitPalette,
        hostId: String,
        workspaceId: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(OrbitL10n.tr("Reset Mission Board"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Text(OrbitL10n.tr("Clears BOARD.md to a fresh mission template. Optionally set a new goal or preserve key notes."))
                .font(.system(size: 13))
                .foregroundStyle(palette.fgSecondary)

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("New Goal (Optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Leave empty to keep current goal…"), text: $resetNewGoalDraft)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgPrimary)
                    .orbitQuietFieldChrome(palette: palette, height: 26, cornerRadius: 6)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Keep Notes (Optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Notes or constraints to carry forward…"), text: $resetKeepNotesDraft, axis: .vertical)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2...4)
                    .orbitQuietFieldChrome(
                        palette: palette,
                        height: nil,
                        cornerRadius: 6,
                        horizontalPadding: 8,
                        verticalPadding: 6
                    )
            }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    isResetSheetOpen = false
                }
                Button(OrbitL10n.tr("Reset Board"), role: .destructive) {
                    let goal = resetNewGoalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let notes = resetKeepNotesDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    isResetSheetOpen = false
                    Task { @MainActor in
                        await store.resetActiveWorkspaceBoard(
                            hostId: hostId,
                            workspaceId: workspaceId,
                            newGoal: goal.isEmpty ? nil : goal,
                            keepNotes: notes.isEmpty ? nil : notes
                        )
                        store.requestWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
                        hasCasConflict = false
                        let latest = store.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
                        boardDraft = latest?.content ?? ""
                        loadedRevision = latest?.revision
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.danger)
            }
        }
        .padding(18)
        .frame(width: 400)
    }

    private func fetchWorkspaceEventsScoped(hostId: String, workspaceId: String) async {
        guard let core = store.session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.fetchWorkspaceEvents(hostId: hostId, workspaceId: workspaceId, limit: 60)
        }
        await store.fleet.refreshHostDetail(hostId: hostId, core: core)
    }

    private func saveBoardWithCas(hostId: String, workspaceId: String, forceOverwrite: Bool) async {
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
            store.workbench.workspaceBoardByKey[boardKey] = outcome.board
            store.workbench.workspaceBoardPhaseByKey[boardKey] = .loaded
            if store.activeWorkspaceId == workspaceId {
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
                viewMode = .structured
                store.showToast(OrbitL10n.tr("Saved BOARD.md"), style: .success)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func commitTitleRename(hostId: String, workspaceId: String) {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingTitle = false
        guard !trimmed.isEmpty, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        store.renameWorkspace(hostId: hostId, workspaceId: workspaceId, title: trimmed)
    }

    private func commitGoalUpdate(hostId: String, workspaceId: String) {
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

    private func iconForBoardSection(_ kind: OrbitBoardSectionKind) -> String {
        switch kind {
        case .decisions: return "checkmark.seal"
        case .tasks: return "checklist"
        case .findings: return "lightbulb"
        case .custom: return "doc.text"
        }
    }

    private func iconForWorkspaceEvent(_ kind: FfiWorkspaceEventKind) -> String {
        switch kind {
        case .peerJoined: return "person.badge.plus"
        case .peerFinished: return "checkmark.circle"
        case .boardUpdated: return "rectangle.3.group"
        case .peerMessage: return "bubble.left"
        case .fileEdited: return "doc"
        case .conflictWarning: return "exclamationmark.triangle.fill"
        case .conflictResolved: return "checkmark.shield"
        case .workspaceMerged: return "arrow.triangle.merge"
        }
    }

    private func colorForWorkspaceEvent(_ kind: FfiWorkspaceEventKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .conflictWarning: return palette.danger
        case .conflictResolved: return palette.direct
        default: return palette.fgMuted
        }
    }
}
