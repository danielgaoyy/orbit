import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Shared Composer NSScrollView (Deferred Resize Sync + Zero Phantom Scroll Space)

@MainActor
final class OrbitMacComposerScrollView: NSScrollView {
    enum PendingScrollSync: Equatable {
        case none
        case resetToTop
        case revealSelection
    }

    private var lastLaidOutSize: CGSize = .zero
    private(set) var pendingScrollSync: PendingScrollSync = .none
    private var expectedTargetHeight: CGFloat? = nil
    private var scrollSyncToken: UInt64 = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureChrome()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureChrome()
    }

    private func configureChrome() {
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsetsZero
    }

    /// Coordinates `documentView` sizing and `clipView` scroll positioning after a programmatic
    /// text replacement (history recall, draft restore, clear) or edit that changes editor height.
    func syncAfterTextChange(
        targetHeight: CGFloat,
        rawContentHeight: CGFloat,
        isEmpty: Bool
    ) {
        guard let tv = documentView as? OrbitMacComposerTextView else { return }
        let width = contentSize.width > 1 ? contentSize.width : tv.frame.width
        let currentViewportHeight = contentSize.height
        let fitsWithoutScrolling = isEmpty || rawContentHeight <= targetHeight + 0.5
        let desiredSync: PendingScrollSync = fitsWithoutScrolling ? .resetToTop : .revealSelection

        if width > 1 {
            let desiredDocHeight = max(rawContentHeight, currentViewportHeight)
            if abs(tv.frame.width - width) > 0.5 || abs(tv.frame.height - desiredDocHeight) > 0.5 {
                tv.setFrameSize(NSSize(width: width, height: desiredDocHeight))
            }
        }

        let isAlreadyAtTargetHeight = currentViewportHeight > 1 && abs(currentViewportHeight - targetHeight) <= 1.0
        if isAlreadyAtTargetHeight {
            pendingScrollSync = .none
            expectedTargetHeight = nil
            applyScrollSync(desiredSync, textView: tv, rawContentHeight: rawContentHeight)
            return
        }

        if desiredSync == .resetToTop {
            contentView.setBoundsOrigin(.zero)
            reflectScrolledClipView(contentView)
        }
        pendingScrollSync = desiredSync
        expectedTargetHeight = targetHeight
        scrollSyncToken &+= 1
        let token = scrollSyncToken
        DispatchQueue.main.async { [weak self] in
            guard let self, self.scrollSyncToken == token, self.pendingScrollSync != .none else { return }
            self.flushPendingScrollSyncIfReady(force: true)
        }
    }

    override func layout() {
        super.layout()
        let size = contentSize
        guard size.width > 1 else { return }
        let widthChanged = abs(size.width - lastLaidOutSize.width) > 0.5
        let heightChanged = abs(size.height - lastLaidOutSize.height) > 0.5
        guard widthChanged || heightChanged || pendingScrollSync != .none else { return }
        lastLaidOutSize = size

        guard let tv = documentView as? OrbitMacComposerTextView else { return }
        let rawHeight = tv.measureWrappedContentHeight(forAvailableWidth: size.width)
        let desiredDocHeight = max(rawHeight, size.height)
        if abs(tv.frame.width - size.width) > 0.5 || abs(tv.frame.height - desiredDocHeight) > 0.5 {
            tv.setFrameSize(NSSize(width: size.width, height: desiredDocHeight))
        }
        if widthChanged {
            tv.reportMeasuredHeightIfNeeded(forAvailableWidth: size.width, allowMaxHeightFastPath: false)
        }

        if pendingScrollSync != .none {
            let reachedTarget = expectedTargetHeight.map { abs(size.height - $0) <= 1.5 } ?? true
            if reachedTarget || heightChanged {
                flushPendingScrollSyncIfReady(force: false, precomputedRawHeight: rawHeight)
            }
        } else if heightChanged {
            clampScrollOriginIfNeeded(textView: tv, rawContentHeight: rawHeight)
        }
    }

    private func flushPendingScrollSyncIfReady(force: Bool, precomputedRawHeight: CGFloat? = nil) {
        guard pendingScrollSync != .none,
              let tv = documentView as? OrbitMacComposerTextView else { return }
        if !force, let expected = expectedTargetHeight, contentSize.height > 1, abs(contentSize.height - expected) > 1.5 {
            return
        }
        let action = pendingScrollSync
        pendingScrollSync = .none
        expectedTargetHeight = nil
        let rawHeight = precomputedRawHeight ?? tv.measureWrappedContentHeight(forAvailableWidth: contentSize.width)
        if contentSize.width > 1 {
            let desiredDocHeight = max(rawHeight, contentSize.height)
            if abs(tv.frame.width - contentSize.width) > 0.5 || abs(tv.frame.height - desiredDocHeight) > 0.5 {
                tv.setFrameSize(NSSize(width: contentSize.width, height: desiredDocHeight))
            }
        }
        applyScrollSync(action, textView: tv, rawContentHeight: rawHeight)
    }

    private func applyScrollSync(
        _ action: PendingScrollSync,
        textView: OrbitMacComposerTextView,
        rawContentHeight: CGFloat
    ) {
        switch action {
        case .none:
            break
        case .resetToTop:
            contentView.setBoundsOrigin(.zero)
            reflectScrolledClipView(contentView)
        case .revealSelection:
            clampScrollOriginIfNeeded(textView: textView, rawContentHeight: rawContentHeight)
            textView.scrollRangeToVisible(textView.selectedRange())
            clampScrollOriginIfNeeded(textView: textView, rawContentHeight: rawContentHeight)
        }
    }

    private func clampScrollOriginIfNeeded(
        textView: OrbitMacComposerTextView,
        rawContentHeight: CGFloat
    ) {
        let viewportHeight = contentSize.height
        guard viewportHeight > 1 else { return }
        if rawContentHeight <= viewportHeight + 0.5 {
            if abs(contentView.bounds.origin.y) > 0.5 {
                contentView.setBoundsOrigin(.zero)
                reflectScrolledClipView(contentView)
            }
            return
        }
        let maxOriginY = max(0, textView.frame.height - viewportHeight)
        let currentY = contentView.bounds.origin.y
        let clampedY = min(maxOriginY, max(0, currentY))
        if abs(clampedY - currentY) > 0.5 {
            contentView.setBoundsOrigin(NSPoint(x: 0, y: clampedY))
            reflectScrolledClipView(contentView)
        }
    }
}

// MARK: - 120Hz Keystroke-Isolated Editor Leaf Host (`OrbitMacComposerEditorHost`)

struct OrbitComposerCursorRequest: Equatable {
    let nonce: UInt64
    let offset: Int
}

/// Dedicated leaf view isolating `store.composer.text`, IME marked-text, and auto-grow height
/// observations so typing characters at 120Hz never invalidates `OrbitMacComposerBarView` toolbars,
/// menus, model pickers, context trays, or docked shelves.
struct OrbitMacComposerEditorHost: View {
    @Bindable var store: OrbitMacAppStore
    let placeholderText: String
    let readingFontSize: CGFloat
    var contentFontFamily: String? = nil
    let sendOnEnter: Bool
    let focusNonce: Int
    let cursorRequest: OrbitComposerCursorRequest?
    let inlineMentionTargets: [OrbitInlineMentionTarget]
    let onTextEdited: () -> Void
    let onClearDismissal: () -> Void
    let onActiveTokenChanged: (OrbitComposerActiveToken?) -> Void
    let onEnterAction: (NSEvent.ModifierFlags) -> Bool
    let onNavigationKey: (UInt16) -> Bool
    let onSpaceKey: (NSRange) -> Bool
    let onCyclePermissionMode: () -> Bool
    let onAtomicMentionEdit: (Bool, NSRange) -> Bool
    let onBackspaceAtStart: (_ hasMarkedText: Bool) -> Bool
    let onEscapeKey: () -> Bool
    let onHistoryNavigate: (Int) -> Bool
    let onDropFiles: ([URL]) -> Void
    let onDragTargetedChanged: (Bool) -> Void
    let onPasteImage: (Data, String) -> Void
    let onPasteTiffImage: (Data, String) -> Void
    let onLargeTextPasted: (String) -> Bool
    let onFocusChanged: (Bool) -> Void

    @State private var hasActiveMarkedText: Bool = false
    @State private var measuredEditorHeight: CGFloat = OrbitMacComposerLogic.minEditorHeight

    var body: some View {
        let currentText = store.composer.text
        let showPlaceholder = currentText.isEmpty && !hasActiveMarkedText
        let editorHeightBounds = OrbitMacComposerLogic.scaledEditorHeightBounds(
            forReadingFontSize: readingFontSize
        )
        let fontScale = max(0.85, min(1.35, readingFontSize / 14.0))
        let editorHeight = OrbitMacComposerLogic.clampedEditorHeight(
            measuredHeight: showPlaceholder ? editorHeightBounds.min : measuredEditorHeight,
            fontScale: fontScale
        )

        ZStack(alignment: .topLeading) {
            if showPlaceholder {
                Text(placeholderText)
                    .font(
                        Font(
                            OrbitPlatformDensity.resolveNSFont(
                                family: contentFontFamily,
                                size: readingFontSize,
                                weight: .regular
                            )
                        )
                    )
                    .foregroundStyle(Color(nsColor: .placeholderTextColor))
                    .padding(.leading, OrbitMacComposerLogic.editorCaretClearancePadding)
                    .padding(.top, 4)
                    .lineLimit(1)
                    .allowsHitTesting(false)
            }

            OrbitMacComposerTextViewBridge(
                draftKey: store.composer.activeDraftKey,
                text: Binding(
                    get: { store.composer.text },
                    set: { store.composer.text = $0 }
                ),
                hasMarkedText: $hasActiveMarkedText,
                cursorRequest: cursorRequest,
                measuredHeight: $measuredEditorHeight,
                minHeight: editorHeightBounds.min,
                maxHeight: editorHeightBounds.max,
                fontSize: readingFontSize,
                contentFontFamily: contentFontFamily,
                sendOnEnter: sendOnEnter,
                focusNonce: focusNonce,
                inlineMentionTargets: inlineMentionTargets,
                onTextEdited: onTextEdited,
                onClearDismissal: onClearDismissal,
                onActiveTokenChanged: onActiveTokenChanged,
                onEnterAction: onEnterAction,
                onNavigationKey: onNavigationKey,
                onSpaceKey: onSpaceKey,
                onCyclePermissionMode: onCyclePermissionMode,
                onAtomicMentionEdit: onAtomicMentionEdit,
                onBackspaceAtStart: {
                    onBackspaceAtStart(hasActiveMarkedText)
                },
                onEscapeKey: onEscapeKey,
                onHistoryNavigate: onHistoryNavigate,
                onDropFiles: onDropFiles,
                onDragTargetedChanged: onDragTargetedChanged,
                onPasteImage: onPasteImage,
                onPasteTiffImage: onPasteTiffImage,
                onLargeTextPasted: onLargeTextPasted,
                onFocusChanged: onFocusChanged
            )
            .frame(height: editorHeight)
        }
        .onChange(of: store.composer.activeDraftKey) { _, _ in
            hasActiveMarkedText = false
            if store.composer.text.isEmpty {
                measuredEditorHeight = OrbitMacComposerLogic.scaledEditorHeightBounds(
                    forReadingFontSize: readingFontSize
                ).min
            }
        }
    }
}

// MARK: - AppKit NSTextView SwiftUI Bridge

struct OrbitMacComposerTextViewBridge: NSViewRepresentable {
    var draftKey: String = ""
    @Binding var text: String
    @Binding var hasMarkedText: Bool
    let cursorRequest: OrbitComposerCursorRequest?
    @Binding var measuredHeight: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let fontSize: CGFloat
    var contentFontFamily: String? = nil
    let sendOnEnter: Bool
    let focusNonce: Int
    let inlineMentionTargets: [OrbitInlineMentionTarget]
    let onTextEdited: () -> Void
    let onClearDismissal: () -> Void
    let onActiveTokenChanged: (OrbitComposerActiveToken?) -> Void
    let onEnterAction: (NSEvent.ModifierFlags) -> Bool
    let onNavigationKey: (UInt16) -> Bool
    let onSpaceKey: (NSRange) -> Bool
    let onCyclePermissionMode: () -> Bool
    let onAtomicMentionEdit: (Bool, NSRange) -> Bool
    let onBackspaceAtStart: () -> Bool
    let onEscapeKey: () -> Bool
    let onHistoryNavigate: (Int) -> Bool
    let onDropFiles: ([URL]) -> Void
    let onDragTargetedChanged: (Bool) -> Void
    let onPasteImage: (Data, String) -> Void
    let onPasteTiffImage: (Data, String) -> Void
    let onLargeTextPasted: (String) -> Bool
    var onFocusChanged: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = OrbitMacComposerScrollView()

        let textView = OrbitMacComposerTextView()
        let coordinator = context.coordinator
        textView.delegate = coordinator
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        _ = textView.updateHeightBounds(minHeight: minHeight, maxHeight: maxHeight)

        // Wire callbacks ONCE through weak coordinator so `updateNSView` allocates zero closures per keystroke.
        textView.onEnterAction = { [weak coordinator] flags in
            coordinator?.parent.onEnterAction(flags) ?? false
        }
        textView.onNavigationKey = { [weak coordinator] keyCode in
            coordinator?.parent.onNavigationKey(keyCode) ?? false
        }
        textView.onSpaceKey = { [weak coordinator] range in
            coordinator?.parent.onSpaceKey(range) ?? false
        }
        textView.onCyclePermissionMode = { [weak coordinator] in
            coordinator?.parent.onCyclePermissionMode() ?? false
        }
        textView.onAtomicMentionEdit = { [weak coordinator] isForward, range in
            coordinator?.parent.onAtomicMentionEdit(isForward, range) ?? false
        }
        textView.onBackspaceAtStart = { [weak coordinator] in
            coordinator?.parent.onBackspaceAtStart() ?? false
        }
        textView.onEscapeKey = { [weak coordinator] in
            coordinator?.parent.onEscapeKey() ?? false
        }
        textView.onHistoryNavigate = { [weak coordinator] delta in
            coordinator?.parent.onHistoryNavigate(delta) ?? false
        }
        textView.onFilesDropped = { [weak coordinator] urls in
            coordinator?.parent.onDropFiles(urls)
        }
        textView.onDragTargetedChanged = { [weak coordinator] targeted in
            coordinator?.parent.onDragTargetedChanged(targeted)
        }
        textView.onImagePasted = { [weak coordinator] data, filename in
            coordinator?.parent.onPasteImage(data, filename)
        }
        textView.onTiffImagePasted = { [weak coordinator] data, filename in
            coordinator?.parent.onPasteTiffImage(data, filename)
        }
        textView.onLargeTextPasted = { [weak coordinator] content in
            coordinator?.parent.onLargeTextPasted(content) ?? false
        }
        textView.onMarkedTextStateChanged = { [weak coordinator] marked in
            coordinator?.handleMarkedTextChanged(marked)
        }
        textView.onMeasuredHeightChanged = { [weak coordinator] nextHeight in
            guard let coordinator else { return }
            if abs(coordinator.parent.measuredHeight - nextHeight) > 0.5 {
                coordinator.parent.measuredHeight = nextHeight
            }
        }
        textView.onFocusChanged = { [weak coordinator] focused in
            coordinator?.parent.onFocusChanged(focused)
        }

        textView.sendOnEnter = sendOnEnter
        _ = textView.applyFontIfNeeded(fontSize, contentFontFamily: contentFontFamily)
        coordinator.lastAppliedSendOnEnter = sendOnEnter
        coordinator.lastDraftKey = draftKey
        coordinator.lastSyncedText = textView.string

        scrollView.documentView = textView
        coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = scrollView.documentView as? OrbitMacComposerTextView else { return }

        if coordinator.lastAppliedSendOnEnter != sendOnEnter {
            coordinator.lastAppliedSendOnEnter = sendOnEnter
            textView.sendOnEnter = sendOnEnter
        }
        let boundsChanged = textView.updateHeightBounds(minHeight: minHeight, maxHeight: maxHeight)
        let fontChanged = textView.applyFontIfNeeded(fontSize, contentFontFamily: contentFontFamily)

        // When switching sessions/drafts while a CJK IME composition is active, cancel the in-flight
        // marked text under `isApplyingUpdate = true` so `unmarkText()` never leaks the old session's
        // text into the new session's draft before programmatic replacement.
        let draftKeyChanged = coordinator.lastDraftKey != draftKey
        if draftKeyChanged {
            coordinator.lastDraftKey = draftKey
            coordinator.isApplyingUpdate = true
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
            coordinator.wasMarkedTextActive = false
            coordinator.isApplyingUpdate = false
        }

        // Fast-path skip O(L) `textView.string` bridge when `text` matches what the coordinator
        // already echoed from `textDidChange` or `unmarkText` (standard 120Hz typing path).
        let storageLength = textView.textStorage?.length ?? 0
        let matchesLastSynced = !draftKeyChanged
            && (text == coordinator.lastSyncedText && storageLength == text.utf16.count)
        // Only cancel active CJK IME marked text on a genuine programmatic non-empty -> empty clear
        // (e.g., remote send/clear or local submit), never when typing fresh Pinyin into an empty box.
        let shouldCancelMarkedForClear = !draftKeyChanged
            && text.isEmpty
            && !coordinator.lastSyncedText.isEmpty
            && textView.hasMarkedText()
        if shouldCancelMarkedForClear {
            coordinator.isApplyingUpdate = true
            textView.inputContext?.discardMarkedText()
            textView.unmarkText()
            coordinator.wasMarkedTextActive = false
            coordinator.isApplyingUpdate = false
            DispatchQueue.main.async { [weak coordinator] in
                guard let coordinator, let tv = coordinator.textView, !tv.hasMarkedText() else { return }
                if coordinator.parent.hasMarkedText {
                    coordinator.parent.hasMarkedText = false
                }
            }
        }
        let needsTextReplace = !matchesLastSynced && !textView.hasMarkedText() && (textView.string != text)

        let unappliedCursorRequest: OrbitComposerCursorRequest? = {
            guard let req = cursorRequest, req.nonce != coordinator.lastAppliedCursorNonce else { return nil }
            return req
        }()

        var textReplaced = false
        if needsTextReplace {
            textReplaced = true
            textView.resetForProgrammaticReplacement()
            let newLength = (text as NSString).length
            let clampedRanges: [NSValue] = textView.selectedRanges.map { val in
                let raw = val.rangeValue
                let loc = min(max(0, raw.location), newLength)
                let len = min(max(0, raw.length), max(0, newLength - loc))
                return NSValue(range: NSRange(location: loc, length: len))
            }
            coordinator.isApplyingUpdate = true
            textView.string = text
            coordinator.lastSyncedText = text
            if let req = unappliedCursorRequest {
                coordinator.lastAppliedCursorNonce = req.nonce
                let safePos = min(max(0, req.offset), newLength)
                textView.setSelectedRange(NSRange(location: safePos, length: 0))
            } else {
                let isFocused = textView.window?.firstResponder === textView
                if !isFocused || draftKeyChanged {
                    textView.setSelectedRange(NSRange(location: newLength, length: 0))
                } else {
                    textView.selectedRanges = clampedRanges.isEmpty
                        ? [NSValue(range: NSRange(location: newLength, length: 0))]
                        : clampedRanges
                }
            }
            coordinator.isApplyingUpdate = false
            // Read LIVE text/selection when the async pass drains so rapid typing never gets
            // overwritten by a stale pre-keystroke snapshot.
            DispatchQueue.main.async { [weak coordinator] in
                coordinator?.publishLiveActiveTokenFromTextView(clearDismissal: true)
            }
        } else if let req = unappliedCursorRequest, !textView.hasMarkedText() {
            coordinator.lastAppliedCursorNonce = req.nonce
            let newLength = textView.textStorage?.length ?? 0
            let safePos = min(max(0, req.offset), newLength)
            coordinator.isApplyingUpdate = true
            textView.setSelectedRange(NSRange(location: safePos, length: 0))
            coordinator.isApplyingUpdate = false
            DispatchQueue.main.async { [weak coordinator] in
                coordinator?.publishLiveActiveTokenFromTextView(clearDismissal: false)
            }
        } else if draftKeyChanged {
            coordinator.lastSyncedText = text
        }

        if !textView.hasMarkedText() {
            textView.applyInlineMentionHighlighting(targets: inlineMentionTargets)
        }

        if textReplaced || fontChanged || boundsChanged {
            let measurement = textView.reportMeasuredHeightIfNeeded(
                forAvailableWidth: scrollView.contentSize.width,
                allowMaxHeightFastPath: false
            )
            if textReplaced {
                if let composerScroll = scrollView as? OrbitMacComposerScrollView {
                    composerScroll.syncAfterTextChange(
                        targetHeight: measurement.clampedHeight,
                        rawContentHeight: measurement.rawHeight,
                        isEmpty: text.isEmpty
                    )
                } else if text.isEmpty {
                    scrollView.contentView.setBoundsOrigin(.zero)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                } else {
                    textView.scrollRangeToVisible(textView.selectedRange())
                }
            }
        }
        if coordinator.lastFocusNonce != focusNonce {
            coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OrbitMacComposerTextViewBridge
        weak var textView: OrbitMacComposerTextView?
        var lastFocusNonce: Int = 0
        var lastAppliedSendOnEnter: Bool? = nil
        var lastAppliedCursorNonce: UInt64 = 0
        var lastDraftKey: String = ""
        var lastSyncedText: String = ""
        var wasMarkedTextActive: Bool = false
        var isApplyingUpdate: Bool = false

        init(parent: OrbitMacComposerTextViewBridge) {
            self.parent = parent
        }

        func handleMarkedTextChanged(_ marked: Bool) {
            guard !isApplyingUpdate else {
                wasMarkedTextActive = marked
                return
            }
            guard marked != wasMarkedTextActive else { return }
            wasMarkedTextActive = marked
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            if marked {
                publishActiveToken(in: "", cursorUtf16Offset: 0, hasMarkedText: true)
            } else if let tv = textView {
                // AppKit IME confirmation via `unmarkText()` may NOT fire `didChangeText()`;
                // sync committed text here so `updateNSView` never wipes or desyncs CJK input.
                let current = tv.string
                lastSyncedText = current
                if parent.text != current {
                    parent.text = current
                    parent.onTextEdited()
                }
                publishActiveToken(in: current, cursorUtf16Offset: tv.selectedRange().location, hasMarkedText: false)
            }
        }

        func publishLiveActiveTokenFromTextView(clearDismissal: Bool) {
            if clearDismissal {
                parent.onClearDismissal()
            }
            guard let tv = textView else { return }
            let marked = tv.hasMarkedText()
            if marked {
                publishActiveToken(in: "", cursorUtf16Offset: 0, hasMarkedText: true)
            } else {
                publishActiveToken(
                    in: tv.string,
                    cursorUtf16Offset: tv.selectedRange().location,
                    hasMarkedText: false
                )
            }
        }

        func publishActiveToken(in text: String, cursorUtf16Offset: Int, hasMarkedText: Bool) {
            let nextToken: OrbitComposerActiveToken? = hasMarkedText
                ? nil
                : OrbitComposerCompletionParser.activeToken(in: text, cursorUtf16Offset: cursorUtf16Offset)
            parent.onActiveTokenChanged(nextToken)
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView else { return }
            let marked = tv.hasMarkedText()
            wasMarkedTextActive = marked
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            guard !marked else {
                publishActiveToken(in: "", cursorUtf16Offset: 0, hasMarkedText: true)
                return
            }
            let currentText = tv.string
            lastSyncedText = currentText
            if parent.text != currentText {
                parent.text = currentText
                parent.onTextEdited()
            }
            publishActiveToken(in: currentText, cursorUtf16Offset: tv.selectedRange().location, hasMarkedText: false)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            let currentText = tv.string
            publishActiveToken(in: currentText, cursorUtf16Offset: tv.selectedRange().location, hasMarkedText: false)
        }
    }
}
