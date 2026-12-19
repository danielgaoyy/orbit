import AppKit
import SwiftUI

// MARK: - Raycast Agents + Apple HIG Native Multi-Host macOS Sidebar
// Hosted inside AppKit `NSSplitViewItem(sidebarWithViewController:)` so macOS 14/15 vibrancy
// and macOS 26/27 Liquid Glass apply automatically with zero manual NSVisualEffectView hacks.

/// Canonical native macOS SF Symbols for top-level sidebar navigation rows.
enum OrbitMacSidebarNavIcon {
    static let newConversation = "plus"
    static let automations = "clock"
    static let personalAgent = "sparkles"
}

// MARK: - Visibility-Gated Shared 60s Relative Clock (Zero Per-Row Tasks)

/// Shared 60-second clock observed directly by `OrbitSidebarRelativeTimeText` without spawning
/// per-row `AsyncStream` / `.task` allocations. Automatically pauses when all sidebar views unmount
/// or when `OrbitMacAppVisibilityState.shared.isVisible` becomes `false` (hidden, minimized,
/// occluded, or tray-only), and refreshes immediately on become-visible and Mac wake.
@MainActor
@Observable
final class OrbitSidebarRelativeClock {
    static let shared = OrbitSidebarRelativeClock()

    var nowEpochSec: TimeInterval = Date().timeIntervalSince1970

    @ObservationIgnored private var activeSidebarCount: Int = 0
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?

    private init() {
        OrbitMacAppVisibilityState.shared.addListener(self) { [weak self] _ in
            self?.syncRunningState()
        }
    }

    func sidebarDidAppear() {
        activeSidebarCount += 1
        syncRunningState()
    }

    func sidebarDidDisappear() {
        activeSidebarCount = max(0, activeSidebarCount - 1)
        syncRunningState()
    }

    private func syncRunningState() {
        let shouldRun = activeSidebarCount > 0 && OrbitMacAppVisibilityState.shared.isVisible
        if shouldRun {
            nowEpochSec = Date().timeIntervalSince1970
            if timerTask == nil {
                startObserving()
            }
        } else {
            stopObserving()
        }
    }

    private func startObserving() {
        stopObserving()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeSidebarCount > 0,
                      OrbitMacAppVisibilityState.shared.isVisible else {
                    return
                }
                self.nowEpochSec = Date().timeIntervalSince1970
            }
        }
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                } catch {
                    return
                }
                guard let self,
                      self.activeSidebarCount > 0,
                      OrbitMacAppVisibilityState.shared.isVisible else {
                    return
                }
                self.nowEpochSec = Date().timeIntervalSince1970
            }
        }
    }

    private func stopObserving() {
        timerTask?.cancel()
        timerTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }
}

struct OrbitSidebarRelativeTimeText: View {
    let epochSec: TimeInterval
    var fontSize: CGFloat = 11

    @Environment(\.orbitPalette) private var palette
    private let clock = OrbitSidebarRelativeClock.shared

    var body: some View {
        let label = OrbitMacSidebarPresentation.formatCompactRelativeTime(
            epochSec: epochSec,
            nowEpochSec: clock.nowEpochSec
        )
        Text(label)
            .font(.system(size: fontSize))
            .monospacedDigit()
            .foregroundStyle(palette.fgFaint)
    }
}

// MARK: - Zero-Shift AppKit Inline Rename Field & Native NSSearchField Filter Bar

/// Native AppKit `NSTextField` bridge matching sidebar row typography/insets with zero vertical
/// layout shift, auto-focus + select-all, CJK IME composition safety, Enter/blur commit, and Esc cancel.
struct OrbitMacInlineRenameField: NSViewRepresentable {
    let initialText: String
    let placeholder: String
    let fontSize: CGFloat
    let fontWeight: NSFont.Weight
    let textColor: NSColor
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.stringValue = initialText
        field.placeholderString = placeholder
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.font = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        field.textColor = textColor
        context.coordinator.field = field
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.font = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        field.textColor = textColor
        field.placeholderString = placeholder
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: OrbitMacInlineRenameField
        weak var field: NSTextField?
        private var didFinish: Bool = false

        init(parent: OrbitMacInlineRenameField) {
            self.parent = parent
        }

        private func finishCommit() {
            guard !didFinish else { return }
            didFinish = true
            let value = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if value.isEmpty {
                parent.onCancel()
            } else {
                parent.onCommit(value)
            }
        }

        private func finishCancel() {
            guard !didFinish else { return }
            didFinish = true
            parent.onCancel()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                finishCommit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                finishCancel()
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard !didFinish else { return }
            // If the field was detached from its window mid-edit (e.g. unmounted because inlineRenameTarget
            // moved to another row or the parent collapsed), do not fire a stale blur commit/cancel.
            guard field?.window != nil else {
                didFinish = true
                return
            }
            finishCommit()
        }
    }
}

/// Native AppKit `NSSearchField` bridge for the collapsible sidebar inline filter bar (`⌘⇧F`),
/// intercepting `↑`/`↓`/`↵`/`Esc` cleanly with CJK IME composition safety and nonce-based auto-focus.
struct OrbitMacSidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusNonce: UInt64
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: (_ openInSplit: Bool) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.controlSize = .small
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.placeholderString = placeholder
        field.stringValue = text
        if let cell = field.cell as? NSSearchFieldCell {
            cell.searchButtonCell = nil
            cell.cancelButtonCell = nil
        }
        context.coordinator.field = field
        context.coordinator.lastFocusNonce = focusNonce
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        if field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: OrbitMacSidebarSearchField
        weak var field: NSSearchField?
        var lastFocusNonce: UInt64 = 0

        init(parent: OrbitMacSidebarSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onMoveUp()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onMoveDown()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let openSplit = NSApp.currentEvent?.modifierFlags.contains(.command) == true
                parent.onSubmit(openSplit)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}

/// Non-observable memoization holder keyed on O(1) monotonic snapshot versions (`sidebarSnapshotVersion`
/// and `hostsVersion`), so same-revision sidebar search/filter/read updates invalidate immediately while
/// selection/collapse/hover transitions reuse the parsed structural index with zero O(N) work.
@MainActor
private final class OrbitMacSidebarIndexCache {
    private var cached: OrbitMacSidebarStructuralIndex?
    private var cachedSidebarVersion: UInt64 = .max
    private var cachedHostsVersion: UInt64 = .max

    func resolve(
        sidebar: FfiFleetSidebar?,
        sidebarSnapshotVersion: UInt64,
        hosts: [FfiHostCard],
        hostsVersion: UInt64
    ) -> OrbitMacSidebarStructuralIndex {
        if let cached,
           cachedSidebarVersion == sidebarSnapshotVersion,
           cachedHostsVersion == hostsVersion {
            return cached
        }
        let rebuilt = OrbitMacSidebarStructuralIndex(
            sidebar: sidebar,
            hosts: hosts
        )
        cached = rebuilt
        cachedSidebarVersion = sidebarSnapshotVersion
        cachedHostsVersion = hostsVersion
        return rebuilt
    }
}

// MARK: - Main Sidebar View (Single Flat Virtualized LazyVStack)

struct OrbitMacSidebarView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var sheetHostState: OrbitMacWindowSheetHostState? = nil
    let onNewSession: (_ hostId: String?, _ cwd: String?) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let nativeMetrics = OrbitMacNativeSidebarMetrics.shared
    @State private var indexCache = OrbitMacSidebarIndexCache()
    @State private var actionRouter = OrbitMacSidebarActionRouter()
    @State private var isPresentingAddProjectPanel: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sizing = nativeMetrics.sizing
        let sidebar = store.fleet.sidebar
        let hosts = store.fleet.hosts
        let structuralIndex = indexCache.resolve(
            sidebar: sidebar,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            hosts: hosts,
            hostsVersion: store.fleet.hostsVersion
        )
        let _ = actionRouter.bind(
            store: store,
            preferences: preferences,
            structuralIndex: structuralIndex,
            onNewSession: onNewSession
        )
        let hasFilterActive = store.fleet.filter == .activeUnread
        let activeFilterQuery = store.ui.isSidebarFilterOpen ? store.ui.sidebarFilterQuery : ""
        let flatRows = structuralIndex.buildFlatRows(
            selectedHostId: store.fleet.selectedHostId,
            selectedAgentId: store.fleet.selectedAgentId,
            activeCwd: store.activeCwd,
            isConversationMode: store.workspacePanel == .conversation,
            isDraftNewSession: store.isDraftNewSession,
            hasFilterActive: hasFilterActive,
            bootIsReady: store.bootState == .ready,
            isProjectCollapsed: { store.isProjectCollapsed($0) },
            collapsedWorkspaceIds: store.collapsedWorkspaceIds,
            expandedMoreProjectIds: store.expandedMoreProjectIds,
            isWorkspaceExpanded: { store.isWorkspaceExpandedInSidebar($0) },
            filterQuery: activeFilterQuery,
            nonEmptyDraftKeys: store.composer.nonEmptyDraftKeys,
            keyboardFocusedKey: store.ui.isSidebarFilterOpen ? store.ui.sidebarKeyboardFocusedKey : nil,
            hiddenProjectKeys: store.sidebarPrefs.hiddenProjectKeys,
            threadManualOrder: store.sidebarPrefs.threadManualOrder,
            sortMode: store.fleet.sort,
            organizeStatusByProjectKey: store.cachedOrganizeStatusByProjectKey,
            inlineCreateGroupTarget: store.ui.inlineCreateGroupTarget
        )
        let visibleNavItems = store.ui.isSidebarFilterOpen
            ? OrbitMacSidebarPresentation.visibleNavigationItems(from: flatRows)
            : []
        let archivedCount = store.cachedTotalArchivedCount

        VStack(spacing: 0) {
            // 1. Top Global Navigation: native macOS source-list rows tracking system Sidebar icon size
            VStack(spacing: sizing.rowSpacing) {
                OrbitMacSidebarNavRow(
                    title: OrbitL10n.tr("New Conversation"),
                    systemImage: OrbitMacSidebarNavIcon.newConversation,
                    shortcutHint: "⌘N",
                    isSelected: store.workspacePanel == .conversation && store.isDraftNewSession,
                    sizing: sizing,
                    action: { onNewSession(nil, nil) }
                )

                OrbitMacSidebarNavRow(
                    title: OrbitL10n.tr("Automations"),
                    systemImage: OrbitMacSidebarNavIcon.automations,
                    shortcutHint: nil,
                    isSelected: store.workspacePanel == .automations,
                    sizing: sizing,
                    action: { store.openAutomations() }
                )

                OrbitMacSidebarNavRow(
                    title: OrbitL10n.tr("Personal Agent"),
                    systemImage: OrbitMacSidebarNavIcon.personalAgent,
                    shortcutHint: "⇧⌘O",
                    badgeCount: store.personalAgentNeedsYouCount,
                    badgeTint: palette.warning,
                    isSelected: store.workspacePanel == .personalAgentOverview || store.isActiveSessionPersonalRouter,
                    sizing: sizing,
                    action: { store.openPersonalAgent() }
                )
            }
            .padding(.horizontal, sizing.horizontalOuterPadding)
            .padding(.top, 4)
            .padding(.bottom, 8)

            // 1b. Collapsible Native NSSearchField Inline Filter Bar (⌘⇧F)
            if store.ui.isSidebarFilterOpen {
                sidebarInlineFilterBar(
                    navItems: visibleNavItems,
                    sizing: sizing,
                    palette: palette
                )
                .padding(.horizontal, sizing.horizontalOuterPadding)
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            OrbitMacNativeSidebarSeparator()

            // 2. Truly Virtualized Flat Mission-Control Body (Single LazyVStack + Native Overlay Scrollbar)
            ScrollViewReader { scrollProxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: sizing.rowSpacing) {
                        ForEach(flatRows) { row in
                            flatRowView(
                                row,
                                sizing: sizing,
                                structuralIndex: structuralIndex,
                                archivedCount: archivedCount,
                                palette: palette
                            )
                            .id(row.id)
                        }
                    }
                    .padding(.horizontal, sizing.horizontalOuterPadding)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                }
                .onChange(of: store.sidebarScrollToSelectedNonce, initial: true) { _, _ in
                    guard let scope = store.activeScope else { return }
                    let targetKey = OrbitMacSidebarPresentation.threadKey(hostId: scope.hostId, agentId: scope.agentId)
                    DispatchQueue.main.async {
                        scrollProxy.scrollTo(targetKey, anchor: .center)
                    }
                }
                .onChange(of: store.ui.sidebarKeyboardFocusedKey) { _, focusedKey in
                    guard let focusedKey, store.ui.isSidebarFilterOpen else { return }
                    DispatchQueue.main.async {
                        scrollProxy.scrollTo(focusedKey, anchor: .center)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    // 3. Floating Liquid Glass Sidebar Footer: Settings (Left) + Hosts Status Menu (Right)
                    sidebarNativeFooter(palette: palette, sizing: sizing)
                        .orbitContextMenuBlocker()
                }
            }
        }
        .background {
            if palette.isDark {
                Color(hex: "#0F1015").opacity(0.28)
                    .ignoresSafeArea()
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: store.ui.isSidebarFilterOpen)
        .environment(\.orbitPalette, palette)
        .onAppear {
            OrbitSidebarRelativeClock.shared.sidebarDidAppear()
        }
        .onDisappear {
            OrbitSidebarRelativeClock.shared.sidebarDidDisappear()
        }
        .sheet(
            isPresented: Binding(
                get: {
                    (sheetHostState?.isActiveHost ?? true) && store.remoteFolderPickerHostId != nil
                },
                set: { open in
                    if !open, (sheetHostState?.isActiveHost ?? true) {
                        store.remoteFolderPickerHostId = nil
                    }
                }
            )
        ) {
            if let hostId = store.remoteFolderPickerHostId,
               let host = structuralIndex.hostsById[hostId] {
                OrbitMacRemoteFolderPickerSheet(
                    store: store,
                    host: host,
                    onDismiss: { store.remoteFolderPickerHostId = nil }
                )
                .environment(\.orbitPalette, palette)
            }
        }
    }

    @ViewBuilder
    private func sidebarInlineFilterBar(
        navItems: [OrbitSidebarNavItem],
        sizing: OrbitMacNativeSidebarSizing,
        palette: OrbitPalette
    ) -> some View {
        let trimmed = store.ui.sidebarFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            OrbitMacSidebarSearchField(
                text: Binding(
                    get: { store.ui.sidebarFilterQuery },
                    set: { next in
                        store.ui.sidebarFilterQuery = next
                        let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.isEmpty {
                            store.ui.sidebarKeyboardFocusedKey = nil
                        }
                    }
                ),
                placeholder: OrbitL10n.tr("Filter (@host:, @provider:)"),
                focusNonce: store.ui.sidebarFilterFocusNonce,
                onMoveUp: {
                    store.ui.sidebarKeyboardFocusedKey = OrbitMacSidebarPresentation.stepKeyboardFocusedKey(
                        currentKey: store.ui.sidebarKeyboardFocusedKey,
                        items: navItems,
                        delta: -1
                    )
                },
                onMoveDown: {
                    store.ui.sidebarKeyboardFocusedKey = OrbitMacSidebarPresentation.stepKeyboardFocusedKey(
                        currentKey: store.ui.sidebarKeyboardFocusedKey,
                        items: navItems,
                        delta: 1
                    )
                },
                onSubmit: { openInSplit in
                    let target: OrbitSidebarNavItem? = {
                        if let focused = store.ui.sidebarKeyboardFocusedKey,
                           let match = navItems.first(where: { $0.threadKey == focused }) {
                            return match
                        }
                        return navItems.first
                    }()
                    guard let target else { return }
                    if openInSplit && actionRouter.canOpenInPeerSplit(hostId: target.hostId, agentId: target.agentId) {
                        actionRouter.openInPeerSplit(hostId: target.hostId, agentId: target.agentId, title: target.title)
                    } else {
                        store.selectSession(hostId: target.hostId, agentId: target.agentId)
                    }
                    store.ui.isSidebarFilterOpen = false
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                },
                onCancel: {
                    if !store.ui.sidebarFilterQuery.isEmpty {
                        store.ui.sidebarFilterQuery = ""
                        store.ui.sidebarKeyboardFocusedKey = nil
                    } else {
                        store.ui.isSidebarFilterOpen = false
                        store.ui.sidebarKeyboardFocusedKey = nil
                    }
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 18)

            if !trimmed.isEmpty {
                Text("\(navItems.count)")
                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(navItems.isEmpty ? palette.warning : palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
            }

            Button {
                if !store.ui.sidebarFilterQuery.isEmpty {
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                    store.ui.sidebarFilterFocusNonce &+= 1
                } else {
                    store.ui.isSidebarFilterOpen = false
                    store.ui.sidebarKeyboardFocusedKey = nil
                }
            } label: {
                Image(systemName: trimmed.isEmpty ? "xmark" : "xmark.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help(trimmed.isEmpty ? OrbitL10n.tr("Close filter (Esc)") : OrbitL10n.tr("Clear filter"))
        }
        .padding(.horizontal, 8)
        .frame(height: max(26, sizing.secondaryRowHeight))
        .background(
            RoundedRectangle(cornerRadius: sizing.secondaryCornerRadius, style: .continuous)
                .fill(Color(nsColor: .tertiarySystemFill))
        )
        .overlay(
            RoundedRectangle(cornerRadius: sizing.secondaryCornerRadius, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func flatRowView(
        _ row: OrbitSidebarFlatRow,
        sizing: OrbitMacNativeSidebarSizing,
        structuralIndex: OrbitMacSidebarStructuralIndex,
        archivedCount: Int,
        palette: OrbitPalette
    ) -> some View {
        switch row {
        case let .attentionHeader(count):
            Button {
                store.openPersonalAgent()
            } label: {
                sectionHeader(
                    OrbitL10n.tr("Needs Attention"),
                    count: count,
                    accent: palette.warning,
                    sizing: sizing,
                    palette: palette
                )
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))
            .help(OrbitL10n.tr("Open Personal Agent triage"))

        case let .pinnedHeader(count):
            sectionHeader(
                OrbitL10n.tr("Pinned"),
                count: count,
                accent: nil,
                sizing: sizing,
                palette: palette
            )
            .padding(.top, structuralIndex.attentionItems.isEmpty ? 0 : 12)

        case let .projectsHeader(projectCount, hasFilterActive, anyProjectExpanded):
            let hasLeadingSection = !structuralIndex.attentionItems.isEmpty || !structuralIndex.pinnedItems.isEmpty
            projectsSectionHeader(
                projectIds: structuralIndex.projects.map(\.project.id),
                projectCount: projectCount,
                hasFilterActive: hasFilterActive,
                anyProjectExpanded: anyProjectExpanded,
                archivedCount: archivedCount,
                sizing: sizing,
                palette: palette
            )
            .padding(.top, hasLeadingSection ? 12 : 0)

        case .filterBanner:
            HStack(spacing: 6) {
                Text(OrbitL10n.tr("Showing active & unread"))
                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                    .foregroundStyle(palette.accentSky)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(OrbitL10n.tr("Reset")) {
                    store.setSidebarFilter(.all)
                }
                .buttonStyle(.plain)
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.sectionHeaderHeight)

        case let .projectHeader(model):
            let isRenaming: Bool = {
                if case let .project(pid, _, _, _) = store.ui.inlineRenameTarget {
                    return pid == model.projectId
                }
                return false
            }()
            OrbitMacProjectHeaderRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case let .inlineCreateGroup(_, hostId, projectRoot, moveAgentId):
            OrbitMacInlineCreateGroupRow(
                hostId: hostId,
                projectRoot: projectRoot,
                moveAgentId: moveAgentId,
                sizing: sizing,
                router: actionRouter
            )

        case let .workspaceHeader(model):
            let isRenaming: Bool = {
                if case let .workspace(hid, wid, _) = store.ui.inlineRenameTarget {
                    return hid == model.hostId && wid == model.workspaceId
                }
                return false
            }()
            OrbitMacWorkspaceHeaderRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case let .workspaceEmptyHint(projectId, workspaceId, allMembersPromoted):
            OrbitMacWorkspaceEmptyHintRow(
                projectId: projectId,
                workspaceId: workspaceId,
                allMembersPromoted: allMembersPromoted,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case let .conversation(model):
            let isRenaming: Bool = {
                if case let .conversation(hid, aid, _) = store.ui.inlineRenameTarget {
                    return hid == model.hostId && aid == model.agentId
                }
                return false
            }()
            OrbitMacConversationRow(
                model: model,
                isRenaming: isRenaming,
                sizing: sizing,
                router: actionRouter
            )
            .equatable()

        case .projectEmptyFiltered:
            HStack(spacing: 7) {
                Color.clear
                    .frame(width: 16, height: 16)
                Text(OrbitL10n.tr("No active or unread conversations"))
                    .font(.system(size: sizing.secondaryFontSize))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.secondaryRowHeight)

        case let .projectEmptyAction(_, hostId, primaryCwd):
            Button {
                onNewSession(hostId, primaryCwd)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "plus")
                        .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                        .foregroundStyle(palette.fgMuted.opacity(0.8))
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.tr("New Conversation"))
                        .font(.system(size: sizing.titleFontSize))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.rowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.rowCornerRadius))

        case let .projectShowMore(projectId, hiddenCount):
            Button {
                actionRouter.setProjectShowMore(projectId, expanded: true)
            } label: {
                HStack(spacing: 7) {
                    Color.clear
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.fmt("Show more (%d remaining)", hiddenCount))
                        .font(.system(size: sizing.secondaryFontSize))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.secondaryRowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))

        case let .projectShowLess(projectId):
            Button {
                actionRouter.setProjectShowMore(projectId, expanded: false)
            } label: {
                HStack(spacing: 7) {
                    Color.clear
                        .frame(width: 16, height: 16)
                    Text(OrbitL10n.tr("Show less"))
                        .font(.system(size: sizing.secondaryFontSize))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                }
                .padding(.horizontal, sizing.horizontalInnerPadding)
                .frame(height: sizing.secondaryRowHeight)
            }
            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: false, cornerRadius: sizing.secondaryCornerRadius))

        case let .emptyProjects(hasFilterActive):
            Text(
                hasFilterActive
                    ? OrbitL10n.tr("No active or unread conversations")
                    : OrbitL10n.tr("No projects yet")
            )
            .font(.system(size: sizing.secondaryFontSize))
            .foregroundStyle(palette.fgFaint)
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .padding(.vertical, 6)

        case .emptyFilterResults:
            HStack(spacing: 8) {
                Text(OrbitL10n.tr("No matching conversations"))
                    .font(.system(size: sizing.secondaryFontSize))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(OrbitL10n.tr("Reset")) {
                    store.ui.sidebarFilterQuery = ""
                    store.ui.sidebarKeyboardFocusedKey = nil
                    store.ui.sidebarFilterFocusNonce &+= 1
                }
                .buttonStyle(.plain)
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .foregroundStyle(palette.accentSky)
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func sectionHeader(
        _ title: String,
        count: Int,
        accent: Color?,
        sizing: OrbitMacNativeSidebarSizing,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 5) {
            Text(title.uppercased())
                .font(.system(size: sizing.metaFontSize, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(accent ?? palette.fgMuted)
            Text("\(count)")
                .font(.system(size: sizing.metaFontSize, weight: .medium))
                .monospacedDigit()
                .foregroundStyle((accent ?? palette.fgFaint).opacity(0.85))
            Spacer()
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.sectionHeaderHeight)
    }

    @ViewBuilder
    private func projectsSectionHeader(
        projectIds: [String],
        projectCount: Int,
        hasFilterActive: Bool,
        anyProjectExpanded: Bool,
        archivedCount: Int,
        sizing: OrbitMacNativeSidebarSizing,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 3) {
            Text(OrbitL10n.tr("Projects"))
                .font(.system(size: sizing.metaFontSize, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)

            Spacer(minLength: 4)

            // 1. Sort & Filter Menu (pure Apple HIG native NSMenu: Section headers + Toggle checkmarks)
            Menu {
                Section(OrbitL10n.tr("Sort by")) {
                    Toggle(
                        OrbitL10n.tr("Recent"),
                        isOn: Binding(
                            get: { store.fleet.sort == .recent },
                            set: { if $0 { store.setSidebarSort(.recent) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Name"),
                        isOn: Binding(
                            get: { store.fleet.sort == .alphabetical },
                            set: { if $0 { store.setSidebarSort(.alphabetical) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Custom"),
                        isOn: Binding(
                            get: { store.fleet.sort == .manual },
                            set: { if $0 { store.setSidebarSort(.manual) } }
                        )
                    )
                }

                Section(OrbitL10n.tr("Show")) {
                    Toggle(
                        OrbitL10n.tr("All"),
                        isOn: Binding(
                            get: { store.fleet.filter == .all },
                            set: { if $0 { store.setSidebarFilter(.all) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Active & unread"),
                        isOn: Binding(
                            get: { store.fleet.filter == .activeUnread },
                            set: { if $0 { store.setSidebarFilter(.activeUnread) } }
                        )
                    )
                }

                Section {
                    if projectCount > 1 {
                        Button(anyProjectExpanded ? OrbitL10n.tr("Collapse All") : OrbitL10n.tr("Expand All")) {
                            store.setAllProjectsCollapsed(projectIds, collapsed: anyProjectExpanded)
                        }
                    }

                    Button(
                        archivedCount > 0
                            ? OrbitL10n.fmt("Archived Conversations (%d)", archivedCount)
                            : OrbitL10n.tr("Archived Conversations")
                    ) {
                        store.ui.isArchivedSheetPresented = true
                    }
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hasFilterActive ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 22, height: 22)
                    if hasFilterActive {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 5, height: 5)
                            .offset(x: -1, y: 2)
                    }
                }
                .orbitNativeSidebarMenuIconSurface(isActive: hasFilterActive, cornerRadius: 6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Sort and filter projects"))

            // 3. Add Project Button (Local NSOpenPanel / Remote Folder Browser Sheet)
            addProjectControl(palette: palette)
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.actionHeaderHeight)
    }

    @ViewBuilder
    private func addProjectControl(palette: OrbitPalette) -> some View {
        let hosts = store.fleet.hosts
        if hosts.isEmpty {
            Button(action: onOpenSettings) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
            .help(OrbitL10n.tr("Add Project"))
        } else if hosts.count == 1, let onlyHost = hosts.first {
            Button {
                triggerAddProject(for: onlyHost)
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
            .help(OrbitL10n.tr("Add Project"))
        } else {
            Menu {
                Section(OrbitL10n.tr("Add Project")) {
                    ForEach(hosts, id: \.hostId) { host in
                        Button {
                            triggerAddProject(for: host)
                        } label: {
                            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                            let tag = host.isLocal
                                ? OrbitL10n.tr("Local")
                                : (host.sshAlias?.isEmpty == false ? "SSH" : (isOnline ? OrbitL10n.tr("Online") : OrbitL10n.tr("Offline")))
                            Label("\(host.displayName) · \(tag)", systemImage: host.isLocal ? "laptopcomputer" : "server.rack")
                        }
                    }
                }
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
                    .orbitNativeSidebarMenuIconSurface(isActive: false, cornerRadius: 6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Add Project"))
        }
    }

    private func triggerAddProject(for host: FfiHostCard) {
        if host.isLocal {
            guard !isPresentingAddProjectPanel, store.session != nil else { return }
            isPresentingAddProjectPanel = true
            let candidateCwd = store.activeCwd
            let hostId = host.hostId
            Task { @MainActor in
                defer { isPresentingAddProjectPanel = false }
                // Resolve directory existence off-main so unresponsive/network volumes never stall UI.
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
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.canCreateDirectories = true
                panel.prompt = OrbitL10n.tr("Add Project")
                panel.directoryURL = directoryURL

                let response: NSApplication.ModalResponse
                if let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow, !(hostWindow is NSPanel) {
                    response = await panel.beginSheetModal(for: hostWindow)
                } else {
                    response = panel.runModal()
                }
                if response == .OK, let selectedURL = panel.url, store.session != nil {
                    await store.addProjectDirectory(hostId: hostId, directory: selectedURL.path)
                }
            }
        } else {
            store.remoteFolderPickerHostId = host.hostId
        }
    }

    @ViewBuilder
    private func sidebarNativeFooter(
        palette: OrbitPalette,
        sizing: OrbitMacNativeSidebarSizing
    ) -> some View {
        let hosts = store.fleet.hosts
        let phases: [OrbitHostConnectionPhase] = hosts.map { host in
            switch host.connectionState {
            case .onlineDirect: return .onlineDirect
            case .onlineRelay: return .onlineRelay
            case .connectingDirect: return .connectingDirect
            case .connectingRelay: return .connectingRelay
            case .disconnected: return .disconnected
            }
        }
        let health = OrbitFleetHealthLogic.summarize(phases: phases)
        let isUpdaterBusy: Bool = {
            switch store.updater.status {
            case .checking, .upgradingRemoteFleet: return true
            default: return false
            }
        }()
        let hasUpdateReady = store.updater.status == .readyToRelaunch
        let pillHeight: CGFloat = max(32, sizing.rowHeight + 2)

        OrbitLiquidGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                // Left: Liquid Glass Settings pill button
                Button {
                    store.requestedSettingsSection = nil
                    onOpenSettings()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "gearshape")
                            .font(.system(size: max(12, sizing.iconFontSize - 0.5), weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                        Text(OrbitL10n.tr("Settings"))
                            .font(.system(size: sizing.titleFontSize, weight: .medium))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .lineLimit(1)

                        if isUpdaterBusy {
                            OrbitMacSidebarSpinner(size: 10.5)
                        } else if hasUpdateReady {
                            Circle()
                                .fill(palette.direct)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: pillHeight)
                    .orbitLiquidGlassCapsule(interactive: true)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .fixedSize()
                .orbitPointingHandCursor()
                .orbitKbdTooltip(OrbitL10n.tr("Settings"), shortcut: "⌘,")
                .accessibilityLabel(OrbitL10n.tr("Settings"))

                Spacer(minLength: 6)

                // Right: Liquid Glass Hosts status button (opens Settings → Hosts directly, matching Tauri)
                Button {
                    store.requestedSettingsSection = .hosts
                    onOpenSettings()
                } label: {
                    HStack(spacing: 6) {
                        if hosts.isEmpty && store.bootState != .ready {
                            OrbitMacSidebarSpinner(size: 10.5)
                        } else if health.connecting > 0 {
                            OrbitMacSidebarSpinner(size: 10.5)
                        } else {
                            Circle()
                                .fill(
                                    hosts.isEmpty
                                        ? Color(nsColor: .tertiaryLabelColor)
                                        : health.online == health.total
                                            ? palette.direct
                                            : health.online > 0
                                                ? palette.warning
                                                : Color(nsColor: .tertiaryLabelColor)
                                )
                                .frame(width: 6.5, height: 6.5)
                        }

                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                        Text(footerHostsPillText(hostsEmpty: hosts.isEmpty, health: health))
                            .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: pillHeight)
                    .orbitLiquidGlassCapsule(interactive: true)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .fixedSize()
                .orbitPointingHandCursor()
                .help(footerHostsTooltip(hostsEmpty: hosts.isEmpty, health: health))
                .accessibilityLabel(OrbitL10n.tr("Manage Hosts"))
            }
        }
        .padding(.horizontal, sizing.horizontalOuterPadding + 2)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func footerHostsPillText(hostsEmpty: Bool, health: OrbitFleetHealthSummary) -> String {
        if hostsEmpty {
            return store.bootState == .ready ? OrbitL10n.tr("Offline") : OrbitL10n.tr("Connecting")
        }
        if health.total > 1 {
            return "\(health.online)/\(health.total)"
        }
        if health.connecting > 0 {
            return OrbitL10n.tr("Connecting")
        }
        if health.offline > 0 {
            return OrbitL10n.tr("Offline")
        }
        return "\(health.online)/\(health.total)"
    }

    private func footerHostsTooltip(hostsEmpty: Bool, health: OrbitFleetHealthSummary) -> String {
        if hostsEmpty {
            return store.bootState == .ready ? OrbitL10n.tr("No host connected") : OrbitL10n.tr("Connecting…")
        }
        return OrbitL10n.fmt("%d of %d hosts online", health.online, health.total)
    }
}

// MARK: - Inline Finder-Style "New Group" Creation Row & Top-Level Nav Row

struct OrbitMacInlineCreateGroupRow: View {
    let hostId: String
    let projectRoot: String
    let moveAgentId: String?
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                .foregroundStyle(palette.accentSky)
                .frame(width: 16, height: 16)

            OrbitMacInlineRenameField(
                initialText: "",
                placeholder: OrbitL10n.tr("New group name…"),
                fontSize: sizing.titleFontSize,
                fontWeight: .medium,
                textColor: palette.isDark ? .orbitHex("#F1F2F7") : .orbitHex("#14161D"),
                onCommit: { title in
                    router.commitInlineCreateGroup(
                        hostId: hostId,
                        projectRoot: projectRoot,
                        title: title,
                        moveAgentId: moveAgentId
                    )
                },
                onCancel: {
                    router.cancelInlineCreateGroup()
                }
            )
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(palette.accentSky.opacity(0.75), lineWidth: 1)
            )
        }
        .padding(.leading, sizing.horizontalInnerPadding + 10)
        .padding(.trailing, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
    }
}

struct OrbitMacSidebarNavRow: View {
    let title: String
    let systemImage: String
    let shortcutHint: String?
    var badgeCount: Int = 0
    var badgeTint: Color? = nil
    let isSelected: Bool
    var showTrailingSpinner: Bool = false
    var showUpdateDot: Bool = false
    let sizing: OrbitMacNativeSidebarSizing
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.system(size: sizing.iconFontSize, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(
                        isSelected || isHovered
                            ? palette.fgPrimary
                            : palette.fgMuted.opacity(palette.isDark ? 0.84 : 0.90)
                    )
                    .frame(width: 16, height: 16)

                Text(title)
                    .font(.system(size: sizing.titleFontSize, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        isSelected || isHovered
                            ? palette.fgPrimary
                            : palette.fgSecondary.opacity(palette.isDark ? 0.86 : 0.90)
                    )
                    .lineLimit(1)

                Spacer(minLength: 4)

                if showTrailingSpinner {
                    OrbitMacSidebarSpinner(size: 11)
                } else if showUpdateDot {
                    Circle()
                        .fill(palette.accentSky)
                        .frame(width: 6, height: 6)
                } else if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: sizing.metaFontSize, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(badgeTint ?? palette.fgMuted)
                } else if let shortcutHint, isHovered {
                    OrbitMacKbdBadge(shortcutHint, compact: true)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            OrbitMacSidebarRowButtonStyle(
                isSelected: isSelected,
                externalHovered: isHovered,
                cornerRadius: sizing.rowCornerRadius
            )
        )
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(OrbitMotion.fast) {
                    isHovered = hovering
                }
            }
        }
        .help(shortcutHint.map { "\(title) (\($0))" } ?? title)
        .accessibilityLabel(title)
        .accessibilityValue(badgeCount > 0 ? OrbitL10n.fmt("%d pending", badgeCount) : "")
    }
}
