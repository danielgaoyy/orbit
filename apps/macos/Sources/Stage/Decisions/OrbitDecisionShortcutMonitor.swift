import AppKit
import OrbitAppleLogic
import os
import SwiftUI

// MARK: - RAII Responder-, Window-, and Multi-Pane-Scoped Decision Shortcut Monitor

/// Thread-safe RAII holder for a local `NSEvent` `.keyDown` monitor.
/// Guarantees deterministic removal in `stop()` and `deinit` without SwiftUI `.keyboardShortcut`
/// `performKeyEquivalent` hijacking `deleteToBeginningOfLine:` (`⌘⌫`) in text editors.
final class OrbitDecisionShortcutMonitorHolder: Sendable {
    private struct TokenBox: @unchecked Sendable {
        let token: Any
    }

    private let lock = OSAllocatedUnfairLock<TokenBox?>(initialState: nil)

    func start(handler: @escaping @MainActor (NSEvent) -> NSEvent?) {
        let shouldInstall = lock.withLock { $0 == nil }
        guard shouldInstall else { return }
        guard let installed = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown,
            handler: { event in
                MainActor.assumeIsolated {
                    handler(event)
                }
            }
        ) else {
            return
        }
        let duplicate: TokenBox? = lock.withLock { state in
            if state == nil {
                state = TokenBox(token: installed)
                return nil
            }
            return TokenBox(token: installed)
        }
        if let duplicate {
            NSEvent.removeMonitor(duplicate.token)
        }
    }

    func stop() {
        let prev = lock.withLock { state -> TokenBox? in
            defer { state = nil }
            return state
        }
        guard let prev else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(prev.token)
        } else {
            DispatchQueue.main.async {
                NSEvent.removeMonitor(prev.token)
            }
        }
    }

    deinit {
        stop()
    }
}

/// Mutable main-actor binding state read by the RAII `NSEvent` monitor for a single
/// `OrbitMacStagePendingDecisionsDeck` instance (Main Stage or Inspector Subagent/Peer slot).
@MainActor
final class OrbitDecisionShortcutState {
    weak var store: OrbitMacAppStore?
    weak var anchorView: NSView?
    var hostId: String = ""
    var agentId: String = ""
    var isInspectorSurface: Bool = false

    // Queue navigation (`⌘[` / `⌘]`)
    var queueTotal: Int = 0
    var onStepPrev: (() -> Void)?
    var onStepNext: (() -> Void)?

    // Plan Approval (`⌘↵` — always takes priority over QuestionCard `⌘↵` while mounted!)
    var hasPrimaryPlanApproval: Bool = false
    var onPlanApprove: (() -> Void)?

    // Permission Card (`⌘Y`, `⌘⇧Y`, `⌘⌫`)
    var onPermissionAllow: (() -> Void)?
    var onPermissionAlways: (() -> Void)?
    var onPermissionDeny: (() -> Void)?

    // Question Card (`1–9` single-question digit toggle, `⌘↵` submit when `hasPrimaryPlanApproval == false`)
    var singleQuestionOptions: [String] = []
    var singleQuestionIsMultiSelect: Bool = false
    var onQuestionToggleOption: ((String, Bool) -> Void)?
    var onQuestionSubmit: (() -> Void)?

    func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let anchor = anchorView,
              let hostWindow = anchor.window,
              event.window === hostWindow,
              hostWindow.isKeyWindow,
              hostWindow.attachedSheet == nil,
              let store,
              !store.ui.isWorkspaceDirectoryOpen,
              !store.ui.isOnboardingPresented,
              !store.ui.isArchivedSheetPresented else {
            return event
        }

        // 1. Strict surface scoping: Main Stage vs Focused Inspector Split Slot (0 / 1)
        guard isSurfaceFocused(store: store, anchor: anchor) else {
            return event
        }

        // 2. Classify first responder (Terminal, WebView, IME marked text, editable text controls)
        let responder = hostWindow.firstResponder
        let classification = Self.classifyResponder(responder, deckAnchor: anchor)
        if classification.isTerminalOrWebView || classification.hasMarkedIME {
            return event
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // 3. Unmodified 1–9 digit shortcuts for single-question card (yields whenever editing ANY text)
        if mods.isEmpty {
            guard !classification.isEditingText,
                  !singleQuestionOptions.isEmpty,
                  let onToggle = onQuestionToggleOption,
                  let chars = event.charactersIgnoringModifiers,
                  chars.count == 1,
                  let digit = Int(chars),
                  digit >= 1,
                  digit <= min(9, singleQuestionOptions.count) else {
                return event
            }
            onToggle(singleQuestionOptions[digit - 1], singleQuestionIsMultiSelect)
            return nil
        }

        // 4. `⌘⌫` (keyCode 51): NEVER steal `deleteToBeginningOfLine:` when an editable text view has text!
        if event.keyCode == 51 && mods == [.command] {
            if classification.isEditingText && classification.hasNonEmptyText {
                return event
            }
            if classification.isCodeEditor {
                return event
            }
            if let onDeny = onPermissionDeny {
                onDeny()
                return nil
            }
            return event
        }

        // 5. `⌘↵` (Return 36 / Numpad Enter 76):
        //    - Yields to external text editors (e.g., OmniComposer / Review comment) when they contain typed text.
        //    - Prevents dual `⌘↵` collision: QuestionCard yields `⌘↵` whenever `hasPrimaryPlanApproval == true`!
        if (event.keyCode == 36 || event.keyCode == 76) && mods == [.command] {
            if classification.isCodeEditor {
                return event
            }
            if classification.isEditingText && classification.hasNonEmptyText && !classification.isInsideDecisionDeck {
                return event
            }
            if hasPrimaryPlanApproval {
                if let onPlanApprove {
                    onPlanApprove()
                    return nil
                }
                return event
            }
            if let onQuestionSubmit {
                onQuestionSubmit()
                return nil
            }
            return event
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased(), chars.count == 1 else {
            return event
        }

        // 6. `⌘[` / `⌘]` queue stepping when multiple decisions are queued
        if mods == [.command], (chars == "[" || chars == "]") {
            guard queueTotal > 1 else { return event }
            if classification.isCodeEditor || (classification.isEditingText && classification.hasNonEmptyText) {
                return event
            }
            if chars == "[" {
                onStepPrev?()
                return nil
            } else {
                onStepNext?()
                return nil
            }
        }

        // 7. `⌘Y` (primary allow) & `⌘⇧Y` (primary always-allow)
        if chars == "y" {
            if classification.isCodeEditor {
                return event
            }
            if mods == [.command], let onAllow = onPermissionAllow {
                onAllow()
                return nil
            }
            if mods == [.command, .shift], let onAlways = onPermissionAlways {
                onAlways()
                return nil
            }
        }

        return event
    }

    // MARK: - Surface Focus & Split Slot Resolution

    private func isSurfaceFocused(store: OrbitMacAppStore, anchor: NSView) -> Bool {
        if !isInspectorSurface {
            return store.workspacePanel == .conversation && !store.workbench.isInspectorFocused
        }
        guard store.workbench.isInspectorFocused,
              store.sidePanel.isActiveScopeOpen else {
            return false
        }
        let primaryTab = store.sidePanel.activeTab
        let secondaryTab = store.sidePanel.splitSecondaryTab
        let isSplitActive = secondaryTab != nil && secondaryTab?.id != primaryTab?.id
        guard isSplitActive else {
            return true
        }
        let resolvedSlot = resolveInspectorSplitSlot(
            primaryTab: primaryTab,
            secondaryTab: secondaryTab,
            splitRatio: CGFloat(store.sidePanel.splitRatio),
            anchor: anchor
        )
        return resolvedSlot == store.workbench.focusedInspectorSlot
    }

    private func resolveInspectorSplitSlot(
        primaryTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?,
        splitRatio: CGFloat,
        anchor: NSView
    ) -> Int {
        let matchesPrimary = Self.tabMatchesDeckScope(primaryTab, hostId: hostId, agentId: agentId)
        let matchesSecondary = Self.tabMatchesDeckScope(secondaryTab, hostId: hostId, agentId: agentId)
        if matchesPrimary && !matchesSecondary {
            return 0
        }
        if matchesSecondary && !matchesPrimary {
            return 1
        }
        // Geometric fallback inside the enclosing Inspector hosting hierarchy.
        var candidateHost: NSView? = nil
        var cursor: NSView? = anchor.superview
        while let view = cursor {
            let className = String(describing: type(of: view))
            if className.contains("NSHostingView"), view.bounds.width >= 360 {
                candidateHost = view
            }
            if className.contains("NSSplitView") {
                break
            }
            cursor = view.superview
        }
        if let inspectorContainer = candidateHost {
            let pt = inspectorContainer.convert(anchor.bounds.origin, from: anchor)
            let dividerX = inspectorContainer.bounds.width * max(0.2, min(0.8, splitRatio))
            return pt.x < (dividerX + 3.5) ? 0 : 1
        }
        return 0
    }

    private static func tabMatchesDeckScope(
        _ tab: OrbitSidePanelTab?,
        hostId: String,
        agentId: String
    ) -> Bool {
        guard let tab, !agentId.isEmpty else { return false }
        guard tab.kind == .subagent || tab.kind == .peerSplit else { return false }
        if let rawTarget = tab.targetId {
            if rawTarget == agentId || rawTarget == "\(hostId)::\(agentId)" {
                if let explicitHost = tab.hostId, !explicitHost.isEmpty, !hostId.isEmpty {
                    return explicitHost == hostId
                }
                return true
            }
        }
        return false
    }

    // MARK: - First Responder Classification

    private struct ResponderClassification {
        var isTerminalOrWebView: Bool = false
        var isCodeEditor: Bool = false
        var hasMarkedIME: Bool = false
        var isEditingText: Bool = false
        var hasNonEmptyText: Bool = false
        var isInsideDecisionDeck: Bool = false
    }

    private static func classifyResponder(_ responder: NSResponder?, deckAnchor: NSView) -> ResponderClassification {
        var info = ResponderClassification()
        guard let responder else { return info }

        if let textView = responder as? NSTextView {
            if textView.hasMarkedText() {
                info.hasMarkedIME = true
            }
            if textView.isEditable {
                info.isEditingText = true
                info.hasNonEmptyText = !textView.string.isEmpty
            }
        } else if let textField = responder as? NSTextField {
            if textField.isEditable {
                info.isEditingText = true
                info.hasNonEmptyText = !textField.stringValue.isEmpty
            }
        } else if let rawText = responder as? NSText {
            info.isEditingText = true
            info.hasNonEmptyText = !rawText.string.isEmpty
        }

        let deckHostingRoot: NSView? = {
            var cur: NSView? = deckAnchor
            while let v = cur {
                if String(describing: type(of: v)).contains("NSHostingView") {
                    return v
                }
                cur = v.superview
            }
            return deckAnchor.superview
        }()

        var viewCursor = responder as? NSView
        if viewCursor == nil, let tv = responder as? NSTextView {
            viewCursor = tv
        }
        while let v = viewCursor {
            if v is OrbitTerminalHostNSView {
                info.isTerminalOrWebView = true
                break
            }
            let cls = String(describing: type(of: v))
            if cls.contains("Terminal") || cls.contains("WebView") || cls.contains("WKView") {
                info.isTerminalOrWebView = true
                break
            }
            if cls.contains("CodeEditor") {
                info.isCodeEditor = true
            }
            // Check whether responder lives inside the same Decision Deck subtree.
            if let deckRoot = deckHostingRoot, v === deckRoot {
                // Only treat as inside Decision Deck if deckRoot is a compact/bottom dock host or
                // the responder is spatially near `deckAnchor` (not OmniComposer below it!).
                if let respView = responder as? NSView {
                    let respRectInRoot = deckRoot.convert(respView.bounds, from: respView)
                    let anchorPtInRoot = deckRoot.convert(deckAnchor.bounds.origin, from: deckAnchor)
                    // In OrbitStageBottomDockView, PendingDecisionsDeck sits ABOVE OmniComposerBarView;
                    // in flipped SwiftUI hosting coordinates, OmniComposer has larger Y than PendingDecisionsDeck.
                    let dy = abs(respRectInRoot.midY - anchorPtInRoot.y)
                    if dy <= 520 {
                        // Exclude `OrbitMacComposerInputTextView` explicitly by class name!
                        let responderCls = String(describing: type(of: respView))
                        if !responderCls.contains("Composer") && !responderCls.contains("Find") {
                            info.isInsideDecisionDeck = true
                        }
                    }
                }
            }
            viewCursor = v.superview
        }

        return info
    }
}

/// Zero-size AppKit anchor view bridging `OrbitDecisionShortcutState` and `OrbitDecisionShortcutMonitorHolder`
/// to the enclosing `NSWindow` lifecycle.
struct OrbitDecisionShortcutAnchor: NSViewRepresentable {
    let state: OrbitDecisionShortcutState
    let monitorHolder: OrbitDecisionShortcutMonitorHolder
    let isEnabled: Bool

    func makeNSView(context: Context) -> OrbitDecisionShortcutProbeView {
        let view = OrbitDecisionShortcutProbeView(frame: .zero)
        view.isHidden = true
        view.state = state
        view.monitorHolder = monitorHolder
        view.isMonitorEnabled = isEnabled
        state.anchorView = view
        view.syncMonitor()
        return view
    }

    func updateNSView(_ nsView: OrbitDecisionShortcutProbeView, context: Context) {
        nsView.state = state
        nsView.monitorHolder = monitorHolder
        nsView.isMonitorEnabled = isEnabled
        state.anchorView = nsView
        nsView.syncMonitor()
    }

    static func dismantleNSView(_ nsView: OrbitDecisionShortcutProbeView, coordinator: ()) {
        nsView.monitorHolder?.stop()
        nsView.state?.anchorView = nil
    }

    @MainActor
    final class OrbitDecisionShortcutProbeView: NSView {
        weak var state: OrbitDecisionShortcutState?
        var monitorHolder: OrbitDecisionShortcutMonitorHolder?
        var isMonitorEnabled: Bool = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            state?.anchorView = self
            syncMonitor()
        }

        func syncMonitor() {
            guard isMonitorEnabled, window != nil, let state else {
                monitorHolder?.stop()
                return
            }
            monitorHolder?.start { [weak state] event in
                state?.handleKeyDown(event) ?? event
            }
        }
    }
}
