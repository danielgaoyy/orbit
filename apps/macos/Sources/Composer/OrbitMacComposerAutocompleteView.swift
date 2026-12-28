import AppKit
import SwiftUI

// MARK: - Upward-Anchored Zero-Layout-Shift In-Lane Autocomplete Overlay

/// Anchors `OrbitMacComposerAutocompleteStrip` 8pt above the Composer pill directly inside the
/// enclosing `OrbitStageConversationLaneView` (or `window.contentView` fallback) using local
/// AppKit view coordinates. This avoids all multi-monitor `NSPanel` screen-coordinate glitches,
/// keeps full mouse/scroll hit-testing outside `bottomDockHostingView.bounds`, never shifts
/// Plan/Goal/Queue shelves or Stage scroll insets, and never steals keyboard/IME focus from
/// `OrbitMacComposerTextView`.
struct OrbitMacComposerAutocompleteFloatingOverlay: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var state: OrbitMacComposerAutocompleteState
    @Bindable var preferences: OrbitMacWindowPreferences
    let onSelect: (OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void

    var body: some View {
        let layoutVersion = computeLayoutVersion()
        OrbitAutocompletePanelAnchorRepresentable(
            store: store,
            state: state,
            preferences: preferences,
            isVisible: state.isVisible,
            layoutVersion: layoutVersion,
            onSelect: onSelect
        )
        .frame(maxWidth: .infinity)
        .frame(height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func computeLayoutVersion() -> Int {
        var hasher = Hasher()
        hasher.combine(state.isVisible)
        hasher.combine(state.items.count)
        hasher.combine(state.isSearchingSymbols)
        hasher.combine(state.showEmptySymbolState)
        hasher.combine(state.activeToken?.trigger == .slash)
        hasher.combine(state.activeToken?.query.isEmpty ?? true)
        return hasher.finalize()
    }
}

@MainActor
private final class OrbitAutocompleteAnchorNSView: NSView {
    var onGeometryChanged: (() -> Void)?
    var onHierarchyChanged: (() -> Void)?
    var onWindowChanged: ((NSWindow?) -> Void)?

    override func layout() {
        super.layout()
        onGeometryChanged?()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onGeometryChanged?()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        onHierarchyChanged?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onHierarchyChanged?()
        onWindowChanged?(window)
    }
}

private struct OrbitWeakNSViewBox {
    weak var view: NSView?
}

private struct OrbitAutocompletePanelAnchorRepresentable: NSViewRepresentable {
    let store: OrbitMacAppStore
    let state: OrbitMacComposerAutocompleteState
    let preferences: OrbitMacWindowPreferences
    let isVisible: Bool
    let layoutVersion: Int
    let onSelect: (OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> OrbitAutocompleteAnchorNSView {
        let view = OrbitAutocompleteAnchorNSView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.anchorView = view
        view.onGeometryChanged = { [weak coordinator] in
            coordinator?.repositionIfVisible()
        }
        view.onHierarchyChanged = { [weak coordinator] in
            coordinator?.refreshAncestorGeometryObservers()
        }
        view.onWindowChanged = { [weak coordinator] newWindow in
            coordinator?.handleWindowChanged(newWindow)
        }
        return view
    }

    func updateNSView(_ nsView: OrbitAutocompleteAnchorNSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.anchorView = nsView
        coordinator.sync(
            isVisible: isVisible,
            layoutVersion: layoutVersion,
            store: store,
            state: state,
            preferences: preferences,
            onSelect: onSelect
        )
    }

    static func dismantleNSView(_ nsView: OrbitAutocompleteAnchorNSView, coordinator: Coordinator) {
        nsView.onGeometryChanged = nil
        nsView.onHierarchyChanged = nil
        nsView.onWindowChanged = nil
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator {
        weak var anchorView: OrbitAutocompleteAnchorNSView?
        private weak var observedWindow: NSWindow?
        private weak var observedState: OrbitMacComposerAutocompleteState?
        private weak var lastStore: OrbitMacAppStore?
        private weak var lastPreferences: OrbitMacWindowPreferences?
        private var lastOnSelect: ((OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void)?
        private var windowObservers: [NSObjectProtocol] = []
        private var observedAncestors: [OrbitWeakNSViewBox] = []
        private var ancestorObservers: [NSObjectProtocol] = []
        private weak var observedContainer: NSView?
        private var hostingController: NSHostingController<OrbitMacComposerAutocompleteStrip>?
        private var currentIsVisible: Bool = false
        private var lastLayoutVersion: Int = 0
        private var pendingRepositionScheduled: Bool = false

        /// Strict CoreAnimation layer z-order above in-window `GlassEffectContainer` & `NSScrollView`
        /// layers so Composer shelves or transcript controls can never composite in front of `/` or `@`.
        static let overlayZPosition: CGFloat = 1000

        private func isWindowEligibleToPresent(_ parentWindow: NSWindow) -> Bool {
            parentWindow.isVisible
                && !parentWindow.isMiniaturized
                && parentWindow.attachedSheet == nil
        }

        private func resolveHostContainer(for anchor: NSView, in parentWindow: NSWindow) -> NSView? {
            var cursor = anchor.superview
            while let current = cursor {
                if current is OrbitStageConversationLaneView {
                    return current
                }
                cursor = current.superview
            }
            return parentWindow.contentView
        }

        func sync(
            isVisible: Bool,
            layoutVersion: Int,
            store: OrbitMacAppStore,
            state: OrbitMacComposerAutocompleteState,
            preferences: OrbitMacWindowPreferences,
            onSelect: @escaping (OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void
        ) {
            let visibilityChanged = currentIsVisible != isVisible
            let versionChanged = lastLayoutVersion != layoutVersion
            currentIsVisible = isVisible
            lastLayoutVersion = layoutVersion
            observedState = state
            lastStore = store
            lastPreferences = preferences
            lastOnSelect = onSelect

            guard let anchor = anchorView,
                  let parentWindow = anchor.window else {
                hidePanel()
                return
            }

            observeWindowIfNeeded(parentWindow)

            guard isVisible else {
                hidePanel()
                return
            }

            if parentWindow.isMiniaturized || parentWindow.attachedSheet != nil {
                hidePanel()
                DispatchQueue.main.async { [weak state] in
                    state?.dismissCurrent()
                }
                return
            }

            guard isWindowEligibleToPresent(parentWindow) else {
                hidePanel()
                return
            }

            presentOrUpdatePanel(
                parentWindow: parentWindow,
                store: store,
                state: state,
                preferences: preferences,
                onSelect: onSelect,
                scheduleDeferred: visibilityChanged || versionChanged
            )
        }

        private func presentOrUpdatePanel(
            parentWindow: NSWindow,
            store: OrbitMacAppStore,
            state: OrbitMacComposerAutocompleteState,
            preferences: OrbitMacWindowPreferences,
            onSelect: @escaping (OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void,
            scheduleDeferred: Bool
        ) {
            let strip = OrbitMacComposerAutocompleteStrip(
                store: store,
                state: state,
                preferences: preferences,
                onSelect: onSelect
            )

            let activeHC: NSHostingController<OrbitMacComposerAutocompleteStrip>
            if let existingHC = hostingController {
                existingHC.rootView = strip
                activeHC = existingHC
            } else {
                let createdHC = NSHostingController(rootView: strip)
                createdHC.sizingOptions = []
                createdHC.view.translatesAutoresizingMaskIntoConstraints = true
                createdHC.view.wantsLayer = true
                createdHC.view.clipsToBounds = false
                createdHC.view.layer?.zPosition = Self.overlayZPosition
                hostingController = createdHC
                activeHC = createdHC
            }

            guard let container = resolveHostContainer(for: anchorView ?? NSView(), in: parentWindow) else {
                hidePanel()
                return
            }
            if activeHC.view.superview !== container {
                activeHC.view.removeFromSuperview()
                container.addSubview(activeHC.view, positioned: .above, relativeTo: nil)
                observedContainer = container
            } else {
                // Keep autocomplete stacked above Composer pill & shelves.
                container.addSubview(activeHC.view, positioned: .above, relativeTo: nil)
            }
            activeHC.view.wantsLayer = true
            activeHC.view.layer?.zPosition = Self.overlayZPosition

            refreshAncestorGeometryObservers()
            repositionNow()
            activeHC.view.isHidden = false
            if scheduleDeferred {
                scheduleDeferredReposition()
            }
        }

        private func refreshPresentationForWindowState() {
            guard currentIsVisible,
                  let state = observedState,
                  state.isVisible,
                  let anchor = anchorView,
                  let parentWindow = anchor.window else {
                hidePanel()
                return
            }
            if parentWindow.isMiniaturized || parentWindow.attachedSheet != nil {
                state.dismissCurrent()
                currentIsVisible = false
                hidePanel()
                return
            }
            guard isWindowEligibleToPresent(parentWindow),
                  let store = lastStore,
                  let preferences = lastPreferences,
                  let onSelect = lastOnSelect else {
                hidePanel()
                return
            }
            presentOrUpdatePanel(
                parentWindow: parentWindow,
                store: store,
                state: state,
                preferences: preferences,
                onSelect: onSelect,
                scheduleDeferred: true
            )
        }

        private func dismissStateAndHidePanel() {
            if let state = observedState, state.isVisible {
                state.dismissCurrent()
            }
            currentIsVisible = false
            hidePanel()
        }

        func handleWindowChanged(_ newWindow: NSWindow?) {
            if let newWindow {
                observeWindowIfNeeded(newWindow)
                if currentIsVisible {
                    refreshPresentationForWindowState()
                } else {
                    clearAncestorGeometryObservers()
                }
            } else {
                hidePanel()
                clearWindowObservers()
            }
        }

        func repositionIfVisible() {
            guard currentIsVisible, hostingController?.view.isHidden == false else { return }
            scheduleDeferredReposition()
        }

        func teardown() {
            currentIsVisible = false
            clearAncestorGeometryObservers()
            clearWindowObservers()
            hostingController?.view.removeFromSuperview()
            hostingController = nil
            observedContainer = nil
        }

        private func hidePanel() {
            clearAncestorGeometryObservers()
            guard let hostView = hostingController?.view else { return }
            hostView.isHidden = true
            hostView.removeFromSuperview()
            observedContainer = nil
        }

        private func scheduleDeferredReposition() {
            guard !pendingRepositionScheduled else { return }
            pendingRepositionScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingRepositionScheduled = false
                if self.currentIsVisible,
                   let parentWindow = self.anchorView?.window,
                   self.isWindowEligibleToPresent(parentWindow) {
                    self.repositionNow()
                }
            }
        }

        private func repositionNow() {
            guard currentIsVisible,
                  let anchor = anchorView,
                  let parentWindow = anchor.window,
                  isWindowEligibleToPresent(parentWindow),
                  let hc = hostingController,
                  let container = observedContainer ?? resolveHostContainer(for: anchor, in: parentWindow) else {
                return
            }

            let anchorInContainer = anchor.convert(anchor.bounds, to: container)
            let pillWidth = max(240, floor(anchorInContainer.width))
            guard pillWidth > 10 else { return }

            let fittedSize = hc.sizeThatFits(in: CGSize(width: pillWidth, height: 296))
            let measuredHeight = fittedSize.height > 1 ? ceil(fittedSize.height) : 56
            let desiredHeight = min(296, max(38, measuredHeight))

            let gap: CGFloat = 8
            let topMargin: CGFloat = container.safeAreaInsets.top + 8
            let clampedX = min(
                max(8, anchorInContainer.minX),
                max(8, container.bounds.width - pillWidth - 8)
            )

            let originY: CGFloat
            let finalHeight: CGFloat
            if container.isFlipped {
                let availableAbove = max(38, floor(anchorInContainer.minY - gap - topMargin))
                finalHeight = min(desiredHeight, availableAbove)
                originY = anchorInContainer.minY - gap - finalHeight
            } else {
                let yAbove = anchorInContainer.maxY + gap
                let availableAbove = max(38, floor(container.bounds.height - yAbove - topMargin))
                finalHeight = min(desiredHeight, availableAbove)
                originY = yAbove
            }

            let targetFrame = NSRect(
                x: round(clampedX),
                y: round(originY),
                width: round(pillWidth),
                height: round(finalHeight)
            )
            if hc.view.frame != targetFrame {
                hc.view.frame = targetFrame
            }
            hc.view.layoutSubtreeIfNeeded()
        }

        /// Observes `frameDidChangeNotification` / `boundsDidChangeNotification` up the enclosing
        /// dock & split-view ancestor chain strictly while the autocomplete panel is visible, and
        /// coalesces repositions via `scheduleDeferredReposition()`.
        func refreshAncestorGeometryObservers() {
            guard currentIsVisible else {
                clearAncestorGeometryObservers()
                return
            }
            var chain: [NSView] = []
            var cursor = anchorView?.superview
            while let current = cursor {
                chain.append(current)
                cursor = current.superview
            }

            let matchesExisting = chain.count == observedAncestors.count
                && zip(chain, observedAncestors).allSatisfy { $0 === $1.view }
            guard !matchesExisting else { return }

            clearAncestorGeometryObservers()
            guard !chain.isEmpty else { return }

            observedAncestors = chain.map { OrbitWeakNSViewBox(view: $0) }
            let nc = NotificationCenter.default
            for ancestor in chain {
                if !ancestor.postsFrameChangedNotifications {
                    ancestor.postsFrameChangedNotifications = true
                }
                ancestorObservers.append(
                    nc.addObserver(forName: NSView.frameDidChangeNotification, object: ancestor, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.repositionIfVisible()
                        }
                    }
                )
                if ancestor is NSClipView {
                    if !ancestor.postsBoundsChangedNotifications {
                        ancestor.postsBoundsChangedNotifications = true
                    }
                    ancestorObservers.append(
                        nc.addObserver(forName: NSView.boundsDidChangeNotification, object: ancestor, queue: .main) { [weak self] _ in
                            MainActor.assumeIsolated {
                                self?.repositionIfVisible()
                            }
                        }
                    )
                }
            }
        }

        private func clearAncestorGeometryObservers() {
            let nc = NotificationCenter.default
            for token in ancestorObservers {
                nc.removeObserver(token)
            }
            ancestorObservers.removeAll()
            observedAncestors.removeAll()
        }

        private func observeWindowIfNeeded(_ window: NSWindow) {
            guard observedWindow !== window else { return }
            clearWindowObservers()
            observedWindow = window
            let nc = NotificationCenter.default
            windowObservers.append(
                nc.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.repositionIfVisible()
                    }
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.repositionIfVisible()
                    }
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.refreshPresentationForWindowState()
                    }
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.dismissStateAndHidePanel()
                    }
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.willMiniaturizeNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.dismissStateAndHidePanel()
                    }
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.willBeginSheetNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.dismissStateAndHidePanel()
                    }
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.refreshPresentationForWindowState()
                    }
                }
            )
            windowObservers.append(
                nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.dismissStateAndHidePanel()
                    }
                }
            )
        }

        private func clearWindowObservers() {
            let nc = NotificationCenter.default
            for token in windowObservers {
                nc.removeObserver(token)
            }
            windowObservers.removeAll()
            observedWindow = nil
        }
    }
}

// MARK: - Raycast-Style Floating Liquid Glass Autocomplete Strip (Grouped `/` + Rich 10-Kind `@`)

struct OrbitMacComposerAutocompleteStrip: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var state: OrbitMacComposerAutocompleteState
    @Bindable var preferences: OrbitMacWindowPreferences
    let onSelect: (OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void

    var body: some View {
        // Only mount the source observer & list when a `/` or `@` trigger is actually active,
        // so normal typing subscribes to ZERO workspaceFiles / slashCommands / sidebar observables.
        if let token = state.activeToken {
            OrbitMacComposerAutocompleteActiveContent(
                store: store,
                state: state,
                token: token,
                preferences: preferences,
                onSelect: onSelect
            )
        }
    }
}

private struct OrbitMacComposerAutocompleteActiveContent: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var state: OrbitMacComposerAutocompleteState
    let token: OrbitComposerActiveToken
    @Bindable var preferences: OrbitMacWindowPreferences
    let onSelect: (OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let items = state.items
        let selectedIdx = state.clampedSelectedIndex
        let selectedId = items.indices.contains(selectedIdx) ? items[selectedIdx].id : nil
        let palette = preferences.resolvedPalette(for: colorScheme)
        let isUnfilteredSlash = token.trigger == .slash && token.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let activeMode = (!store.isDraftNewSession ? store.activeAgent?.mode : nil) ?? store.draftMode
        let isFastActive = store.effectiveComposerFastMode
        let firstSymbolIndex = token.trigger == .at ? items.firstIndex(where: { $0.kind == .codeSymbol }) : nil

        Group {
            if !items.isEmpty || state.isSearchingSymbols || state.showEmptySymbolState {
                VStack(alignment: .leading, spacing: 0) {
                    if items.isEmpty {
                        HStack(spacing: 8) {
                            if state.isSearchingSymbols {
                                OrbitMacActivitySpinner(.compact)
                                Text(OrbitL10n.tr("composer.searchingSymbols", defaultValue: "Searching symbols…"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgSecondary)
                            } else {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                                Text(OrbitL10n.tr("composer.noMentionMatches", defaultValue: "No matching files or symbols"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    } else if items.count <= 6 {
                        autocompleteRowsStack(
                            items: items,
                            selectedId: selectedId,
                            isUnfilteredSlash: isUnfilteredSlash,
                            firstSymbolIndex: firstSymbolIndex,
                            activeMode: activeMode,
                            isFastActive: isFastActive,
                            palette: palette
                        )
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView(.vertical, showsIndicators: true) {
                                autocompleteRowsStack(
                                    items: items,
                                    selectedId: selectedId,
                                    isUnfilteredSlash: isUnfilteredSlash,
                                    firstSymbolIndex: firstSymbolIndex,
                                    activeMode: activeMode,
                                    isFastActive: isFastActive,
                                    palette: palette
                                )
                            }
                            .frame(maxHeight: 280)
                            .orbitGlassScrollEdgeEffect(.vertical)
                            .onChange(of: selectedId) { _, nextId in
                                guard let nextId else { return }
                                let anim = OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)
                                withAnimation(anim) {
                                    proxy.scrollTo(nextId)
                                }
                            }
                        }
                    }
                }
                // Transient completion menu floats directly over Composer shelves & dense transcript prose:
                // use an opaque-frosted macOS elevated popover surface instead of clear refractive
                // `.glassEffect` (Apple HIG forbids glass-on-glass stacking, which bleeds underlying text through).
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .background {
                    let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                    ZStack {
                        shape.fill(.regularMaterial)
                        shape.fill(
                            palette.isDark
                                ? Color(nsColor: .windowBackgroundColor).opacity(0.92)
                                : Color.white.opacity(0.94)
                        )
                    }
                    .shadow(
                        color: Color.black.opacity(palette.isDark ? 0.42 : 0.14),
                        radius: 18,
                        x: 0,
                        y: 6
                    )
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            palette.isDark
                                ? Color.white.opacity(0.14)
                                : Color.black.opacity(0.10),
                            lineWidth: 0.5
                        )
                )
                .environment(\.orbitPalette, palette)
            }
        }
        // Async source observers ONLY! Synchronous token changes (`onActiveTokenChanged`) already
        // run `ensureManagedSkillsLoaded`, `recomputeItems`, and `scheduleAsyncAtEnrichment` once
        // per keystroke without re-running on `.onAppear` / `.onChange(of: token)`.
        .onChange(of: store.workspaceFilesVersion) { _, _ in
            if token.trigger == .at {
                refreshRankedItems()
                state.scheduleAsyncAtEnrichment(for: token, store: store)
            }
        }
        .onChange(of: store.slashCommandsVersion) { _, _ in
            if token.trigger == .slash {
                refreshRankedItems()
            }
        }
        .onChange(of: store.fleet.sidebarSnapshotVersion) { _, _ in
            if token.trigger == .at {
                refreshRankedItems()
            }
        }
    }

    @ViewBuilder
    private func autocompleteRowsStack(
        items: [OrbitComposerCompletionItem],
        selectedId: String?,
        isUnfilteredSlash: Bool,
        firstSymbolIndex: Int?,
        activeMode: FfiSessionMode,
        isFastActive: Bool,
        palette: OrbitPalette
    ) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                let showSlashGroupHeader: OrbitSlashCommandGroupId? = {
                    guard isUnfilteredSlash, let group = item.slashGroup else { return nil }
                    if idx == 0 { return group }
                    let prevGroup = items[idx - 1].slashGroup
                    return prevGroup == group ? nil : group
                }()
                let showSymbolsHeader = (firstSymbolIndex == idx)

                if let group = showSlashGroupHeader {
                    OrbitAutocompleteSectionHeader(
                        title: OrbitComposerCompletionRanker.slashGroupTitle(for: group),
                        showTopDivider: idx > 0
                    )
                }

                if showSymbolsHeader {
                    OrbitAutocompleteSectionHeader(
                        title: OrbitL10n.tr("composer.mentionSectionSymbols", defaultValue: "Symbols"),
                        showTopDivider: idx > 0
                    )
                }

                let isSelected = item.id == selectedId
                let isModeActive = item.trigger == .slash
                    && OrbitComposerCompletionRanker.isSlashModeActive(
                        commandId: item.slashCommandId,
                        activeMode: activeMode
                    )
                let isFastOnRow = item.trigger == .slash
                    && item.slashCommandId == "fast"
                    && isFastActive

                OrbitAutocompleteRowView(
                    item: item,
                    isSelected: isSelected,
                    isModeActive: isModeActive,
                    isFastOnRow: isFastOnRow,
                    onSelect: { onSelect(item, token) }
                )
                .equatable()
                .id(item.id)
            }

            if state.isSearchingSymbols {
                HStack(spacing: 6) {
                    OrbitMacActivitySpinner(.compact)
                    Text(OrbitL10n.tr("composer.searchingSymbols", defaultValue: "Searching symbols…"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
            }
        }
        .padding(6)
    }

    private func refreshRankedItems() {
        state.recomputeItems(
            for: token,
            slashCommands: store.slashCommands,
            slashCommandsVersion: store.slashCommandsVersion,
            workspaceFiles: store.activeWorkspaceFiles,
            workspaceFilesVersion: store.workspaceFilesVersion,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            agentHandlesProvider: { store.autocompleteAgentHandles },
            isDraftSession: store.isDraftNewSession,
            richContext: OrbitMacComposerAutocompleteState.buildStoreRichContext(
                store: store,
                managedSkills: state.managedSkills
            )
        )
    }
}

private struct OrbitAutocompleteSectionHeader: View, Equatable {
    let title: String
    let showTopDivider: Bool

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: OrbitAutocompleteSectionHeader, rhs: OrbitAutocompleteSectionHeader) -> Bool {
        lhs.title == rhs.title && lhs.showTopDivider == rhs.showTopDivider
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showTopDivider {
                OrbitMacHairline()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
            }
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(palette.fgFaint)
                .padding(.horizontal, 10)
                .padding(.top, showTopDivider ? 3 : 4)
                .padding(.bottom, 2)
        }
    }
}

private struct OrbitAutocompleteRowView: View, Equatable {
    let item: OrbitComposerCompletionItem
    let isSelected: Bool
    let isModeActive: Bool
    let isFastOnRow: Bool
    let onSelect: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    static func == (lhs: OrbitAutocompleteRowView, rhs: OrbitAutocompleteRowView) -> Bool {
        lhs.item == rhs.item
            && lhs.isSelected == rhs.isSelected
            && lhs.isModeActive == rhs.isModeActive
            && lhs.isFastOnRow == rhs.isFastOnRow
    }

    var body: some View {
        Button(action: onSelect) {
            // Codex-style compact single-line completion row: title + quiet inline hint/subtitle.
            HStack(spacing: 8) {
                leadingIcon

                Text(item.title)
                    .font(
                        .system(
                            size: 12.5,
                            weight: .medium,
                            design: (item.trigger == .slash || item.kind == .codeSymbol) ? .monospaced : .default
                        )
                    )
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .layoutPriority(1)

                if let argHint = item.argumentHint, !argHint.isEmpty {
                    Text(argHint)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                }

                if item.kind == .codeSymbol, let container = item.symbolContainer, !container.isEmpty {
                    Text(container)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .layoutPriority(-0.5)
                } else if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(
                            .system(
                                size: 11.5,
                                design: (item.kind == .file || item.kind == .codeSymbol) ? .monospaced : .default
                            )
                        )
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(item.kind == .file ? .head : .tail)
                        .layoutPriority(-1)
                }

                Spacer(minLength: 6)

                HStack(spacing: 5) {
                    if isModeActive {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }

                    if isFastOnRow {
                        Text(OrbitL10n.tr("composer.slashStateOn", defaultValue: "On"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(palette.borderDefault, lineWidth: 0.5)
                            )
                    }

                    if let badge = item.badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(badgeForegroundColor(badge))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isSelected
                            ? palette.activeRowFill
                            : (isHovered ? palette.subtleFill : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(item.symbolSignature ?? (item.subtitle.isEmpty ? item.title : "\(item.title) — \(item.subtitle)"))
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if item.kind == .codeSymbol {
            let meta = OrbitSymbolMentionsLogic.symbolKindGlyph(item.symbolKind ?? "symbol")
            Text(meta.glyph)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                .frame(width: 18, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? palette.activeRowFill : palette.subtleFill)
                )
        } else {
            Image(systemName: item.iconName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(iconTintColor)
                .frame(width: 18, height: 18)
        }
    }

    private var iconTintColor: Color {
        if isSelected || isModeActive || isFastOnRow {
            return palette.fgPrimary
        }
        if item.trigger == .slash, let group = item.slashGroup {
            switch group {
            case .session, .workflows, .orchestration:
                return palette.fgSecondary
            case .tools, .skills, .commands:
                return palette.fgMuted
            }
        }
        return isHovered ? palette.fgPrimary : palette.fgSecondary
    }

    private func badgeForegroundColor(_ badge: String) -> Color {
        if item.kind == .file, let git = item.gitStatus, !git.isEmpty {
            switch git.uppercased() {
            case "M": return palette.warning
            case "A", "?": return palette.added
            case "D": return palette.removed
            default: break
            }
        }
        return palette.fgMuted
    }
}
