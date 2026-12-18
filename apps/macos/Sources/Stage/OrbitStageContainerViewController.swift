import AppKit
import Observation
import SwiftUI

// MARK: - Non-Intercepting Hosting View for Passive Toasts

private final class OrbitPassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

// MARK: - AppKit Stage Container (120Hz OrbitStageDocumentView + Floating Composer + Pending Decisions)

@MainActor
final class OrbitStageContainerViewController: NSViewController {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let paneDockMetrics = OrbitStageDockMetrics()

    private let scrollView = NSScrollView()
    private let documentView = OrbitStageDocumentView()
    private var emptyStateHostingView: NSHostingView<OrbitStageEmptyStateView>?
    private var outlineRailHostingView: NSHostingView<OrbitStageOutlineRailView>?
    private var bottomDockHostingView: NSHostingView<OrbitStageBottomDockView>?
    private var toastHostingView: OrbitPassThroughHostingView<OrbitStageToastView>?
    private var outlineEntries: [OrbitStageOutlineEntry] = []
    private var activeOutlineTurnKey: String?
    private var focusComposerNonce: Int = 0
    private var lastRenderedKey: String = ""
    private var lastRenderedRevision: UInt64 = 0
    private var lastRenderedPrependVersion: UInt64 = 0
    private var lastRenderedDark: Bool = true
    private var lastRenderedDensity: OrbitPlatformDensity = .macOSPointerDefault
    private var lastViewportWidth: CGFloat = 0
    private var isUserPinnedToBottom: Bool = true
    private var isAdjustingLayout: Bool = false
    private var boundsObserver: NSObjectProtocol?
    private var isObserving = false

    init(store: OrbitMacAppStore, preferences: OrbitMacWindowPreferences) {
        self.store = store
        self.preferences = preferences
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 680))
        root.wantsLayer = true
        self.view = root

        // 1. 120Hz Virtualized AppKit ScrollView + DocumentView + Native `⌘F` Find Bar
        // Receives 100% of reading-area mouse/scroll/selection events directly (zero full-screen SwiftUI overlay!).
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = true
        scrollView.documentView = documentView
        scrollView.contentView.postsBoundsChangedNotifications = true

        documentView.textFinder.findBarContainer = scrollView
        documentView.onOpenDiffInspector = { [weak self] path in
            self?.store.openInspectorTab(.review, targetId: path)
        }
        documentView.onCopyCodeSnippet = { [weak self] code in
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(code, forType: .string)
            self?.store.showToast(OrbitL10n.tr("Copied code"))
        }
        documentView.onOpenMediaPreview = { [weak self] pathOrUrl, alt, mediaKind in
            self?.store.openMediaPreview(pathOrUrl: pathOrUrl, alt: alt, mediaKind: mediaKind)
        }

        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        // 2. Empty / Boot State Overlay (hidden whenever turns are present so scrollView owns all clicks)
        let emptyHost = NSHostingView(rootView: OrbitStageEmptyStateView(store: store, preferences: preferences))
        emptyHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(emptyHost)
        NSLayoutConstraint.activate([
            emptyHost.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyHost.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -48),
            emptyHost.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -48),
        ])
        emptyStateHostingView = emptyHost

        // 2b. Serene Trailing-Edge Inline Outline Jump Rail (only visible when >= 2 turns)
        let outlineHost = NSHostingView(rootView: makeOutlineRailView())
        outlineHost.translatesAutoresizingMaskIntoConstraints = false
        outlineHost.isHidden = true
        root.addSubview(outlineHost)
        NSLayoutConstraint.activate([
            outlineHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            outlineHost.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -36),
        ])
        outlineRailHostingView = outlineHost

        // 3. Bottom-Pinned Floating Composer + Sticky Approval Deck (only claims its intrinsic bottom frame!)
        let bottomHost = NSHostingView(rootView: makeBottomDockView())
        bottomHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bottomHost)
        NSLayoutConstraint.activate([
            bottomHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        bottomDockHostingView = bottomHost

        // 4. Passive Top-Trailing Toast Pill (never intercepts clicks!)
        let toastHost = OrbitPassThroughHostingView(rootView: OrbitStageToastView(store: store, preferences: preferences))
        toastHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(toastHost)
        NSLayoutConstraint.activate([
            toastHost.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            toastHost.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
        ])
        toastHostingView = toastHost
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if boundsObserver == nil {
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isAdjustingLayout else { return }
                    self.isUserPinnedToBottom = self.isScrollNearBottom()
                    self.handleScrollPositionChanged()
                }
            }
        }
        if !isObserving {
            isObserving = true
            observeStateChanges()
        }
        syncDocumentView(force: true)
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        isObserving = false
        if let observer = boundsObserver {
            NotificationCenter.default.removeObserver(observer)
            boundsObserver = nil
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let clipWidth = scrollView.contentView.bounds.width
        let widthChanged = clipWidth > 0 && abs(clipWidth - lastViewportWidth) > 1.0
        var insetChanged = false
        if let dockHeight = bottomDockHostingView?.fittingSize.height, dockHeight > 0 {
            let nextInset = max(140, dockHeight + 24)
            paneDockMetrics.updateBottomDockHeight(dockHeight)
            if abs(documentView.bottomContentInset - nextInset) > 1.0 {
                documentView.bottomContentInset = nextInset
                insetChanged = true
            }
        }
        if widthChanged || insetChanged {
            let preserveBottomPin = isUserPinnedToBottom
            isAdjustingLayout = true
            defer { isAdjustingLayout = false }
            if widthChanged {
                lastViewportWidth = clipWidth
            }
            let targetWidth = max(320, clipWidth)
            // Avoid double `rebuildLayout` when `autoresizingMask = [.width]` already reflowed in `setFrameSize`.
            if insetChanged || abs(documentView.frame.width - targetWidth) > 1.0 {
                documentView.rebuildLayout(forWidth: targetWidth)
            }
            documentView.needsDisplay = true
            if preserveBottomPin && !documentView.entries.isEmpty {
                scrollToBottom()
                isUserPinnedToBottom = true
            }
        }
    }

    func focusComposer() {
        focusComposerNonce &+= 1
        bottomDockHostingView?.rootView = makeBottomDockView()
    }

    func performFindBarAction() {
        view.window?.makeFirstResponder(documentView)
        documentView.textFinder.performAction(.showFindInterface)
    }

    private func makeBottomDockView() -> OrbitStageBottomDockView {
        OrbitStageBottomDockView(
            store: store,
            preferences: preferences,
            dockMetrics: paneDockMetrics,
            focusNonce: focusComposerNonce
        )
    }

    private func observeStateChanges() {
        guard isObserving else { return }
        withObservationTracking {
            _ = store.bootState
            _ = store.isDraftNewSession
            _ = store.fleet.selectedHostId
            _ = store.fleet.selectedAgentId
            _ = store.activeStageStore?.revision
            _ = store.activeStageStore?.prependCommitVersion
            _ = store.activeStageStore?.stage?.turns.count
            _ = preferences.appearanceMode
            _ = preferences.systemAppearanceEpoch
            _ = preferences.density
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.syncDocumentView(force: false)
                self.observeStateChanges()
            }
        }
    }

    private func syncDocumentView(force: Bool) {
        let isDark = preferences.effectiveIsDark
        let density = preferences.density
        let scopeKey = store.activeScope?.storageKey ?? "__draft__"
        let stageStore = store.activeStageStore
        let rev = stageStore?.revision ?? 0
        let prependVer = stageStore?.prependCommitVersion ?? 0
        let turns = stageStore?.turns ?? []

        emptyStateHostingView?.isHidden = !turns.isEmpty

        let canvasColor = isDark ? NSColor.orbitHex("#0E1015") : NSColor.orbitHex("#FCFCFE")
        scrollView.backgroundColor = canvasColor
        documentView.isDark = isDark
        documentView.styleSignature = "\(density.readingFontSize)|\(density.codeFontSize)|\(density.uiScale)|\(isDark ? 1 : 0)"
        documentView.maxReadingWidth = density.stageMaxReadingWidth

        let needsRender = force
            || scopeKey != lastRenderedKey
            || rev != lastRenderedRevision
            || prependVer != lastRenderedPrependVersion
            || isDark != lastRenderedDark
            || density != lastRenderedDensity

        guard needsRender else { return }

        let isPrepend = (scopeKey == lastRenderedKey) && (prependVer != lastRenderedPrependVersion)
        let wasNearBottom = isUserPinnedToBottom || isScrollNearBottom()

        lastRenderedKey = scopeKey
        lastRenderedRevision = rev
        lastRenderedPrependVersion = prependVer
        lastRenderedDark = isDark
        lastRenderedDensity = density

        let entries = OrbitStageRichTextBuilder.buildEntries(turns: turns, isDark: isDark, density: density)
        isAdjustingLayout = true
        defer { isAdjustingLayout = false }
        documentView.applyEntries(entries, preserveTopAnchor: isPrepend)
        let nextOutline = OrbitStageOutlineBuilder.build(turns: turns, entries: entries)
        let outlineChanged = nextOutline != outlineEntries
        outlineEntries = nextOutline

        if !isPrepend && (wasNearBottom || force) && !entries.isEmpty {
            scrollToBottom()
            isUserPinnedToBottom = true
        } else {
            isUserPinnedToBottom = isScrollNearBottom()
        }
        refreshOutlineRail(forceRebuild: outlineChanged)
    }

    private func makeOutlineRailView() -> OrbitStageOutlineRailView {
        OrbitStageOutlineRailView(
            entries: outlineEntries,
            activeTurnKey: activeOutlineTurnKey,
            preferences: preferences,
            onJumpToBlock: { [weak self] blockKey in
                self?.documentView.scrollToBlockKey(blockKey)
                self?.refreshOutlineRail(forceRebuild: false)
            }
        )
    }

    private func handleScrollPositionChanged() {
        let visibleMinY = scrollView.contentView.bounds.origin.y
        let canScrollVertically = documentView.frame.height > scrollView.contentView.bounds.height + 16
        if canScrollVertically,
           visibleMinY <= 96,
           let stageStore = store.activeStageStore,
           stageStore.effectiveHasOlderHistory,
           !stageStore.isLoadingOlderTurns {
            store.loadOlderTurnsForActiveStage()
        }
        refreshOutlineRail(forceRebuild: false)
    }

    private func refreshOutlineRail(forceRebuild: Bool) {
        let nextTurnKey = documentView.topVisibleTurnKey(at: scrollView.contentView.bounds.origin.y)
        let activeChanged = nextTurnKey != activeOutlineTurnKey
        if activeChanged {
            activeOutlineTurnKey = nextTurnKey
        }
        outlineRailHostingView?.isHidden = outlineEntries.count < 2
        if forceRebuild || activeChanged {
            outlineRailHostingView?.rootView = makeOutlineRailView()
        }
    }

    private func isScrollNearBottom() -> Bool {
        let visible = scrollView.contentView.bounds
        let maxScrollY = max(0, documentView.frame.height - visible.height)
        return (maxScrollY - visible.origin.y) <= 80
    }

    private func scrollToBottom() {
        let visible = scrollView.contentView.bounds
        let maxScrollY = max(0, documentView.frame.height - visible.height)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: maxScrollY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

// MARK: - Decoupled Stage Subviews (Empty State, Bottom Dock, Toast)

private struct OrbitStageEmptyStateView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        VStack(spacing: 12) {
            switch store.bootState {
            case .idle, .booting:
                ProgressView()
                    .controlSize(.small)
                Text(OrbitL10n.tr("Starting Orbit Core…"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            case let .failed(message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(palette.danger)
                Text(OrbitL10n.tr("Failed to open local Orbit store"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                OrbitMacPillButton(title: OrbitL10n.tr("Retry"), isProminent: true) {
                    Task { @MainActor in await store.bootstrap() }
                }
            case .ready:
                Image(systemName: "sparkles")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(palette.fgMuted)
                Text(
                    store.isDraftNewSession
                        ? OrbitL10n.tr("Start a new conversation")
                        : OrbitL10n.tr("Ready — send a message to continue")
                )
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                Text(OrbitPathLogic.shortPath(store.activeCwd))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .padding(24)
        .environment(\.orbitPalette, palette)
    }
}

private struct OrbitStageBottomDockView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let dockMetrics: OrbitStageDockMetrics
    let focusNonce: Int
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let pendingPermissions = store.activeStageStore?.stage?.pendingPermissions ?? []

        VStack(spacing: 10) {
            if !pendingPermissions.isEmpty {
                ForEach(Array(pendingPermissions.prefix(2).enumerated()), id: \.offset) { _, item in
                    if case let .permissionRequest(_, requestId, title, _, _, _, _, _, _, _, _) = item {
                        OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.overlay) {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(palette.warning)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(OrbitL10n.tr("Approval Required"))
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.warning)
                                    Text(title)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                OrbitMacPillButton(title: OrbitL10n.tr("Deny"), tint: palette.danger) {
                                    store.resolvePermission(requestId: requestId, decision: "decline")
                                }
                                OrbitMacPillButton(title: OrbitL10n.tr("Allow"), isProminent: true, tint: palette.direct) {
                                    store.resolvePermission(requestId: requestId, decision: "allow")
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                        }
                        .frame(maxWidth: preferences.density.stageMaxReadingWidth)
                    }
                }
            }

            if store.activeStageStore?.effectiveHasOlderHistory == true {
                OrbitMacPillButton(
                    title: OrbitL10n.tr("Load earlier turns"),
                    systemImage: "arrow.up.circle"
                ) {
                    store.loadOlderTurnsForActiveStage()
                }
            }

            OrbitMacComposerBarView(
                store: store,
                preferences: preferences,
                focusNonce: focusNonce
            )
            .frame(maxWidth: preferences.density.stageMaxReadingWidth)
        }
        .padding(.horizontal, 28)
        .padding(.top, 18)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(
                colors: [palette.canvas.opacity(0), palette.canvas.opacity(0.92), palette.canvas],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .environment(\.orbitStageDockMetrics, dockMetrics)
    }
}

private struct OrbitStageToastView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        if let toast = store.toastBanner {
            HStack(spacing: 6) {
                Circle()
                    .fill(palette.direct)
                    .frame(width: 6, height: 6)
                Text(toast)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(palette.overlay, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.borderDefault, lineWidth: 0.5))
            .shadow(color: Color.black.opacity(0.25), radius: 10, x: 0, y: 4)
            .environment(\.orbitPalette, palette)
        }
    }
}
