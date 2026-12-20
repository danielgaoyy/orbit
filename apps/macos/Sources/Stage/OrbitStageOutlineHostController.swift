import AppKit
import Foundation
import Observation
import os
import SwiftUI

// MARK: - Persistent `@Observable` Rail State Box

/// Persistent `@Observable` state box for `OrbitStageOutlineRailView` so AppKit containers update
/// `entries` / `activeTurnKey` in place without ever overwriting `NSHostingView.rootView`, and
/// precompute the 17-tick partition + O(1) lookup set outside SwiftUI `body`.
@MainActor
@Observable
final class OrbitStageOutlineRailModel {
    var entries: [OrbitStageOutlineEntry] {
        didSet {
            if entries != oldValue {
                partition = OrbitStageOutlinePartition.partition(entries)
                if !partition.hasEarlier && isEarlierPopoverOpen {
                    isEarlierPopoverOpen = false
                }
            }
        }
    }

    private(set) var partition: OrbitStageOutlinePartition
    var activeTurnKey: String? = nil
    var jumpingTurnKey: String? = nil
    var isVisible: Bool = false {
        didSet {
            if !isVisible && oldValue {
                resetTransientState()
            }
        }
    }

    var isEarlierPopoverOpen: Bool = false {
        didSet {
            if isEarlierPopoverOpen != oldValue {
                syncTransientMonitorState()
            }
        }
    }

    @ObservationIgnored var isPreviewActive: Bool = false {
        didSet {
            if isPreviewActive != oldValue {
                syncTransientMonitorState()
            }
        }
    }

    private(set) var dismissTransientNonce: UInt64 = 0
    @ObservationIgnored var onTransientMonitorNeededChanged: ((Bool) -> Void)?
    @ObservationIgnored var onDismissTransientUI: (() -> Void)?
    @ObservationIgnored var onJumpToUnloadedSeq: ((UInt64) -> Void)?
    @ObservationIgnored private var clearJumpTask: Task<Void, Never>?

    init(
        entries: [OrbitStageOutlineEntry] = [],
        activeTurnKey: String? = nil,
        isVisible: Bool = false
    ) {
        self.entries = entries
        self.partition = OrbitStageOutlinePartition.partition(entries)
        self.activeTurnKey = activeTurnKey
        self.isVisible = isVisible
    }

    /// Binds unloaded full-history outline jumps directly to `store.ui.requestJump(hostId:agentId:seq:highlight:)`.
    func bindFullHistoryJump(store: OrbitMacAppStore, hostId: String, agentId: String) {
        onJumpToUnloadedSeq = { [weak store] seq in
            store?.ui.requestJump(hostId: hostId, agentId: agentId, seq: seq, highlight: false)
        }
    }

    /// Updates entries from both loaded `turns` and full-history `stageStore.insights?.outlinePrompts`.
    func syncEntries(from stageStore: OrbitStageStore?, store: OrbitMacAppStore? = nil) {
        guard let stageStore else {
            if !entries.isEmpty { entries = [] }
            onJumpToUnloadedSeq = nil
            return
        }
        let next = OrbitStageOutlineBuilder.build(stageStore: stageStore)
        if entries != next {
            entries = next
        }
        if let store {
            bindFullHistoryJump(
                store: store,
                hostId: stageStore.scope.hostId,
                agentId: stageStore.scope.agentId
            )
        }
    }

    func markJumping(to turnKey: String) {
        clearJumpTask?.cancel()
        jumpingTurnKey = turnKey
        clearJumpTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 320_000_000)
            } catch {
                return
            }
            guard let self, self.jumpingTurnKey == turnKey else { return }
            self.jumpingTurnKey = nil
        }
    }

    func dismissTransientUI() {
        if isEarlierPopoverOpen {
            isEarlierPopoverOpen = false
        }
        if isPreviewActive {
            isPreviewActive = false
        }
        dismissTransientNonce &+= 1
        onDismissTransientUI?()
    }

    func resetTransientState() {
        clearJumpTask?.cancel()
        clearJumpTask = nil
        if jumpingTurnKey != nil {
            jumpingTurnKey = nil
        }
        dismissTransientUI()
        onTransientMonitorNeededChanged?(false)
    }

    private func syncTransientMonitorState() {
        onTransientMonitorNeededChanged?(isVisible && (isEarlierPopoverOpen || isPreviewActive))
    }
}

// MARK: - Pass-Through AppKit Hosting View (Zero Click/Scroll Interference + Zero Idle Monitors)

/// Custom `NSHostingView` that:
/// 1. Passes clicks, text selection, and drags straight through transparent regions & the floating
///    gliding preview card to the Conversation Stage underneath.
/// 2. Forwards trackpad/mouse `scrollWheel(with:)` events to the Conversation `NSScrollView`
///    whenever the pointer is not inside an open `Earlier` popover (zero left-edge scroll dead-zone).
/// 3. Installs a lightweight local `NSEvent` monitor ONLY while a preview or `Earlier` popover is
///    active so Escape and outside clicks dismiss cleanly without ever stealing Composer focus.
private final class OrbitOutlineEventMonitorBox: Sendable {
    private struct TokenBox: @unchecked Sendable {
        let token: Any
    }

    private let lock = OSAllocatedUnfairLock<TokenBox?>(initialState: nil)

    var hasMonitor: Bool {
        lock.withLock { $0 != nil }
    }

    func store(_ monitor: Any?) {
        let nextBox = monitor.map(TokenBox.init)
        let previous = lock.withLock { state -> TokenBox? in
            let old = state
            state = nextBox
            return old
        }
        Self.removeIfNeeded(previous)
    }

    func invalidate() {
        let previous = lock.withLock { state -> TokenBox? in
            let old = state
            state = nil
            return old
        }
        Self.removeIfNeeded(previous)
    }

    deinit {
        invalidate()
    }

    private static func removeIfNeeded(_ box: TokenBox?) {
        guard let box else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(box.token)
        } else {
            DispatchQueue.main.async {
                NSEvent.removeMonitor(box.token)
            }
        }
    }
}

@MainActor
final class OrbitOutlineRailHostingView: NSHostingView<OrbitStageOutlineRailView> {
    weak var railModel: OrbitStageOutlineRailModel? {
        didSet {
            oldValue?.onTransientMonitorNeededChanged = nil
            railModel?.onTransientMonitorNeededChanged = { [weak self] needed in
                self?.setTransientEventMonitorActive(needed)
            }
            let needed = railModel.map { $0.isVisible && ($0.isEarlierPopoverOpen || $0.isPreviewActive) } ?? false
            setTransientEventMonitorActive(needed)
        }
    }

    var onUnhandledScrollWheel: ((NSEvent) -> Void)?
    private let eventMonitorBox = OrbitOutlineEventMonitorBox()

    deinit {
        eventMonitorBox.invalidate()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden,
              alphaValue > 0.01,
              let model = railModel,
              model.isVisible else {
            return nil
        }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        let topDown = topDownPoint(fromLocal: local)
        guard OrbitStageOutlineLayout.shouldInterceptHit(
            at: topDown,
            hostSize: bounds.size,
            partition: model.partition,
            isEarlierPopoverOpen: model.isEarlierPopoverOpen
        ) else {
            return nil
        }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        if let model = railModel,
           model.isEarlierPopoverOpen,
           model.partition.hasEarlier {
            let local = convert(event.locationInWindow, from: nil)
            let topDown = topDownPoint(fromLocal: local)
            let popRect = OrbitStageOutlineLayout.popoverVisualRect(
                inHostSize: bounds.size,
                earlierCount: model.partition.earlier.count,
                recentCount: model.partition.recent.count
            )
            if popRect.contains(topDown) {
                super.scrollWheel(with: event)
                return
            }
        }
        if let onUnhandledScrollWheel {
            onUnhandledScrollWheel(event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            teardownEventMonitor()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            teardownEventMonitor()
        } else if let model = railModel,
                  model.isVisible && (model.isEarlierPopoverOpen || model.isPreviewActive) {
            setTransientEventMonitorActive(true)
        }
    }

    func setTransientEventMonitorActive(_ active: Bool) {
        if !active {
            teardownEventMonitor()
            return
        }
        guard !eventMonitorBox.hasMonitor, window != nil else { return }
        let monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            guard let model = self.railModel else {
                self.teardownEventMonitor()
                return event
            }
            guard let window = self.window, event.window === window else {
                return event
            }
            if event.type == .keyDown {
                let hasModifiers = !event.modifierFlags
                    .intersection([.command, .option, .control, .shift])
                    .isEmpty
                if event.keyCode == 53 && !hasModifiers {
                    // Never hijack Escape while an IME has active marked composition text.
                    if let textInput = window.firstResponder as? NSTextInputClient,
                       textInput.hasMarkedText() {
                        return event
                    }
                    let wasPopoverOpen = model.isEarlierPopoverOpen
                    if wasPopoverOpen || model.isPreviewActive {
                        model.dismissTransientUI()
                        return wasPopoverOpen ? nil : event
                    }
                }
                return event
            }

            // Outside click closes an open `Earlier` popover without consuming the click.
            if model.isEarlierPopoverOpen {
                let local = self.convert(event.locationInWindow, from: nil)
                let topDown = self.topDownPoint(fromLocal: local)
                let insideInteractive = self.bounds.contains(local)
                    && OrbitStageOutlineLayout.shouldInterceptHit(
                        at: topDown,
                        hostSize: self.bounds.size,
                        partition: model.partition,
                        isEarlierPopoverOpen: true
                    )
                if !insideInteractive {
                    model.dismissTransientUI()
                }
            }
            return event
        }
        eventMonitorBox.store(monitor)
    }

    func teardownEventMonitor() {
        eventMonitorBox.invalidate()
    }

    private func topDownPoint(fromLocal local: NSPoint) -> CGPoint {
        CGPoint(
            x: local.x,
            y: isFlipped ? local.y : (bounds.height - local.y)
        )
    }
}
