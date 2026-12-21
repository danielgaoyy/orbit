import AppKit
import Foundation
import SwiftUI

// MARK: - Shared Native macOS 26+ Liquid Glass Floating Panel Backdrop

@MainActor
final class OrbitMacGlassPanelBackdrop {
    nonisolated static let cornerRadius: CGFloat = 18

    let rootView: NSView
    private let legacyVisualEffectView: NSVisualEffectView?

    var usesNativeLiquidGlass: Bool {
        legacyVisualEffectView == nil
    }

    init(frame: NSRect, cornerRadius: CGFloat = OrbitMacGlassPanelBackdrop.cornerRadius) {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.cornerRadius = cornerRadius
            glass.style = .regular
            let inner = NSView(frame: glass.bounds)
            inner.autoresizingMask = [.width, .height]
            glass.contentView = inner
            self.rootView = glass
            self.legacyVisualEffectView = nil
        } else {
            let visualEffect = NSVisualEffectView(frame: frame)
            visualEffect.material = .popover
            visualEffect.blendingMode = .behindWindow
            // Start `.inactive` while hidden and toggle `.active` on present so hidden panels cost zero blur.
            visualEffect.state = .inactive
            visualEffect.wantsLayer = true
            visualEffect.layer?.cornerRadius = cornerRadius
            visualEffect.layer?.masksToBounds = true
            self.rootView = visualEffect
            self.legacyVisualEffectView = visualEffect
        }
    }

    func setActive(_ active: Bool) {
        legacyVisualEffectView?.state = active ? .active : .inactive
    }

    var mountedSubviewsCount: Int {
        if #available(macOS 26.0, *), let glass = rootView as? NSGlassEffectView, let content = glass.contentView {
            return content.subviews.count
        }
        return rootView.subviews.count
    }

    func mount(_ subview: NSView) {
        let host: NSView = {
            if #available(macOS 26.0, *), let glass = rootView as? NSGlassEffectView, let content = glass.contentView {
                return content
            }
            return rootView
        }()
        subview.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(subview)
        NSLayoutConstraint.activate([
            subview.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            subview.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            subview.topAnchor.constraint(equalTo: host.topAnchor),
            subview.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }
}

// MARK: - Raycast-Inspired Floating Liquid Glass Command Palette (`⌘K`)

@MainActor
public final class OrbitMacCommandPalettePanel: NSPanel {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onAction: (OrbitMacPaletteAction) -> Void
    private let onOpenQuickOpen: (() -> Void)?
    private let onEnsureWorkspaceWindow: (() -> Void)?
    private var openNonce: Int = 0
    private var initialPrefix: String = ""
    private weak var lastParentWindow: NSWindow?
    private var fallbackQuickOpenPanel: OrbitMacQuickOpenPanel?
    private let glassBackdrop: OrbitMacGlassPanelBackdrop
    private var hostingView: NSHostingView<OrbitMacCommandPaletteContentView>?
    private var isOrderingOut: Bool = false

    var mountedContentHostCountForTest: Int {
        glassBackdrop.mountedSubviewsCount
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onAction: @escaping (OrbitMacPaletteAction) -> Void,
        onOpenQuickOpen: (() -> Void)? = nil,
        onEnsureWorkspaceWindow: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.onAction = onAction
        self.onOpenQuickOpen = onOpenQuickOpen
        self.onEnsureWorkspaceWindow = onEnsureWorkspaceWindow

        let panelRect = NSRect(x: 0, y: 0, width: 660, height: 480)
        let backdrop = OrbitMacGlassPanelBackdrop(frame: panelRect)
        self.glassBackdrop = backdrop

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
        contentView = backdrop.rootView
    }

    public func presentCentered() {
        present(in: NSApp.keyWindow ?? NSApp.mainWindow, initialPrefix: "")
    }

    public func present(in parentWindow: NSWindow?, initialPrefix: String = "") {
        self.lastParentWindow = parentWindow
        self.initialPrefix = initialPrefix
        openNonce &+= 1
        glassBackdrop.setActive(true)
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
            if chord == OrbitKeyChord(key: "W", modifiers: [.mod]) {
                dismiss()
                return true
            }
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
        glassBackdrop.setActive(false)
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
        glassBackdrop.mount(content)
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
            self.onEnsureWorkspaceWindow?()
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
            onEnsureWorkspaceWindow: { [weak self] in
                self?.onEnsureWorkspaceWindow?()
            },
            onDismiss: { [weak self] in
                self?.orderOut(nil)
            }
        )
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
    let onEnsureWorkspaceWindow: () -> Void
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
    @State var fileScoringTask: Task<Void, Never>?
    @State var fileScoringGeneration: UInt64 = 0
    @State var asyncFileRows: [OrbitMacPaletteRow] = []
    @State var asyncFileRowsKey: String = ""
    @State var sections: [OrbitMacPaletteSectionGroup] = []
    @State var flatRows: [OrbitMacPaletteRow] = []

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        openNonce: Int,
        initialPrefix: String,
        onPaletteAction: @escaping (OrbitMacPaletteAction) -> Void,
        onOpenQuickOpen: @escaping () -> Void,
        onEnsureWorkspaceWindow: @escaping () -> Void = {},
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.openNonce = openNonce
        self.initialPrefix = initialPrefix
        self.onPaletteAction = onPaletteAction
        self.onOpenQuickOpen = onOpenQuickOpen
        self.onEnsureWorkspaceWindow = onEnsureWorkspaceWindow
        self.onDismiss = onDismiss
        self._query = State(initialValue: initialPrefix)
    }

    private var parsedQuery: (mode: OrbitMacPaletteMode, body: String) {
        OrbitMacPaletteMode.parse(query)
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let parsed = parsedQuery
        let rows = flatRows
        let selectedRowId = rows.indices.contains(selectedIndex) ? rows[selectedIndex].id : nil
        let activeFilesCount = OrbitMacPaletteHelpers.resolvedWorkspaceFiles(store: store).count

        VStack(spacing: 0) {
            // Search input header
            HStack(spacing: 12) {
                Image(systemName: leadingSearchIcon(for: parsed.mode))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(parsed.mode == .all ? palette.fgMuted : palette.accentSky)
                    .frame(width: 20)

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
                .frame(height: 26)

                if isSearchingMessages {
                    OrbitMacActivitySpinner(.inline)
                }

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13.5))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                    .help(OrbitL10n.tr("Clear search"))
                } else {
                    OrbitMacKbdBadge("Esc", compact: true)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 54)

            OrbitMacHairline()
                .opacity(0.65)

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
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(sections) { group in
                                sectionHeader(group.kind, palette: palette)
                                VStack(spacing: 1) {
                                    ForEach(group.rows) { row in
                                        let isSelected = row.id == selectedRowId
                                        OrbitMacPaletteRowView(
                                            row: row,
                                            isSelected: isSelected,
                                            palette: palette,
                                            onSelect: { execute(row) }
                                        )
                                        .equatable()
                                        .id(row.id)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                    .orbitGlassScrollEdgeEffect(.vertical)
                    .onChange(of: selectedIndex) { _, nextIdx in
                        if rows.indices.contains(nextIdx) {
                            proxy.scrollTo(rows[nextIdx].id, anchor: .center)
                        }
                    }
                }
            }

            OrbitMacHairline()
                .opacity(0.65)

            // Footer with borderless glass mode pills + whisper-quiet keyboard hints
            HStack(spacing: 4) {
                ForEach(OrbitMacPaletteMode.allCases, id: \.rawValue) { mode in
                    let active = parsed.mode == mode
                    Button {
                        switchMode(to: mode)
                    } label: {
                        Text(mode.pillLabel)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? palette.fgPrimary : palette.fgMuted)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(
                                Capsule().fill(
                                    active
                                        ? (palette.isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.08))
                                        : Color.clear
                                )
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
            .padding(.horizontal, 14)
            .frame(height: 38)
        }
        .overlay {
            if #unavailable(macOS 26.0) {
                RoundedRectangle(cornerRadius: OrbitMacGlassPanelBackdrop.cornerRadius, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.5)
            }
        }
        .environment(\.orbitPalette, palette)
        .onAppear {
            prepareOnOpen()
        }
        .onDisappear {
            ftsSearchTask?.cancel()
            ftsSearchTask = nil
            editorLoadTask?.cancel()
            editorLoadTask = nil
            fileScoringTask?.cancel()
            fileScoringTask = nil
            fileScoringGeneration &+= 1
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
    private func sectionHeader(_ kind: OrbitMacPaletteSectionKind, palette: OrbitPalette) -> some View {
        HStack(spacing: 6) {
            if kind == .needsApproval {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
            }
            Text(kind.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(kind == .needsApproval ? palette.warning : palette.fgFaint)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }

    private func prepareOnOpen() {
        recents = OrbitMacPaletteHelpers.loadPaletteRecents()
        selectedIndex = 0
        messageHits = []
        isSearchingMessages = false
        fileScoringTask?.cancel()
        fileScoringTask = nil
        fileScoringGeneration &+= 1
        asyncFileRows = []
        asyncFileRowsKey = ""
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
            onEnsureWorkspaceWindow()
            store.toggleOverviewPanel(preferences: preferences)

        case .openWorkspaceDirectory:
            onDismiss()
            onEnsureWorkspaceWindow()
            store.ui.isWorkspaceDirectoryOpen = true
            store.ui.workspaceDirectoryFocusNonce &+= 1

        case .nextAttention:
            onDismiss()
            onEnsureWorkspaceWindow()
            _ = store.jumpToNextAttentionItem()

        case .quickOpenFile:
            onOpenQuickOpen()

        case let .openInspectorTab(kind, title):
            onDismiss()
            onEnsureWorkspaceWindow()
            store.openInspectorTab(kind, title: title)

        case .openWorktreeHandoff:
            onDismiss()
            onEnsureWorkspaceWindow()
            if let scope = store.activeScope {
                store.openWorktreeHandoffSheet(hostId: scope.hostId, agentId: scope.agentId, direction: nil)
            } else {
                store.showToast(OrbitL10n.tr("Select a conversation first"), style: .info)
            }

        case .openExportTranscript:
            onDismiss()
            onEnsureWorkspaceWindow()
            store.openExportTranscriptSheet()

        case .openCopyCodeBlocks:
            onDismiss()
            onEnsureWorkspaceWindow()
            store.openCopyCodeBlocksSheet()

        case .openPairingQr:
            onDismiss()
            onEnsureWorkspaceWindow()
            store.openPairingQrSheet()

        case .openArchivedSheet:
            onDismiss()
            onEnsureWorkspaceWindow()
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
            onEnsureWorkspaceWindow()
            store.openAutomations()

        case .openPersonalAgent:
            onDismiss()
            onEnsureWorkspaceWindow()
            store.openPersonalAgent()

        case let .switchTheme(mode):
            onDismiss()
            store.persistThemeMode(mode)

        case let .forkConversation(worktree):
            onDismiss()
            onEnsureWorkspaceWindow()
            store.forkActiveSession(upToSeq: nil, worktree: worktree)

        case .cyclePermissionMode:
            onDismiss()
            onEnsureWorkspaceWindow()
            guard store.workspacePanel == .conversation,
                  !store.isActiveConversationPersonalAgent else {
                return
            }
            let modes = OrbitMacComposerLogic.standardPermissionModes
            guard !modes.isEmpty else { return }
            let current = store.effectiveComposerMode
            let nextIndex = modes.firstIndex(of: current).map { ($0 + 1) % modes.count } ?? 0
            let next = modes[nextIndex]
            store.selectComposerMode(next)
            store.showToast(
                OrbitL10n.fmt("Permission mode: %@", OrbitMacComposerLogic.permissionModeLabel(next)),
                style: .info
            )

        case .toggleFastMode:
            onDismiss()
            onEnsureWorkspaceWindow()
            store.setComposerFastMode(!store.effectiveComposerFastMode)

        case let .stepWorkspaceSession(delta):
            onDismiss()
            onEnsureWorkspaceWindow()
            _ = store.stepWorkspaceSession(delta: delta)

        case .reopenClosedInspectorTab:
            onDismiss()
            onEnsureWorkspaceWindow()
            _ = store.reopenLastClosedSideTab()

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
            onEnsureWorkspaceWindow()
            store.ui.isOnboardingPresented = true

        case .checkForUpdates:
            onDismiss()
            store.updater.checkForUpdates()
            if case let .unavailable(detail) = store.updater.status {
                store.showToast(detail, style: .info)
            }

        case .undoLastArchive:
            onDismiss()
            onEnsureWorkspaceWindow()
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
            onEnsureWorkspaceWindow()
            _ = OrbitMacPaletteHelpers.recordQuickOpenRecent(path: path)
            OrbitMacPaletteHelpers.openFileInInspector(
                store: store,
                preferences: preferences,
                path: path,
                line: line
            )

        case let .jumpToMessage(hostId, agentId, seq):
            onDismiss()
            onEnsureWorkspaceWindow()
            store.selectSession(hostId: hostId, agentId: agentId, jumpToSeq: seq)

        case let .unarchiveAndOpen(hostId, agentId):
            onDismiss()
            onEnsureWorkspaceWindow()
            store.unarchiveConversation(hostId: hostId, agentId: agentId)
        }
    }

    private func presentAddProjectOpenPanel() {
        let targetHostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
        guard let targetHostId else {
            store.showToast(OrbitL10n.tr("Connect a host before adding a project"), style: .warning)
            return
        }
        onEnsureWorkspaceWindow()
        OrbitProjectFolderPicker.presentForHost(
            store: store,
            hostId: targetHostId,
            candidateCwd: store.activeCwd,
            onEnsureWorkspaceWindow: onEnsureWorkspaceWindow
        )
    }

    private func openActiveWorkspaceInEditor(
        editorId: String?,
        ffiKind: FfiExternalEditorKind?,
        label: String
    ) {
        OrbitExternalEditorService.openWorkspaceOrFile(
            store: store,
            preferences: preferences,
            pathOrCwd: store.activeCwd,
            line: nil,
            explicitEditorId: editorId,
            explicitFfiKind: ffiKind,
            showSuccessToastLabel: label
        )
    }
}
