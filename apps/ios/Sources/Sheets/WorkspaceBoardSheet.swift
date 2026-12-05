import SwiftUI

// MARK: - Persistent Scoped Board Draft Store (H-43)

private struct OrbitBoardDraft: Equatable {
    let content: String
    let baseRevision: UInt64
}

/// Persists unsaved `{ content, baseRevision }` drafts strictly scoped by `(hostId, workspaceId)`
/// across sheet dismiss/reopen and inspector tab switches so remote edits made while away still
/// trigger optimistic CAS conflict detection instead of silent clobbering (H-43).
@MainActor
private final class OrbitBoardDraftStore {
    static let shared = OrbitBoardDraftStore()
    private var drafts: [String: OrbitBoardDraft] = [:]

    private func key(hostId: String, workspaceId: String) -> String {
        "\(hostId)::\(workspaceId)"
    }

    func draft(hostId: String, workspaceId: String) -> OrbitBoardDraft? {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return nil }
        return drafts[key(hostId: hostId, workspaceId: workspaceId)]
    }

    func save(hostId: String, workspaceId: String, content: String, baseRevision: UInt64) {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return }
        drafts[key(hostId: hostId, workspaceId: workspaceId)] = OrbitBoardDraft(
            content: content,
            baseRevision: baseRevision
        )
    }

    func clear(hostId: String, workspaceId: String) {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return }
        drafts.removeValue(forKey: key(hostId: hostId, workspaceId: workspaceId))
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

    @State private var isEditingGoal = false
    @State private var goalDraft = ""
    @State private var isEditingRawBoard = false
    @State private var rawBoardDraft = ""
    @State private var editBaseRevision: UInt64 = 0
    @State private var editingScope: BoardScope?
    @State private var isSavingBoard = false
    @State private var saveGeneration: UInt64 = 0
    @State private var saveErrorMessage: String? = nil
    @State private var isRenameWorkspacePresented = false
    @State private var renameWorkspaceDraft = ""
    @State private var renameWorkspaceHostId = ""
    @State private var renameWorkspaceId = ""

    // CAS Conflict Recovery State (H-43)
    @State private var casConflictRevision: UInt64 = 0
    @State private var casConflictRemoteContent: String = ""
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

    private struct BoardScope: Equatable {
        let hostId: String
        let workspaceId: String
    }

    private var boardScope: BoardScope {
        BoardScope(hostId: currentHostId, workspaceId: workspaceId)
    }

    private var targetHostDetail: FfiHostDetail? {
        guard !currentHostId.isEmpty else { return nil }
        return store.detail(forHostId: currentHostId)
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

    private var board: FfiWorkspaceBoardSnapshot? {
        store.workspaceBoard(for: workspaceId, hostId: currentHostId)
    }

    private var hasSavedUnsavedDraft: Bool {
        OrbitBoardDraftStore.shared.draft(hostId: currentHostId, workspaceId: workspaceId) != nil
    }

    private var events: [FfiWorkspaceEvent] {
        store.workspaceEvents(for: workspaceId, hostId: currentHostId)
    }

    private var conflictEvents: [FfiWorkspaceEvent] {
        events.filter { $0.kind == .conflictWarning }
    }

    private var touchedFiles: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for ev in events.reversed() where ev.kind == .fileEdited {
            if let fp = ev.filePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !fp.isEmpty,
               seen.insert(fp).inserted {
                result.append(fp)
            }
        }
        return result
    }

    private struct ParsedBoardSection: Identifiable {
        let id: String
        let title: String
        let displayTitle: String
        let body: String
    }

    private var parsedSections: [ParsedBoardSection] {
        guard let raw = board?.content, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        let lines = raw.components(separatedBy: .newlines)
        var sections: [(heading: String, lines: [String])] = []
        var currentHeading: String? = nil
        var currentLines: [String] = []

        for line in lines {
            if line.hasPrefix("## ") {
                if let h = currentHeading {
                    sections.append((h, currentLines))
                }
                currentHeading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                currentLines = []
            } else if currentHeading != nil {
                currentLines.append(line)
            }
        }
        if let h = currentHeading {
            sections.append((h, currentLines))
        }

        return sections.compactMap { sec in
            let cleaned = sec.lines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty || isBoilerplateSectionBody(cleaned) {
                return nil
            }
            return ParsedBoardSection(
                id: sec.heading,
                title: sec.heading,
                displayTitle: OrbitBoardLogic.englishSectionTitle(sec.heading),
                body: cleaned
            )
        }
    }

    private func isBoilerplateSectionBody(_ text: String) -> Bool {
        let stripped = text
            .replacingOccurrences(of: #"(?s)<!--.*?-->"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.isEmpty { return true }
        let lower = stripped.lowercased()
        return lower == "_none yet._"
            || lower == "none yet."
            || lower == "- tbd"
            || lower == "tbd"
            || lower == "(none)"
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                headerCard
                missionGoalCard

                if !conflictEvents.isEmpty {
                    conflictsCard
                }

                peersRosterCard
                collaborationNotesCard

                if !touchedFiles.isEmpty {
                    touchedFilesCard
                }

                activityTimelineCard
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, OrbitSpacing.md)
        }
        .refreshable {
            OrbitHaptics.trigger(.selection)
            store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
            try? await Task.sleep(nanoseconds: 180_000_000)
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .onAppear {
            store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
            goalDraft = workspace?.missionGoal ?? ""
            restorePersistedDraftIfNeeded()
        }
        .onDisappear {
            persistCurrentDraftIfEditing()
            saveGeneration &+= 1
        }
        .onChange(of: boardScope) { _ in
            // Persist the draft in the workspace it was opened from before rebinding the editor.
            persistCurrentDraftIfEditing()
            saveGeneration &+= 1
            isSavingBoard = false
            isEditingRawBoard = false
            editingScope = nil
            isEditingGoal = false
            goalDraft = workspace?.missionGoal ?? ""
            showLegacyOverwriteConfirm = false
            showConflictOverwriteConfirm = false
            showCasConflictBanner = false
            showRemoteComparison = false
            saveErrorMessage = nil
            store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
            restorePersistedDraftIfNeeded()
        }
        .onChange(of: board?.revision) { _ in
            if !isEditingRawBoard {
                rawBoardDraft = board?.content ?? ""
            }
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

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.accentViolet)

                Text(workspace?.title ?? OrbitL10n.tr("Mission Workspace"))
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                if let ws = workspace, !currentHostId.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        renameWorkspaceHostId = currentHostId
                        renameWorkspaceId = ws.workspaceId
                        renameWorkspaceDraft = ws.title
                        isRenameWorkspacePresented = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 30, height: 30)
                            .background(palette.subtleFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Rename Workspace"))
                }
            }

            HStack(spacing: 8) {
                statChip(icon: "person.2", text: "\(peers.count) \(peers.count == 1 ? OrbitL10n.tr("peer") : OrbitL10n.tr("peers"))")
                statChip(icon: "doc.richtext", text: "v\(board?.revision ?? workspace?.boardRevision ?? 0)")
                if let branch = workspace?.gitBranch, !branch.isEmpty {
                    statChip(icon: "arrow.triangle.branch", text: branch)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    private func statChip(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
            Text(text)
                .font(OrbitTypography.meta(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(palette.fgSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.subtleFill, in: Capsule())
    }

    // MARK: - 2. Editable Mission Goal Card

    private var missionGoalCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Label(OrbitL10n.tr("Mission Goal"), systemImage: "target")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button(isEditingGoal ? OrbitL10n.tr("Save") : OrbitL10n.tr("Edit")) {
                    OrbitHaptics.trigger(.selection)
                    if isEditingGoal {
                        store.updateWorkspaceGoal(workspaceId: workspaceId, goal: goalDraft, hostId: currentHostId)
                        isEditingGoal = false
                    } else {
                        goalDraft = workspace?.missionGoal ?? ""
                        isEditingGoal = true
                    }
                }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.primary)
            }

            if isEditingGoal {
                TextField(OrbitL10n.tr("Define the shared mission objective…"), text: $goalDraft, axis: .vertical)
                    .lineLimit(2...5)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .padding(10)
                    .background(palette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                let goalText = workspace?.missionGoal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                Text(goalText.isEmpty ? OrbitL10n.tr("No mission goal set yet. Tap Edit to align all workspace peers.") : goalText)
                    .orbitSubheadStyle()
                    .foregroundStyle(goalText.isEmpty ? palette.fgMuted : palette.fgPrimary)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - 3. Conflict Radar Card

    private var conflictsCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.warning)
                Text(OrbitL10n.fmt("File Conflict Radar (%d)", conflictEvents.count))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.warning)
            }

            ForEach(Array(conflictEvents.suffix(5))) { ev in
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 5, height: 5)
                        .padding(.top, 6)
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
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.fmt("Participating Sessions (%d)", peers.count))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.presentSheetSafely(.spawnPeer(workspaceId: workspaceId, hostId: currentHostId))
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .bold))
                        Text(OrbitL10n.tr("Add Peer"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.primary)
                }
                .buttonStyle(.plain)
            }

            if peers.isEmpty {
                Text(OrbitL10n.tr("No active sessions in this workspace yet."))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgMuted)
            } else {
                let peerAvatars = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))
                VStack(spacing: 0) {
                    ForEach(Array(peers.enumerated()), id: \.element.agentId) { idx, peer in
                        if idx > 0 {
                            OrbitHairline().padding(.leading, 44)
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
                            HStack(spacing: 10) {
                                OrbitSubagentAvatarView(
                                    seed: peer.agentId,
                                    size: 28,
                                    assetOverride: peerAvatars[peer.agentId],
                                    statusDotColor: peerDotColor
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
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
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(palette.accentViolet)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(palette.accentViolet.opacity(0.14), in: Capsule())
                                        }
                                    }

                                    Text(peer.taskSummary ?? peer.statusLabel)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 4)

                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - 5. Optimistic CAS Collaboration Board (`BOARD.md`, H-43)

    private var collaborationNotesCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                Label(OrbitL10n.tr("Collaboration Board (BOARD.md)"), systemImage: "doc.richtext")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)

                Spacer()

                if isEditingRawBoard {
                    Button(OrbitL10n.tr("Cancel")) {
                        cancelEditingAndClearDraft()
                    }
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.trailing, 6)
                    .disabled(isSavingBoard)

                    if boardCasSupported {
                        Button {
                            Task { await submitBoardSave(forceOverwrite: false) }
                        } label: {
                            HStack(spacing: 4) {
                                if isSavingBoard {
                                    OrbitSpinnerRingView(color: palette.primary, size: 11)
                                }
                                Text(OrbitL10n.tr("Save"))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(isSavingBoard ? palette.fgMuted : palette.primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingBoard)
                    } else {
                        Button {
                            showLegacyOverwriteConfirm = true
                        } label: {
                            HStack(spacing: 4) {
                                if isSavingBoard {
                                    OrbitSpinnerRingView(color: palette.warning, size: 11)
                                }
                                Text(OrbitL10n.tr("Overwrite"))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.warning)
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingBoard)
                    }
                } else {
                    if hasSavedUnsavedDraft {
                        Text(OrbitL10n.tr("Draft"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.warning.opacity(0.14), in: Capsule())
                    }

                    Button(hasSavedUnsavedDraft ? OrbitL10n.tr("Resume Draft") : OrbitL10n.tr("Edit Markdown")) {
                        beginEditing()
                    }
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(board == nil ? palette.fgMuted : palette.primary)
                    .disabled(board == nil)
                }
            }

            // Legacy daemon warning banner when `boardCasSupported == false` (H-43)
            if isEditingRawBoard && !boardCasSupported {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.warning)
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
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                    Spacer()
                    Button {
                        saveErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(OrbitSpacing.sm)
                .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if isEditingRawBoard {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(OrbitL10n.fmt("Editing from base v%llu", editBaseRevision))
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                        if let liveRev = board?.revision, liveRev != editBaseRevision {
                            Text(OrbitL10n.fmt("Remote: v%llu", liveRev))
                                .font(OrbitTypography.code(.medium))
                                .foregroundStyle(palette.warning)
                        }
                    }

                    TextEditor(text: $rawBoardDraft)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 220)
                        .padding(10)
                        .background(palette.code)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .disabled(isSavingBoard)
                        .onChange(of: rawBoardDraft) { _ in
                            persistCurrentDraftIfEditing()
                        }
                }
            } else if board == nil {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Waiting for the board document…"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Button(OrbitL10n.tr("Retry")) {
                        store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
                    }
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.primary)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                }
            } else if parsedSections.isEmpty {
                let raw = board?.content.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if raw.isEmpty {
                    Text(OrbitL10n.tr("No shared notes recorded yet. Agents and users can post decisions, contracts, and findings here."))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                } else {
                    RichMarkdownView(
                        blocks: parseMarkdownPreview(markdown: raw, streaming: false),
                        fallbackText: raw
                    )
                }
            } else {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    ForEach(parsedSections) { sec in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(sec.displayTitle)
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)

                            RichMarkdownView(
                                blocks: parseMarkdownPreview(markdown: sec.body, streaming: false),
                                fallbackText: sec.body
                            )
                        }
                        .padding(OrbitSpacing.sm + 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.subtleFill.opacity(0.6))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    private var casConflictBannerView: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.danger)
                Text(OrbitL10n.tr("Board Edit Conflict"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.danger)
                Spacer()
                Button {
                    showRemoteComparison.toggle()
                } label: {
                    Text(showRemoteComparison ? OrbitL10n.tr("Hide Remote") : OrbitL10n.tr("Compare Remote"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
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
            .foregroundStyle(palette.fgPrimary)

            if showRemoteComparison {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.fmt("Remote BOARD.md (v%llu)", casConflictRevision))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(casConflictRemoteContent.isEmpty ? OrbitL10n.tr("(empty)") : casConflictRemoteContent)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 140)
                    .padding(8)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }

            HStack(spacing: OrbitSpacing.xs) {
                Button {
                    resolveConflictByMerging()
                } label: {
                    Text(OrbitL10n.tr("Reload & Merge"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                }
                .buttonStyle(.plain)

                Button {
                    resolveConflictByLoadingRemote()
                } label: {
                    Text(OrbitL10n.tr("Load Remote"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(palette.elevated, in: Capsule())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                Button {
                    showConflictOverwriteConfirm = true
                } label: {
                    Text(OrbitL10n.tr("Overwrite"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(palette.danger, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSavingBoard)
            }
        }
        .padding(OrbitSpacing.sm + 2)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.danger.opacity(0.35), lineWidth: 0.75)
        )
    }

    // MARK: - 6. Deduplicated Touched Files

    private var touchedFilesCard: some View {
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
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Text(OrbitL10n.fmt("Touched Files (%d)", touchedFiles.count))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)

            VStack(spacing: 0) {
                ForEach(Array(touchedFiles.prefix(15).enumerated()), id: \.element) { idx, path in
                    if idx > 0 {
                        OrbitHairline().padding(.leading, 28)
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
                        HStack(spacing: 8) {
                            Image(systemName: OrbitFormatters.semanticFileIcon(for: OrbitPathLogic.basename(path)))
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 18)

                            Text(rel)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 4)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                        .opacity(resolvedRootCwd == nil ? 0.5 : 1.0)
                    }
                    .buttonStyle(.plain)
                    .disabled(resolvedRootCwd == nil)
                }
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - 7. Collapsible Activity Timeline

    private var activityTimelineCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Button {
                OrbitHaptics.trigger(.selection)
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                    isTimelineExpanded.toggle()
                }
            } label: {
                HStack {
                    Text(OrbitL10n.fmt("Activity Timeline (%d)", events.count))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .rotationEffect(.degrees(isTimelineExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isTimelineExpanded {
                if events.isEmpty {
                    Text(OrbitL10n.tr("No workspace events recorded yet."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(events.reversed().prefix(30))) { ev in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: eventIcon(ev.kind))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(ev.kind == .conflictWarning ? palette.warning : palette.fgMuted)
                                    .frame(width: 16)
                                    .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ev.summary)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(OrbitFormatters.relativeTimeFromRfc3339(ev.createdAtRfc3339))
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .padding(OrbitSpacing.md)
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
        case .workspaceMerged: return "arrow.triangle.merge"
        }
    }

    // MARK: - Board CAS Edit & Conflict Actions (H-43, H-47)

    private func restorePersistedDraftIfNeeded() {
        if let saved = OrbitBoardDraftStore.shared.draft(hostId: currentHostId, workspaceId: workspaceId) {
            rawBoardDraft = saved.content
            editBaseRevision = saved.baseRevision
        } else {
            rawBoardDraft = board?.content ?? ""
            editBaseRevision = board?.revision ?? 0
        }
    }

    private func persistCurrentDraftIfEditing() {
        guard isEditingRawBoard, let editingScope else { return }
        OrbitBoardDraftStore.shared.save(
            hostId: editingScope.hostId,
            workspaceId: editingScope.workspaceId,
            content: rawBoardDraft,
            baseRevision: editBaseRevision
        )
    }

    private func beginEditing() {
        let target = boardScope
        guard !target.hostId.isEmpty, let board else { return }
        OrbitHaptics.trigger(.selection)
        editingScope = target
        if let saved = OrbitBoardDraftStore.shared.draft(hostId: target.hostId, workspaceId: target.workspaceId) {
            rawBoardDraft = saved.content
            editBaseRevision = saved.baseRevision
        } else {
            rawBoardDraft = board.content
            editBaseRevision = board.revision
        }
        saveErrorMessage = nil
        showCasConflictBanner = false
        showRemoteComparison = false
        isEditingRawBoard = true
    }

    private func cancelEditingAndClearDraft() {
        OrbitHaptics.trigger(.selection)
        if let editingScope {
            OrbitBoardDraftStore.shared.clear(hostId: editingScope.hostId, workspaceId: editingScope.workspaceId)
        }
        isEditingRawBoard = false
        editingScope = nil
        showCasConflictBanner = false
        showRemoteComparison = false
        saveErrorMessage = nil
        rawBoardDraft = board?.content ?? ""
    }

    private func resolveConflictByMerging() {
        OrbitHaptics.trigger(.selection)
        let merged = OrbitBoardDraftStore.mergeConflictDraft(
            remoteContent: casConflictRemoteContent,
            localDraft: rawBoardDraft
        )
        rawBoardDraft = merged
        editBaseRevision = casConflictRevision
        persistCurrentDraftIfEditing()
        showCasConflictBanner = false
        showRemoteComparison = false
    }

    private func resolveConflictByLoadingRemote() {
        OrbitHaptics.trigger(.selection)
        rawBoardDraft = casConflictRemoteContent
        editBaseRevision = casConflictRevision
        persistCurrentDraftIfEditing()
        showCasConflictBanner = false
        showRemoteComparison = false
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
                showCasConflictBanner = true
                OrbitHaptics.trigger(.warning)
                return
            }
            if res.ok {
                OrbitBoardDraftStore.shared.clear(hostId: targetHost, workspaceId: target.workspaceId)
                isEditingRawBoard = false
                editingScope = nil
                showCasConflictBanner = false
                showRemoteComparison = false
                saveErrorMessage = nil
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
