import AppKit
import Foundation
import SwiftUI

// MARK: - Raycast-Inspired Floating Glass Command Palette (`⌘K`)

@MainActor
public final class OrbitMacCommandPalettePanel: NSPanel {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onAction: (OrbitMacPaletteAction) -> Void
    private let onOpenQuickOpen: (() -> Void)?
    private var openNonce: Int = 0
    private var initialPrefix: String = ""
    private weak var lastParentWindow: NSWindow?
    private var fallbackQuickOpenPanel: OrbitMacQuickOpenPanel?
    private let visualEffectView: NSVisualEffectView
    private var hostingView: NSHostingView<OrbitMacCommandPaletteContentView>?
    private var isOrderingOut: Bool = false

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onAction: @escaping (OrbitMacPaletteAction) -> Void,
        onOpenQuickOpen: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.onAction = onAction
        self.onOpenQuickOpen = onOpenQuickOpen

        let panelRect = NSRect(x: 0, y: 0, width: 660, height: 470)
        let visualEffect = NSVisualEffectView(frame: panelRect)
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        // Start `.inactive` while hidden and toggle `.active` on present so hidden panels cost zero blur.
        visualEffect.state = .inactive
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 16
        visualEffect.layer?.masksToBounds = true
        self.visualEffectView = visualEffect

        super.init(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = visualEffect
    }

    public func presentCentered() {
        present(in: NSApp.keyWindow ?? NSApp.mainWindow, initialPrefix: "")
    }

    public func present(in parentWindow: NSWindow?, initialPrefix: String = "") {
        self.lastParentWindow = parentWindow
        self.initialPrefix = initialPrefix
        openNonce &+= 1
        visualEffectView.state = .active
        mountHostingViewIfNeeded()
        let origin = OrbitMacPaletteHelpers.anchoredOrigin(for: frame.size, in: parentWindow)
        if origin != .zero {
            setFrameOrigin(origin)
        } else {
            center()
        }
        makeKeyAndOrderFront(nil)
    }

    public func dismiss() {
        orderOut(nil)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let chord = OrbitMacShortcutController.keyChord(from: event) {
            if chord == store.shortcuts.effectiveChord(for: .commandPalette) {
                dismiss()
                return true
            }
            if chord == store.shortcuts.effectiveChord(for: .quickOpenFile) {
                openQuickOpenPanelFromPalette()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func orderOut(_ sender: Any?) {
        guard !isOrderingOut else { return }
        isOrderingOut = true
        defer { isOrderingOut = false }
        // End NSTextField editing BEFORE ordering out so `resignKey()` never tears down re-entrantly.
        if firstResponder != nil {
            makeFirstResponder(nil)
        }
        visualEffectView.state = .inactive
        super.orderOut(sender)
        // Tear down SwiftUI hierarchy while hidden so background fleet updates cost 0 CPU/RAM.
        hostingView?.removeFromSuperview()
        hostingView = nil
    }

    private func mountHostingViewIfNeeded() {
        if let existing = hostingView {
            existing.removeFromSuperview()
            hostingView = nil
        }
        let content = NSHostingView(rootView: makeContentView())
        content.sizingOptions = []
        content.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
            content.topAnchor.constraint(equalTo: visualEffectView.topAnchor),
            content.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor),
        ])
        hostingView = content
    }

    public override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    public override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }

    private func openQuickOpenPanelFromPalette() {
        let parent = lastParentWindow ?? NSApp.mainWindow
        orderOut(nil)
        if let onOpenQuickOpen {
            onOpenQuickOpen()
            return
        }
        let panel = fallbackQuickOpenPanel ?? OrbitMacQuickOpenPanel(store: store) { [weak self] path, line in
            guard let self else { return }
            OrbitMacPaletteHelpers.openFileInInspector(
                store: self.store,
                preferences: self.preferences,
                path: path,
                line: line
            )
        }
        fallbackQuickOpenPanel = panel
        panel.present(in: parent)
    }

    private func makeContentView() -> OrbitMacCommandPaletteContentView {
        OrbitMacCommandPaletteContentView(
            store: store,
            preferences: preferences,
            openNonce: openNonce,
            initialPrefix: initialPrefix,
            onPaletteAction: { [weak self] action in
                self?.orderOut(nil)
                self?.onAction(action)
            },
            onOpenQuickOpen: { [weak self] in
                self?.openQuickOpenPanelFromPalette()
            },
            onDismiss: { [weak self] in
                self?.orderOut(nil)
            }
        )
    }
}

// MARK: - Command Palette Models & Sections

enum OrbitMacPaletteMode: String, CaseIterable, Equatable {
    case all
    case commands
    case sessions
    case files

    var prefix: String {
        switch self {
        case .all: return ""
        case .commands: return ">"
        case .sessions: return "@"
        case .files: return "#"
        }
    }

    var pillLabel: String {
        switch self {
        case .all: return OrbitL10n.tr("All")
        case .commands: return "> " + OrbitL10n.tr("Commands")
        case .sessions: return "@ " + OrbitL10n.tr("Sessions")
        case .files: return "# " + OrbitL10n.tr("Files")
        }
    }

    var placeholder: String {
        switch self {
        case .all: return OrbitL10n.tr("Search conversations, files, messages, or commands…")
        case .commands: return OrbitL10n.tr("Run a command, script, or external editor…")
        case .sessions: return OrbitL10n.tr("Jump to a conversation, archived thread, or host…")
        case .files: return OrbitL10n.tr("Open workspace file (supports path:line)…")
        }
    }

    static func parse(_ raw: String) -> (mode: OrbitMacPaletteMode, body: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(">") {
            return (.commands, String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        if trimmed.hasPrefix("@") {
            return (.sessions, String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        if trimmed.hasPrefix("#") {
            return (.files, String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        return (.all, trimmed)
    }
}

enum OrbitMacPaletteSectionKind: String, Hashable {
    case recent
    case needsApproval
    case conversations
    case workspaceFiles
    case messages
    case commands
    case hosts
    case archived

    var title: String {
        switch self {
        case .recent: return OrbitL10n.tr("Recent")
        case .needsApproval: return OrbitL10n.tr("Needs Approval")
        case .conversations: return OrbitL10n.tr("Conversations")
        case .workspaceFiles: return OrbitL10n.tr("Workspace Files")
        case .messages: return OrbitL10n.tr("Messages")
        case .commands: return OrbitL10n.tr("Commands")
        case .hosts: return OrbitL10n.tr("Hosts")
        case .archived: return OrbitL10n.tr("Archived")
        }
    }

    var tieBreakPriority: Int {
        switch self {
        case .recent: return 0
        case .commands: return 1
        case .needsApproval: return 2
        case .conversations: return 3
        case .workspaceFiles: return 4
        case .hosts: return 5
        case .messages: return 6
        case .archived: return 7
        }
    }
}

enum OrbitMacPaletteExecution: Equatable {
    case delegateAction(OrbitMacPaletteAction)
    case toggleOverview
    case openWorkspaceDirectory
    case nextAttention
    case quickOpenFile
    case openInspectorTab(OrbitSidePanelTabKind, String)
    case openWorktreeHandoff
    case openExportTranscript
    case openCopyCodeBlocks
    case openPairingQr
    case openArchivedSheet
    case restartLocalDaemon
    case openSettingsSection(OrbitMacSettingsSection)
    case openAutomations
    case openPersonalAgent
    case switchTheme(OrbitAppearanceMode)
    case forkConversation(worktree: Bool)
    case cyclePermissionMode
    case toggleFastMode
    case stepWorkspaceSession(Int)
    case reopenClosedInspectorTab
    case addProjectFolder
    case toggleEnterToSend
    case reconnectActiveHost
    case openOnboarding
    case checkForUpdates
    case undoLastArchive
    case openExternalEditor(editorId: String?, ffiKind: FfiExternalEditorKind?, label: String, symbol: String)
    case toggleWorkspaceScript(name: String, isRunning: Bool)
    case openWorkspaceFile(path: String, line: Int?)
    case jumpToMessage(hostId: String, agentId: String, seq: UInt64)
    case unarchiveAndOpen(hostId: String, agentId: String)
}

struct OrbitMacPaletteRow: Identifiable, Equatable {
    let id: String
    let section: OrbitMacPaletteSectionKind
    let title: String
    let subtitle: String
    let keywords: String
    let icon: String
    let provider: FfiProviderKind?
    let shortcutHint: String?
    let badgeText: String?
    let badgeTone: BadgeTone
    let isAttention: Bool
    let markedSnippet: String?
    let execution: OrbitMacPaletteExecution
    var titleMatchIndices: [Int]? = nil
    var subtitleMatchIndices: [Int]? = nil
    var score: Int = 0

    enum BadgeTone: Equatable {
        case neutral
        case warning
        case success
        case danger
        case info
    }
}

struct OrbitMacPaletteSectionGroup: Identifiable, Equatable {
    let kind: OrbitMacPaletteSectionKind
    let rows: [OrbitMacPaletteRow]
    var id: String { kind.rawValue }
}

struct OrbitMacDetectedExternalEditor: Equatable, Sendable {
    let id: String
    let editorId: String?
    let label: String
    let ffiKind: FfiExternalEditorKind?
    let systemSymbolName: String
}

@MainActor
enum OrbitMacPaletteEditorCache {
    private static var cached: [OrbitMacDetectedExternalEditor] = []
    private static var lastLoadedAt: Date?
    private static let ttlSeconds: TimeInterval = 60

    static var snapshot: [OrbitMacDetectedExternalEditor] { cached }

    static var isFresh: Bool {
        guard let lastLoadedAt, !cached.isEmpty else { return false }
        return Date().timeIntervalSince(lastLoadedAt) < ttlSeconds
    }

    static func update(_ editors: [OrbitMacDetectedExternalEditor]) {
        cached = editors
        lastLoadedAt = Date()
    }
}

// MARK: - Command Palette Content View

struct OrbitMacCommandPaletteContentView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let openNonce: Int
    let initialPrefix: String
    let onPaletteAction: (OrbitMacPaletteAction) -> Void
    let onOpenQuickOpen: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State var query: String
    @State var selectedIndex: Int = 0
    @State var recents: [String] = OrbitMacPaletteHelpers.loadPaletteRecents()
    @State var externalEditors: [OrbitMacDetectedExternalEditor] = OrbitMacPaletteEditorCache.snapshot
    @State var messageHits: [FfiConversationSearchHit] = []
    @State private var isSearchingMessages: Bool = false
    @State private var ftsSearchTask: Task<Void, Never>?
    @State private var editorLoadTask: Task<Void, Never>?
    @State var sections: [OrbitMacPaletteSectionGroup] = []
    @State var flatRows: [OrbitMacPaletteRow] = []

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        openNonce: Int,
        initialPrefix: String,
        onPaletteAction: @escaping (OrbitMacPaletteAction) -> Void,
        onOpenQuickOpen: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.openNonce = openNonce
        self.initialPrefix = initialPrefix
        self.onPaletteAction = onPaletteAction
        self.onOpenQuickOpen = onOpenQuickOpen
        self.onDismiss = onDismiss
        self._query = State(initialValue: initialPrefix)
    }

    private var parsedQuery: (mode: OrbitMacPaletteMode, body: String) {
        OrbitMacPaletteMode.parse(query)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let parsed = parsedQuery
        let rows = flatRows
        let selectedRowId = rows.indices.contains(selectedIndex) ? rows[selectedIndex].id : nil
        let activeFilesCount = OrbitMacPaletteHelpers.resolvedWorkspaceFiles(store: store).count

        VStack(spacing: 0) {
            // Search input header
            HStack(spacing: 10) {
                Image(systemName: leadingSearchIcon(for: parsed.mode))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(parsed.mode == .all ? palette.fgMuted : palette.accentSky)
                    .frame(width: 18)

                OrbitMacPaletteSearchField(
                    text: $query,
                    placeholder: parsed.mode.placeholder,
                    isDark: palette.isDark,
                    focusNonce: openNonce,
                    onMoveUp: {
                        guard !rows.isEmpty else { return }
                        selectedIndex = (selectedIndex - 1 + rows.count) % rows.count
                    },
                    onMoveDown: {
                        guard !rows.isEmpty else { return }
                        selectedIndex = (selectedIndex + 1) % rows.count
                    },
                    onSubmit: {
                        if rows.indices.contains(selectedIndex) {
                            execute(rows[selectedIndex])
                        }
                    },
                    onCancel: onDismiss
                )
                .frame(height: 24)

                if isSearchingMessages {
                    ProgressView()
                        .controlSize(.mini)
                }

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                    .help(OrbitL10n.tr("Clear search"))
                }

                OrbitMacKbdBadge("Esc", compact: true)
            }
            .padding(.horizontal, 16)
            .frame(height: 50)

            OrbitMacHairline()

            // Grouped results list
            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: isSearchingMessages ? "magnifyingglass" : "tray")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(
                        isSearchingMessages
                            ? OrbitL10n.tr("Searching conversations and messages…")
                            : OrbitL10n.tr("No matching results")
                    )
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(sections) { group in
                                sectionHeader(group.kind, count: group.rows.count, palette: palette)
                                VStack(spacing: 2) {
                                    ForEach(group.rows) { row in
                                        let isSelected = row.id == selectedRowId
                                        OrbitMacPaletteRowView(
                                            row: row,
                                            isSelected: isSelected,
                                            palette: palette,
                                            onSelect: { execute(row) }
                                        )
                                        .id(row.id)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: selectedIndex) { _, nextIdx in
                        if rows.indices.contains(nextIdx) {
                            proxy.scrollTo(rows[nextIdx].id, anchor: .center)
                        }
                    }
                }
            }

            OrbitMacHairline()

            // Footer with interactive prefix mode pills + keyboard hints
            HStack(spacing: 6) {
                ForEach(OrbitMacPaletteMode.allCases, id: \.rawValue) { mode in
                    let active = parsed.mode == mode
                    Button {
                        switchMode(to: mode)
                    } label: {
                        Text(mode.pillLabel)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? palette.fgPrimary : palette.fgMuted)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(active ? palette.activeRowFill : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(active ? palette.borderDefault : Color.clear, lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                }

                Spacer(minLength: 8)

                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge(keys: ["↑", "↓"], compact: true)
                        Text(OrbitL10n.tr("Navigate"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge("↵", compact: true)
                        Text(OrbitL10n.tr("Open"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge("Esc", compact: true)
                        Text(OrbitL10n.tr("Close"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .environment(\.orbitPalette, palette)
        .onAppear {
            prepareOnOpen()
        }
        .onDisappear {
            ftsSearchTask?.cancel()
            ftsSearchTask = nil
            editorLoadTask?.cancel()
            editorLoadTask = nil
        }
        .onChange(of: openNonce) { _, _ in
            query = initialPrefix
            prepareOnOpen()
        }
        .onChange(of: query) { _, nextQuery in
            let parsed = OrbitMacPaletteMode.parse(nextQuery)
            if parsed.mode == .files || !parsed.body.isEmpty {
                OrbitMacPaletteHelpers.requestActiveWorkspaceFiles(store: store)
            }
            scheduleMessageSearchIfNeeded(mode: parsed.mode, body: parsed.body)
            rebuildResults(resetSelection: true)
        }
        .onChange(of: store.fleet.sidebarSnapshotVersion) { _, _ in
            rebuildResults(resetSelection: false)
        }
        .onChange(of: store.fleet.hostsVersion) { _, _ in
            rebuildResults(resetSelection: false)
        }
        .onChange(of: store.workspaceFilesVersion) { _, _ in
            rebuildResults(resetSelection: false)
        }
        .onChange(of: activeFilesCount) { _, _ in
            rebuildResults(resetSelection: false)
        }
        .onChange(of: store.activeWorkspaceScripts) { _, _ in
            rebuildResults(resetSelection: false)
        }
        .onChange(of: messageHits) { _, _ in
            // Preserve the user's highlighted row ID when async 200ms FTS5 results splice in!
            rebuildResults(resetSelection: false)
        }
        .onChange(of: externalEditors) { _, _ in
            rebuildResults(resetSelection: false)
        }
    }

    private func leadingSearchIcon(for mode: OrbitMacPaletteMode) -> String {
        switch mode {
        case .all: return "magnifyingglass"
        case .commands: return "chevron.right"
        case .sessions: return "at"
        case .files: return "number"
        }
    }

    private func switchMode(to target: OrbitMacPaletteMode) {
        let current = parsedQuery
        if target == .all {
            query = current.body
        } else {
            query = current.body.isEmpty ? target.prefix : "\(target.prefix)\(current.body)"
        }
        if target == .files {
            OrbitMacPaletteHelpers.requestActiveWorkspaceFiles(store: store)
        }
    }

    @ViewBuilder
    private func sectionHeader(_ kind: OrbitMacPaletteSectionKind, count: Int, palette: OrbitPalette) -> some View {
        HStack(spacing: 6) {
            if kind == .needsApproval {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
            }
            Text(kind.title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(kind == .needsApproval ? palette.warning : palette.fgFaint)
            Text("\(count)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgFaint)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 1)
    }

    private func prepareOnOpen() {
        recents = OrbitMacPaletteHelpers.loadPaletteRecents()
        selectedIndex = 0
        messageHits = []
        isSearchingMessages = false
        OrbitMacPaletteHelpers.requestActiveWorkspaceFiles(store: store)
        rebuildResults(resetSelection: true)

        editorLoadTask?.cancel()
        editorLoadTask = Task { @MainActor in
            await loadExternalEditors()
        }
        if store.activeWorkspaceId != nil {
            Task { @MainActor in
                await store.refreshWorkspaceScripts()
            }
        }
        let parsed = OrbitMacPaletteMode.parse(query)
        scheduleMessageSearchIfNeeded(mode: parsed.mode, body: parsed.body)
    }

    private func loadExternalEditors() async {
        if OrbitMacPaletteEditorCache.isFresh {
            let cached = OrbitMacPaletteEditorCache.snapshot
            if externalEditors != cached {
                externalEditors = cached
            }
            return
        }

        let staleCached = OrbitMacPaletteEditorCache.snapshot
        if !staleCached.isEmpty && externalEditors.isEmpty {
            externalEditors = staleCached
        }

        let nativeEditors = await OrbitExternalEditorService.detectInstalledEditorsAsync()
        guard !Task.isCancelled else { return }

        var result: [OrbitMacDetectedExternalEditor] = []
        var seenIds = Set<String>()
        for editor in nativeEditors {
            guard seenIds.insert(editor.id).inserted else { continue }
            let ffiKind: FfiExternalEditorKind? = {
                switch editor.id {
                case "cursor": return .cursor
                case "vscode": return .vsCode
                case "zed": return .zed
                case "terminal": return .terminal
                case "finder": return .fileManager
                default: return nil
                }
            }()
            result.append(
                OrbitMacDetectedExternalEditor(
                    id: "editor.mac.\(editor.id)",
                    editorId: editor.id,
                    label: editor.name,
                    ffiKind: ffiKind,
                    systemSymbolName: editor.systemSymbolName
                )
            )
        }

        OrbitMacPaletteEditorCache.update(result)
        if externalEditors != result {
            externalEditors = result
        }
    }

    private func scheduleMessageSearchIfNeeded(mode: OrbitMacPaletteMode, body: String) {
        ftsSearchTask?.cancel()
        ftsSearchTask = nil

        guard mode == .all || mode == .sessions else {
            messageHits = []
            isSearchingMessages = false
            return
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            messageHits = []
            isSearchingMessages = false
            return
        }

        isSearchingMessages = true
        ftsSearchTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let hits = await store.searchMessagesCombined(query: trimmed, limit: 16)
            guard !Task.isCancelled else { return }
            messageHits = hits
            isSearchingMessages = false
        }
    }


    // MARK: - Execution

    private func execute(_ row: OrbitMacPaletteRow) {
        let canonicalRecentId = row.id.hasPrefix("recent:")
            ? String(row.id.dropFirst("recent:".count))
            : row.id
        if !canonicalRecentId.hasPrefix("msg:") {
            recents = OrbitMacPaletteHelpers.recordPaletteRecent(id: canonicalRecentId)
        }

        switch row.execution {
        case let .delegateAction(action):
            onPaletteAction(action)

        case .toggleOverview:
            onDismiss()
            store.toggleOverviewPanel(preferences: preferences)

        case .openWorkspaceDirectory:
            onDismiss()
            store.ui.isWorkspaceDirectoryOpen = true
            store.ui.workspaceDirectoryFocusNonce &+= 1

        case .nextAttention:
            onDismiss()
            _ = store.jumpToNextAttentionItem()

        case .quickOpenFile:
            onOpenQuickOpen()

        case let .openInspectorTab(kind, title):
            onDismiss()
            store.openInspectorTab(kind, title: title)

        case .openWorktreeHandoff:
            onDismiss()
            if let scope = store.activeScope {
                store.openWorktreeHandoffSheet(hostId: scope.hostId, agentId: scope.agentId)
            } else {
                store.showToast(OrbitL10n.tr("Select a conversation first"), style: .info)
            }

        case .openExportTranscript:
            onDismiss()
            store.openExportTranscriptSheet()

        case .openCopyCodeBlocks:
            onDismiss()
            store.openCopyCodeBlocksSheet()

        case .openPairingQr:
            onDismiss()
            store.openPairingQrSheet()

        case .openArchivedSheet:
            onDismiss()
            store.ui.isArchivedSheetPresented = true

        case .restartLocalDaemon:
            onDismiss()
            Task { @MainActor in
                await store.restartLocalDaemon()
            }

        case let .openSettingsSection(section):
            store.requestedSettingsSection = section
            onPaletteAction(.openSettings)

        case .openAutomations:
            onDismiss()
            store.openAutomations()

        case .openPersonalAgent:
            onDismiss()
            store.openPersonalAgent()

        case let .switchTheme(mode):
            onDismiss()
            store.persistThemeMode(mode)

        case let .forkConversation(worktree):
            onDismiss()
            store.forkActiveSession(upToSeq: nil, worktree: worktree)

        case .cyclePermissionMode:
            onDismiss()
            let modes = OrbitMacComposerLogic.standardPermissionModes
            let current = store.effectiveComposerMode
            if let idx = modes.firstIndex(of: current) {
                let next = modes[(idx + 1) % modes.count]
                store.selectComposerMode(next)
                store.showToast(
                    OrbitL10n.fmt("Permission mode: %@", OrbitMacComposerLogic.permissionModeLabel(next)),
                    style: .info
                )
            }

        case .toggleFastMode:
            onDismiss()
            store.setComposerFastMode(!store.effectiveComposerFastMode)

        case let .stepWorkspaceSession(delta):
            onDismiss()
            _ = store.stepWorkspaceSession(delta: delta)

        case .reopenClosedInspectorTab:
            onDismiss()
            if store.sidePanel.reopenLastClosedTab() != nil,
               !store.sidePanel.isOpen,
               let scope = store.activeInspectorScope {
                store.sidePanel.setOpen(true, in: scope)
            }

        case .addProjectFolder:
            onDismiss()
            presentAddProjectOpenPanel()

        case .toggleEnterToSend:
            onDismiss()
            store.persistEnterToSend(!preferences.sendOnEnter)

        case .reconnectActiveHost:
            onDismiss()
            if let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId {
                store.reconnectHost(hostId: hostId)
            }

        case .openOnboarding:
            onDismiss()
            store.ui.isOnboardingPresented = true

        case .checkForUpdates:
            onDismiss()
            store.updater.checkForUpdates()
            if case let .unavailable(detail) = store.updater.status {
                store.showToast(detail, style: .info)
            }

        case .undoLastArchive:
            onDismiss()
            _ = store.undoLastArchive()

        case let .openExternalEditor(editorId, ffiKind, label, _):
            onDismiss()
            openActiveWorkspaceInEditor(editorId: editorId, ffiKind: ffiKind, label: label)

        case let .toggleWorkspaceScript(name, isRunning):
            onDismiss()
            if isRunning {
                store.stopWorkspaceScript(name: name)
            } else {
                store.startWorkspaceScript(name: name)
            }

        case let .openWorkspaceFile(path, line):
            onDismiss()
            _ = OrbitMacPaletteHelpers.recordQuickOpenRecent(path: path)
            OrbitMacPaletteHelpers.openFileInInspector(
                store: store,
                preferences: preferences,
                path: path,
                line: line
            )

        case let .jumpToMessage(hostId, agentId, seq):
            onDismiss()
            store.selectSession(hostId: hostId, agentId: agentId, jumpToSeq: seq)

        case let .unarchiveAndOpen(hostId, agentId):
            onDismiss()
            store.unarchiveConversation(hostId: hostId, agentId: agentId)
        }
    }

    private func presentAddProjectOpenPanel() {
        let targetHostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
        guard let targetHostId else {
            store.showToast(OrbitL10n.tr("Connect a host before adding a project"), style: .warning)
            return
        }

        // Remote host: open Orbit's Remote Folder Picker sheet instead of a local macOS NSOpenPanel!
        if !store.isHostLocal(targetHostId) {
            store.remoteFolderPickerHostId = targetHostId
            return
        }

        let candidateCwd = store.activeCwd
        Task { @MainActor in
            let directoryURL: URL? = await Task.detached(priority: .userInitiated) {
                let trimmed = candidateCwd.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed != "~" else { return nil }
                let expanded = (trimmed as NSString).expandingTildeInPath
                let url = URL(fileURLWithPath: expanded, isDirectory: true)
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
                    ? url
                    : nil
            }.value

            guard store.session != nil else { return }
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.directoryURL = directoryURL
            panel.prompt = OrbitL10n.tr("Add Project")
            panel.message = OrbitL10n.tr("Choose a project folder to add to Orbit")

            let response: NSApplication.ModalResponse
            if let hostWindow = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.windowController is MainWorkspaceWindowController && $0.isVisible }) {
                response = await panel.beginSheetModal(for: hostWindow)
            } else {
                response = panel.runModal()
            }
            guard response == .OK, let selectedURL = panel.url, store.session != nil else { return }
            await store.addProjectDirectory(hostId: targetHostId, directory: selectedURL.path)
        }
    }

    private func openActiveWorkspaceInEditor(
        editorId: String?,
        ffiKind: FfiExternalEditorKind?,
        label: String
    ) {
        let cwd = store.activeCwd
        if store.isActiveHostLocal {
            if OrbitExternalEditorService.open(
                path: cwd,
                line: nil,
                preferredEditorId: editorId ?? preferences.preferredExternalEditor
            ) {
                store.showToast(OrbitL10n.fmt("Opened in %@", label), style: .success)
            } else {
                store.showToast(OrbitL10n.fmt("%@ is not installed on this Mac", label), style: .warning)
            }
            return
        }

        let activeHost = store.fleet.activeHost
        let sshTarget = activeHost?.sshAlias
        let resolvedKind: FfiExternalEditorKind = {
            if let ffiKind { return ffiKind }
            switch editorId {
            case "ghostty", "iterm2", "warp", "terminal":
                return .terminal
            default:
                return .terminal
            }
        }()
        guard let desktop = store.session?.desktop else {
            store.showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return
        }
        Task { @MainActor in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.openInEditor(editor: resolvedKind, cwd: cwd, sshTarget: sshTarget)
                }
                store.showToast(OrbitL10n.fmt("Opened in %@", label), style: .success)
            } catch {
                store.lastActionError = error.localizedDescription
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }
}
