import AppKit
import Foundation
import Observation
import OrbitAppleCore
import OrbitAppleDesign
import OrbitAppleLogic

// MARK: - Pure-AppKit CoreText + Fenwick Stage Host Surface (RFC §4.1)

/// Pure AppKit `NSScrollView` + Fenwick `OrbitStageDocumentView` Stage conversation host
/// providing zero-SwiftUI CoreText document rendering, `O(log N)` streaming tail updates,
/// `0.00pt` upward history pagination, `.link` routing, and native `NSTextFinder` integration.
@MainActor
final class OrbitStageNativeDocumentHostView: NSView {
    let scrollView = NSScrollView()
    let documentView = OrbitStageDocumentView(frame: NSRect(x: 0, y: 0, width: 760, height: 680))

    private unowned let store: OrbitMacAppStore
    private unowned let preferences: OrbitMacWindowPreferences
    private unowned let controller: OrbitMacStageConversationController

    private var isObserving = false
    private var observationGen: UInt64 = 0
    private var boundsObserver: NSObjectProtocol?

    private var lastScopeKey: String = ""
    private var lastTurnsOrderVersion: UInt64 = .max
    private var lastStageRevision: UInt64 = .max
    private var lastTailSlotRevision: UInt64 = .max
    private var lastTailEntryCount: Int = 0
    private var lastPrependVersion: UInt64 = 0
    private var lastScrollToTurnNonce: Int = -1
    private var lastScrollToBottomNonce: Int = -1
    private var lastFindStepNonce: Int = -1
    private var wasPinnedToBottom: Bool = true

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        controller: OrbitMacStageConversationController
    ) {
        self.store = store
        self.preferences = preferences
        self.controller = controller
        super.init(frame: NSRect(x: 0, y: 0, width: 760, height: 680))
        wantsLayer = true
        configureScrollAndDocumentViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
    }

    private func configureScrollAndDocumentViews() {
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.contentView.postsBoundsChangedNotifications = true
        documentView.textFinder.findBarContainer = scrollView
        scrollView.isFindBarVisible = false

        documentView.onCopyCodeSnippet = { code in
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(code, forType: .string)
        }
        documentView.onOpenLink = { [weak self] target in
            guard let self else { return }
            self.store.openStageLink(target, in: self.store.activeScope, cwd: self.store.activeCwd)
        }
        documentView.onOpenDiffInspector = { [weak self] path in
            guard let self else { return }
            self.store.openInspectorTab(
                .review,
                targetId: (path?.isEmpty == false) ? path : nil,
                explicitHostId: self.store.activeScope?.hostId,
                in: self.store.activeInspectorScope ?? self.store.activeScope
            )
        }
        documentView.onOpenMediaPreview = { [weak self] pathOrUrl, alt, mediaKind in
            guard let self else { return }
            self.store.openMediaPreview(
                pathOrUrl: pathOrUrl,
                alt: alt,
                mediaKind: mediaKind,
                hostId: self.store.activeScope?.hostId,
                cwd: self.store.activeCwd
            )
        }

        scrollView.documentView = documentView
        addSubview(scrollView)

        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleClipViewBoundsChanged()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startObservingIfNeeded()
            syncAllFromStore()
        } else {
            stopObserving()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncAppearanceAndMetrics()
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        syncLaneGeometryAndInsets()
    }

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGen &+= 1
        observeStoreAndController(generation: observationGen)
    }

    private func stopObserving() {
        isObserving = false
        observationGen &+= 1
    }

    private func observeStoreAndController(generation: UInt64) {
        guard isObserving, observationGen == generation else { return }
        withObservationTracking {
            _ = store.activeScope
            _ = store.activeStageStore
            _ = store.activeStageStore?.revision
            _ = store.activeStageStore?.turnsOrderVersion
            _ = store.activeStageStore?.prependCommitVersion
            _ = store.activeStageStore?.turnSlots.last?.slotRevision
            _ = preferences.appearanceMode
            _ = preferences.uiScale
            _ = preferences.readingFontSize
            _ = preferences.codeFontSize
            _ = controller.overviewReserveWidth
            _ = controller.bottomDockInset
            _ = controller.topSafeAreaInset
            _ = controller.laneLayoutRevision
            _ = controller.scrollToTurnKey
            _ = controller.scrollToTurnNonce
            _ = controller.scrollToBottomNonce
            _ = controller.findStepNonce
            _ = controller.isFindOpen
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isObserving, self.observationGen == generation else { return }
                    self.syncAllFromStore()
                    self.observeStoreAndController(generation: generation)
                }
            }
        }
    }

    func syncAllFromStore() {
        syncAppearanceAndMetrics()
        syncLaneGeometryAndInsets()
        syncEntriesFromActiveStageStore()
        syncProgrammaticScrollAndFind()
    }

    private func syncAppearanceAndMetrics() {
        let isDarkAppearance = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let palette = preferences.resolvedPalette(for: isDarkAppearance ? .dark : .light)
        let density = preferences.density
        let sig = "\(Int(density.readingFontSize * 10))|\(Int(density.codeFontSize * 10))|\(Int(density.uiScale * 100))|\(palette.isDark ? 1 : 0)"
        if documentView.isDark != palette.isDark {
            documentView.isDark = palette.isDark
        }
        if documentView.maxReadingWidth != density.stageMaxReadingWidth {
            documentView.maxReadingWidth = density.stageMaxReadingWidth
        }
        if documentView.styleSignature != sig {
            documentView.styleSignature = sig
        }
    }

    private func syncLaneGeometryAndInsets() {
        let liveGeo = controller.syncReserveBox.geometry
        let nextLocked: (minX: CGFloat, width: CGFloat)? = liveGeo.lockedLaneWidth.map {
            (minX: liveGeo.lockedMinX, width: $0)
        }
        let nextReserve = max(0, liveGeo.trailingReserve > 0 ? liveGeo.trailingReserve : controller.overviewReserveWidth)
        let nextTop = max(24, controller.topSafeAreaInset + 18)
        let nextBottom = max(140, controller.bottomDockInset + 32)

        var needsRelayout = false
        if (documentView.lockedReadingLane?.width != nextLocked?.width)
            || (documentView.lockedReadingLane?.minX != nextLocked?.minX) {
            documentView.lockedReadingLane = nextLocked
            needsRelayout = true
        }
        if abs(documentView.trailingReservedWidth - nextReserve) > 0.5 {
            documentView.trailingReservedWidth = nextReserve
            needsRelayout = true
        }
        if abs(documentView.topContentInset - nextTop) > 0.5 {
            documentView.topContentInset = nextTop
            needsRelayout = true
        }
        if abs(documentView.bottomContentInset - nextBottom) > 0.5 {
            documentView.bottomContentInset = nextBottom
            needsRelayout = true
        }
        let targetWidth = max(320, scrollView.contentView.bounds.width > 0 ? scrollView.contentView.bounds.width : bounds.width)
        if needsRelayout && !documentView.entries.isEmpty {
            let savedTopAnchor = wasPinnedToBottom
                ? nil
                : documentView.captureTopVisibleAnchor(at: scrollView.contentView.bounds.origin.y)
            documentView.rebuildLayout(forWidth: targetWidth, forceSynchronousFullPass: false)
            if wasPinnedToBottom {
                scrollToBottom(animated: false)
            } else if let savedTopAnchor {
                documentView.restoreTopVisibleAnchor(savedTopAnchor)
            }
        }
    }

    private func syncEntriesFromActiveStageStore() {
        let scopeKey = store.activeScope?.storageKey ?? "__none__"
        guard let stageStore = store.activeStageStore else {
            if !documentView.entries.isEmpty {
                documentView.applyEntries([], preserveTopAnchor: false)
            }
            lastScopeKey = scopeKey
            lastTurnsOrderVersion = .max
            lastStageRevision = .max
            lastTailSlotRevision = .max
            lastTailEntryCount = 0
            return
        }

        let turns = stageStore.turns
        let stageRev = stageStore.revision
        let orderVer = stageStore.turnsOrderVersion
        let tailRev = stageStore.turnSlots.last?.slotRevision ?? 0
        let prependVer = stageStore.prependCommitVersion

        let scopeChanged = (scopeKey != lastScopeKey)
        let didPrepend = !scopeChanged && (prependVer != lastPrependVersion) && prependVer > 0
        let orderChanged = (orderVer != lastTurnsOrderVersion)
        let tailChanged = (tailRev != lastTailSlotRevision)
        let nonTailMutated = (stageRev != lastStageRevision) && !tailChanged

        guard scopeChanged || didPrepend || orderChanged || tailChanged || nonTailMutated else {
            return
        }

        let density = preferences.density
        let isDark = documentView.isDark

        // Fast O(log N) streaming tail path: same scope, same turn order, only the final turn mutated!
        if !scopeChanged, !didPrepend, !orderChanged, !nonTailMutated, tailChanged,
           let lastTurn = turns.last, !documentView.entries.isEmpty {
            let newTailEntries = OrbitStageRichTextBuilder.buildEntries(
                turns: [lastTurn],
                isDark: isDark,
                density: density
            )
            if newTailEntries.count == lastTailEntryCount,
               let updatedFinal = newTailEntries.last,
               documentView.entries.last?.blockKey == updatedFinal.blockKey {
                var onlyFinalChanged = true
                if newTailEntries.count > 1 {
                    let baseIdx = documentView.entries.count - newTailEntries.count
                    for offset in 0..<(newTailEntries.count - 1) {
                        if baseIdx + offset < 0 || documentView.entries[baseIdx + offset] != newTailEntries[offset] {
                            onlyFinalChanged = false
                            break
                        }
                    }
                }
                if onlyFinalChanged {
                    documentView.updateTailEntry(updatedFinal)
                    lastTailSlotRevision = tailRev
                    lastStageRevision = stageRev
                    if wasPinnedToBottom {
                        scrollToBottom(animated: false)
                    }
                    return
                }
            }
        }

        let allEntries = OrbitStageRichTextBuilder.buildEntries(
            turns: turns,
            isDark: isDark,
            density: density
        )
        let tailTurnCount = turns.last.map {
            OrbitStageRichTextBuilder.buildEntries(turns: [$0], isDark: isDark, density: density).count
        } ?? 0

        documentView.applyEntries(allEntries, preserveTopAnchor: didPrepend)

        lastScopeKey = scopeKey
        lastStageRevision = stageRev
        lastTurnsOrderVersion = orderVer
        lastTailSlotRevision = tailRev
        lastTailEntryCount = tailTurnCount
        lastPrependVersion = prependVer

        if scopeChanged {
            wasPinnedToBottom = true
            controller.isNearBottom = true
            scrollToBottom(animated: false)
        } else if !didPrepend && wasPinnedToBottom {
            scrollToBottom(animated: false)
        }
        updateActiveVisibleTurnInController()
    }

    private func syncProgrammaticScrollAndFind() {
        if controller.scrollToBottomNonce != lastScrollToBottomNonce {
            lastScrollToBottomNonce = controller.scrollToBottomNonce
            wasPinnedToBottom = true
            controller.isNearBottom = true
            scrollToBottom(animated: true)
        }
        if controller.scrollToTurnNonce != lastScrollToTurnNonce {
            lastScrollToTurnNonce = controller.scrollToTurnNonce
            if let targetTurn = controller.scrollToTurnKey, !targetTurn.isEmpty,
               let match = documentView.entries.first(where: { $0.turnKey == targetTurn }) {
                wasPinnedToBottom = false
                controller.isNearBottom = false
                documentView.scrollToBlockKey(match.blockKey)
            }
        }
        if controller.isFindOpen && !scrollView.isFindBarVisible {
            documentView.textFinder.performAction(.showFindInterface)
        } else if !controller.isFindOpen && scrollView.isFindBarVisible {
            documentView.textFinder.performAction(.hideFindInterface)
        }
        if controller.findStepNonce != lastFindStepNonce {
            lastFindStepNonce = controller.findStepNonce
            if scrollView.isFindBarVisible {
                documentView.textFinder.performAction(
                    controller.findStepDelta >= 0 ? .nextMatch : .previousMatch
                )
            }
        }
    }

    private func handleClipViewBoundsChanged() {
        let clipBounds = scrollView.contentView.bounds
        let maxY = max(0, documentView.frame.height - clipBounds.height)
        let nearBottom = (maxY - clipBounds.origin.y) <= 48.0
        wasPinnedToBottom = nearBottom
        if controller.isNearBottom != nearBottom {
            controller.isNearBottom = nearBottom
        }
        if controller.isFindOpen && !scrollView.isFindBarVisible {
            controller.closeFindBar()
        }
        updateActiveVisibleTurnInController()

        // 1-screen upward older-history auto-prefetch
        if clipBounds.origin.y < max(240, clipBounds.height * 0.75),
           let stageStore = store.activeStageStore,
           stageStore.effectiveHasOlderHistory,
           !stageStore.isLoadingOlderTurns {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await stageStore.loadOlderTurns(core: self.store.session?.core)
            }
        }
    }

    private func updateActiveVisibleTurnInController() {
        let clipOriginY = scrollView.contentView.bounds.origin.y
        if let topTurn = documentView.topVisibleTurnKey(at: clipOriginY + documentView.topContentInset) {
            if controller.activeVisibleTurnKey != topTurn {
                controller.activeVisibleTurnKey = topTurn
            }
        }
    }

    func scrollToBottom(animated: Bool) {
        let clipHeight = scrollView.contentView.bounds.height
        let targetY = max(0, documentView.frame.height - clipHeight)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
            }
        } else {
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
        }
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}
