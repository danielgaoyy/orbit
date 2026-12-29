import AppKit
import Foundation
import OrbitAppleCore
import OrbitAppleLogic
import SwiftUI

// MARK: - AppKit NSViewRepresentable Code Editor Bridge (Full-Viewport Clickable Sizing + Lazy Highlight Hooks)

struct OrbitCodeEditorTextViewBridge: NSViewRepresentable {
    let documentBox: OrbitCodeEditorDocumentBox
    let externalDocumentVersion: Int
    let cursorState: OrbitCodeEditorCursorState
    let cursorRequest: OrbitCodeEditorCursorRequest?
    let findBarRequestNonce: UInt64
    let focusEditorNonce: UInt64
    let palette: OrbitPalette
    let density: OrbitPlatformDensity
    let isWritable: Bool
    let wordWrap: Bool
    let languageIdentifier: String
    let filePath: String
    let focusLineRange: ClosedRange<Int>?
    let diagnostics: [OrbitEditorDiagnostic]
    let gitMarkersByLine: [Int: OrbitGutterGitMarker]
    let highlightRevision: UInt64
    let ghostText: String?
    let ghostAnchorOffset: Int?
    let onTextEdited: () -> Void
    let onSave: () -> Void
    let onToggleEdit: () -> Void
    let onInlineAiEdit: () -> Void
    let onLspQuickFix: (Int, Int) -> Void
    let onGoToLine: () -> Void
    let onSymbolOutline: () -> Void
    let onAcceptFimAll: () -> Bool
    let onAcceptFimWord: () -> Bool
    let onDismissFimOrPopover: () -> Bool
    let onTypeThrough: (String) -> Bool
    let onCursorMovedAwayFromGhost: () -> Void
    let onLspHover: (Int, Int) -> Void
    let onLspDefinition: (Int, Int) -> Void
    let onLspReferences: (Int, Int) -> Void
    let onLspCompletions: (Int, Int) -> Void
    let onLspRename: (Int, Int) -> Void
    let onLspFormat: () -> Void
    let onGutterDiagnosticClicked: (Int, [OrbitEditorDiagnostic]) -> Void
    let onVisibleLinesChanged: (ClosedRange<Int>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.clipsToBounds = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wordWrap
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true

        let textView = OrbitCodeEditorTextView()
        let coordinator = context.coordinator
        textView.delegate = coordinator
        textView.isHorizontallyResizable = !wordWrap
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width, .height]
        textView.minSize = scrollView.contentSize
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.languageIdentifier = languageIdentifier
        textView.filePath = filePath

        textView.onSaveRequested = { [weak coordinator] in coordinator?.parent.onSave() }
        textView.onToggleEditRequested = { [weak coordinator] in coordinator?.parent.onToggleEdit() }
        textView.onInlineAiEditRequested = { [weak coordinator] in coordinator?.parent.onInlineAiEdit() }
        textView.onQuickFixRequested = { [weak coordinator] line, col in coordinator?.parent.onLspQuickFix(line, col) }
        textView.onGoToLineRequested = { [weak coordinator] in coordinator?.parent.onGoToLine() }
        textView.onSymbolOutlineRequested = { [weak coordinator] in coordinator?.parent.onSymbolOutline() }
        textView.onAcceptFimAll = { [weak coordinator] in coordinator?.parent.onAcceptFimAll() ?? false }
        textView.onAcceptFimWord = { [weak coordinator] in coordinator?.parent.onAcceptFimWord() ?? false }
        textView.onDismissFimOrPopover = { [weak coordinator] in coordinator?.parent.onDismissFimOrPopover() ?? false }
        textView.onTypeThroughCandidate = { [weak coordinator] ch in coordinator?.parent.onTypeThrough(ch) ?? false }
        textView.onHoverRequested = { [weak coordinator] line, col in coordinator?.parent.onLspHover(line, col) }
        textView.onDefinitionRequested = { [weak coordinator] line, col in coordinator?.parent.onLspDefinition(line, col) }
        textView.onReferencesRequested = { [weak coordinator] line, col in coordinator?.parent.onLspReferences(line, col) }
        textView.onCompletionsRequested = { [weak coordinator] line, col in coordinator?.parent.onLspCompletions(line, col) }
        textView.onRenameRequested = { [weak coordinator] line, col in coordinator?.parent.onLspRename(line, col) }
        textView.onFormatRequested = { [weak coordinator] in coordinator?.parent.onLspFormat() }
        textView.onUnmarkText = { [weak coordinator] in coordinator?.handleUnmarkText() }

        let gutter = OrbitCodeEditorGutterRulerView(scrollView: scrollView, textView: textView)
        gutter.onDiagnosticDotClicked = { [weak coordinator] line, diags in
            coordinator?.parent.onGutterDiagnosticClicked(line, diags)
        }
        gutter.onLineClicked = { [weak coordinator] line in
            coordinator?.jumpToLine(line)
        }

        scrollView.documentView = textView
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        coordinator.scrollView = scrollView
        coordinator.textView = textView
        coordinator.gutterView = gutter
        coordinator.observeScrollBoundsAndFrame(of: scrollView)

        coordinator.applyStyleIfNeeded(
            to: textView,
            scrollView: scrollView,
            gutter: gutter,
            palette: palette,
            density: density,
            isWritable: isWritable,
            wordWrap: wordWrap
        )
        coordinator.isApplyingUpdate = true
        textView.string = documentBox.text
        coordinator.lastAppliedDocumentVersion = externalDocumentVersion
        coordinator.rebuildLineOffsets(for: documentBox.text as NSString)
        coordinator.isApplyingUpdate = false
        coordinator.syncViewportSizing(for: textView, scrollView: scrollView, wordWrap: wordWrap)
        coordinator.applySyntaxHighlightingAndDiagnostics(
            lineSlots: documentBox.highlightedLineSlots,
            diagnostics: diagnostics,
            palette: palette,
            density: density,
            resetFullDocumentBase: true
        )
        coordinator.lastAppliedHighlightRevision = highlightRevision
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = scrollView.documentView as? OrbitCodeEditorTextView,
              let gutter = coordinator.gutterView else { return }

        if textView.languageIdentifier != languageIdentifier {
            textView.languageIdentifier = languageIdentifier
        }
        if textView.filePath != filePath {
            textView.filePath = filePath
        }

        let styleChanged = coordinator.applyStyleIfNeeded(
            to: textView,
            scrollView: scrollView,
            gutter: gutter,
            palette: palette,
            density: density,
            isWritable: isWritable,
            wordWrap: wordWrap
        )
        coordinator.syncViewportSizing(for: textView, scrollView: scrollView, wordWrap: wordWrap)

        if coordinator.lastFocusEditorNonce != focusEditorNonce {
            coordinator.lastFocusEditorNonce = focusEditorNonce
            if focusEditorNonce > 0 {
                DispatchQueue.main.async {
                    textView.window?.makeFirstResponder(textView)
                }
            }
        }

        if coordinator.lastFindBarRequestNonce != findBarRequestNonce {
            coordinator.lastFindBarRequestNonce = findBarRequestNonce
            if findBarRequestNonce > 0 {
                DispatchQueue.main.async {
                    textView.window?.makeFirstResponder(textView)
                    let menuItem = NSMenuItem()
                    menuItem.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
                    textView.performFindPanelAction(menuItem)
                }
            }
        }

        if textView.focusLineRange != focusLineRange {
            textView.focusLineRange = focusLineRange
            gutter.focusRange = focusLineRange
            textView.needsDisplay = true
            gutter.needsDisplay = true
        }
        if gutter.gitMarkersByLine != gitMarkersByLine {
            gutter.gitMarkersByLine = gitMarkersByLine
            gutter.needsDisplay = true
        }

        let diagsByLine = Dictionary(grouping: diagnostics, by: \.line)
        let diagsChanged = coordinator.lastDiagnosticsSignature != diagnostics
        if diagsChanged {
            coordinator.lastDiagnosticsSignature = diagnostics
            gutter.diagnosticsByLine = diagsByLine
            gutter.needsDisplay = true
        }

        if textView.ghostText != ghostText || textView.ghostAnchorOffset != ghostAnchorOffset {
            textView.ghostAnchorOffset = ghostAnchorOffset
            textView.ghostText = ghostText
        }

        let unappliedCursor: OrbitCodeEditorCursorRequest? = {
            guard let req = cursorRequest, req.nonce != coordinator.lastAppliedCursorNonce else { return nil }
            return req
        }()

        var documentReplaced = false
        if coordinator.lastAppliedDocumentVersion != externalDocumentVersion {
            documentReplaced = true
            coordinator.lastAppliedDocumentVersion = externalDocumentVersion
            let targetText = documentBox.text
            let preserveUndo = documentBox.preserveUndoOnNextReplace
            documentBox.preserveUndoOnNextReplace = false
            coordinator.isApplyingUpdate = true
            if textView.hasMarkedText() {
                textView.unmarkText()
            }
            let newLen = (targetText as NSString).length
            let clamped = textView.selectedRanges.map { val -> NSValue in
                let r = val.rangeValue
                let loc = min(max(0, r.location), newLen)
                let len = min(max(0, r.length), max(0, newLen - loc))
                return NSValue(range: NSRange(location: loc, length: len))
            }
            if preserveUndo, let textStorage = textView.textStorage {
                let fullRange = NSRange(location: 0, length: textStorage.length)
                textView.breakUndoCoalescing()
                if textView.shouldChangeText(in: fullRange, replacementString: targetText) {
                    textStorage.beginEditing()
                    textStorage.replaceCharacters(in: fullRange, with: targetText)
                    textStorage.endEditing()
                    textView.didChangeText()
                } else {
                    textView.string = targetText
                }
                textView.breakUndoCoalescing()
            } else {
                textView.string = targetText
                textView.undoManager?.removeAllActions()
            }
            coordinator.rebuildLineOffsets(for: targetText as NSString)
            coordinator.syncViewportSizing(for: textView, scrollView: scrollView, wordWrap: wordWrap)

            if let req = unappliedCursor {
                coordinator.lastAppliedCursorNonce = req.nonce
                coordinator.applyCursorRequest(req, in: textView, textLength: newLen)
            } else {
                textView.selectedRanges = clamped.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : clamped
                let range = textView.selectedRange()
                DispatchQueue.main.async { [weak coordinator] in
                    coordinator?.updateCursorState(text: targetText as NSString, range: range)
                }
            }
            coordinator.isApplyingUpdate = false
        } else if let req = unappliedCursor, !textView.hasMarkedText() {
            coordinator.lastAppliedCursorNonce = req.nonce
            let ns = (textView.textStorage?.string as NSString?) ?? (textView.string as NSString)
            coordinator.isApplyingUpdate = true
            coordinator.applyCursorRequest(req, in: textView, textLength: ns.length)
            coordinator.isApplyingUpdate = false
        }

        if documentReplaced || styleChanged || diagsChanged || coordinator.lastAppliedHighlightRevision != highlightRevision {
            coordinator.lastAppliedHighlightRevision = highlightRevision
            coordinator.applySyntaxHighlightingAndDiagnostics(
                lineSlots: documentBox.highlightedLineSlots,
                diagnostics: diagnostics,
                palette: palette,
                density: density,
                resetFullDocumentBase: documentReplaced || styleChanged
            )
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopObservingScrollBounds()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OrbitCodeEditorTextViewBridge
        weak var scrollView: NSScrollView?
        weak var textView: OrbitCodeEditorTextView?
        weak var gutterView: OrbitCodeEditorGutterRulerView?

        var isApplyingUpdate = false
        var lastAppliedDocumentVersion: Int = -1
        var lastAppliedCursorNonce: UInt64 = 0
        var lastAppliedHighlightRevision: UInt64 = 0
        var lastFindBarRequestNonce: UInt64 = 0
        var lastFocusEditorNonce: UInt64 = 0
        var lastDiagnosticsSignature: [OrbitEditorDiagnostic] = []

        private var lastPalette: OrbitPalette? = nil
        private var lastFontSize: CGFloat = 0
        private var lastCodeFontFamily: String? = nil
        private var lastIsWritable: Bool? = nil
        private var lastWordWrap: Bool? = nil
        private var lastSyncedContentSize: NSSize = .zero
        private var lastTrackedTextLength: Int = 0
        private var pendingIncrementalEdit: (range: NSRange, replacement: String)? = nil
        private var lastHighlightedWindow: ClosedRange<Int>? = nil
        private var lastReportedVisibleLines: ClosedRange<Int>? = nil
        private var scrollHighlightTask: Task<Void, Never>? = nil
        private var scrollBoundsObserver: NSObjectProtocol?
        private var scrollFrameObserver: NSObjectProtocol?

        init(parent: OrbitCodeEditorTextViewBridge) {
            self.parent = parent
        }

        func observeScrollBoundsAndFrame(of scrollView: NSScrollView) {
            stopObservingScrollBounds()
            scrollBoundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleScrollBoundsDidChange()
                }
            }
            scrollFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let tv = self.textView, let sv = self.scrollView else { return }
                    self.syncViewportSizing(for: tv, scrollView: sv, wordWrap: self.parent.wordWrap)
                    self.gutterView?.needsDisplay = true
                }
            }
        }

        func stopObservingScrollBounds() {
            scrollHighlightTask?.cancel()
            scrollHighlightTask = nil
            if let observer = scrollBoundsObserver {
                NotificationCenter.default.removeObserver(observer)
                scrollBoundsObserver = nil
            }
            if let observer = scrollFrameObserver {
                NotificationCenter.default.removeObserver(observer)
                scrollFrameObserver = nil
            }
        }

        /// Guarantees `OrbitCodeEditorTextView` always covers at least `scrollView.contentSize`
        /// so clicking anywhere in the viewport (right of short lines or below EOF) works reliably.
        func syncViewportSizing(
            for textView: OrbitCodeEditorTextView,
            scrollView: NSScrollView,
            wordWrap: Bool
        ) {
            let contentSize = scrollView.contentSize
            guard contentSize.width > 0, contentSize.height > 0 else { return }
            if textView.minSize != contentSize {
                textView.minSize = contentSize
            }
            let sizeChanged = abs(lastSyncedContentSize.width - contentSize.width) > 0.5
                || abs(lastSyncedContentSize.height - contentSize.height) > 0.5
            if wordWrap {
                let targetWidth = max(120, contentSize.width)
                if abs(textView.frame.size.width - targetWidth) > 0.5 {
                    textView.frame.size.width = targetWidth
                }
                if textView.frame.size.height < contentSize.height {
                    textView.frame.size.height = contentSize.height
                }
                if let tc = textView.textContainer,
                   abs(tc.containerSize.width - targetWidth) > 0.5 {
                    tc.containerSize = NSSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
                    if sizeChanged {
                        if let tlm = textView.textLayoutManager {
                            tlm.ensureLayout(for: scrollView.documentVisibleRect)
                        } else if let lm = textView.layoutManager {
                            lm.ensureLayout(forBoundingRect: scrollView.documentVisibleRect, in: tc)
                        }
                    }
                }
            } else {
                if textView.frame.size.width < contentSize.width {
                    textView.frame.size.width = contentSize.width
                }
                if textView.frame.size.height < contentSize.height {
                    textView.frame.size.height = contentSize.height
                }
            }
            lastSyncedContentSize = contentSize
        }

        private func handleScrollBoundsDidChange() {
            gutterView?.needsDisplay = true
            guard let tv = textView, !tv.hasMarkedText() else { return }
            let visible = currentVisibleLineRange(for: tv)
            if lastReportedVisibleLines != visible {
                lastReportedVisibleLines = visible
                parent.onVisibleLinesChanged(visible)
            }

            guard tv.lineStartOffsets.count > OrbitCodeEditorLogic.largeFileLineThreshold else {
                return
            }
            if let existing = lastHighlightedWindow {
                let margin = 40
                let coveredTop = existing.lowerBound == 1 || visible.lowerBound >= existing.lowerBound + margin
                let coveredBottom = existing.upperBound >= tv.lineStartOffsets.count || visible.upperBound <= existing.upperBound - margin
                if coveredTop && coveredBottom {
                    return
                }
            }
            scrollHighlightTask?.cancel()
            scrollHighlightTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 40_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.applySyntaxHighlightingAndDiagnostics(
                    lineSlots: self.parent.documentBox.highlightedLineSlots,
                    diagnostics: self.parent.diagnostics,
                    palette: self.parent.palette,
                    density: self.parent.density,
                    resetFullDocumentBase: false
                )
            }
        }

        @discardableResult
        func applyStyleIfNeeded(
            to textView: OrbitCodeEditorTextView,
            scrollView: NSScrollView,
            gutter: OrbitCodeEditorGutterRulerView,
            palette: OrbitPalette,
            density: OrbitPlatformDensity,
            isWritable: Bool,
            wordWrap: Bool
        ) -> Bool {
            var changed = false
            let fontSize = density.codeFontSize
            let fontFamily = density.fontFamilies.codeFontFamily

            if lastPalette != palette {
                lastPalette = palette
                changed = true
                let bg = NSColor(palette.code)
                let fg = NSColor(palette.fgPrimary)
                scrollView.backgroundColor = bg
                textView.backgroundColor = bg
                textView.textColor = fg
                textView.insertionPointColor = fg
                textView.palette = palette
                gutter.palette = palette
                textView.needsDisplay = true
                gutter.needsDisplay = true
            }
            if abs(lastFontSize - fontSize) > 0.01 || lastCodeFontFamily != fontFamily {
                lastFontSize = fontSize
                lastCodeFontFamily = fontFamily
                changed = true
                let font = density.nsCodeFont(size: fontSize, weight: .regular, italic: false)
                textView.font = font
                gutter.codeFont = font
                gutter.needsDisplay = true
            }
            if lastIsWritable != isWritable {
                lastIsWritable = isWritable
                textView.isEditable = isWritable
                textView.needsDisplay = true
                gutter.needsDisplay = true
            }
            if lastWordWrap != wordWrap {
                lastWordWrap = wordWrap
                scrollView.hasHorizontalScroller = !wordWrap
                textView.isHorizontallyResizable = !wordWrap
                textView.autoresizingMask = [.width, .height]
                if let tc = textView.textContainer {
                    tc.widthTracksTextView = wordWrap
                    if wordWrap {
                        let width = max(120, scrollView.contentSize.width)
                        textView.frame.size.width = width
                        tc.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
                    } else {
                        tc.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                    }
                    if let tlm = textView.textLayoutManager {
                        tlm.ensureLayout(for: scrollView.documentVisibleRect)
                    } else if let lm = textView.layoutManager {
                        lm.ensureLayout(forBoundingRect: scrollView.documentVisibleRect, in: tc)
                    }
                }
                textView.needsDisplay = true
                gutter.needsDisplay = true
            }
            return changed
        }

        func rebuildLineOffsets(for ns: NSString) {
            let prevCount = parent.documentBox.lineStartOffsets.count
            let starts = OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
            if !isApplyingUpdate && starts.count != prevCount {
                parent.documentBox.hasPendingLineCountShift = true
            }
            lastTrackedTextLength = ns.length
            parent.documentBox.lineStartOffsets = starts
            textView?.lineStartOffsets = starts
            gutterView?.lineStartOffsets = starts
            gutterView?.updateRuleThicknessIfNeeded()
            gutterView?.needsDisplay = true
        }

        private func updateLineOffsetsIncrementally(for ns: NSString) {
            guard let tv = textView,
                  let edit = pendingIncrementalEdit,
                  !tv.lineStartOffsets.isEmpty,
                  edit.range.location + edit.range.length <= lastTrackedTextLength else {
                pendingIncrementalEdit = nil
                rebuildLineOffsets(for: ns)
                return
            }
            pendingIncrementalEdit = nil
            let rep = edit.replacement as NSString
            let expectedLen = lastTrackedTextLength - edit.range.length + rep.length
            guard expectedLen == ns.length else {
                rebuildLineOffsets(for: ns)
                return
            }
            let prevCount = parent.documentBox.lineStartOffsets.count
            let updated = OrbitCodeEditorLogic.updateLineStartOffsets(
                tv.lineStartOffsets,
                editedRange: edit.range,
                replacement: rep,
                newTextLength: ns.length
            )
            if updated.count != prevCount {
                parent.documentBox.hasPendingLineCountShift = true
            }
            lastTrackedTextLength = ns.length
            parent.documentBox.lineStartOffsets = updated
            tv.lineStartOffsets = updated
            gutterView?.lineStartOffsets = updated
            gutterView?.updateRuleThicknessIfNeeded()
            gutterView?.needsDisplay = true
        }

        func applyCursorRequest(_ req: OrbitCodeEditorCursorRequest, in textView: OrbitCodeEditorTextView, textLength: Int) {
            let safeStart = min(max(0, req.offset), textLength)
            let safeLen: Int
            if let end = req.endOffset {
                let clampedEnd = min(max(safeStart, end), textLength)
                safeLen = clampedEnd - safeStart
            } else {
                safeLen = 0
            }
            let targetRange = NSRange(location: safeStart, length: safeLen)
            textView.setSelectedRange(targetRange)

            if req.centerScroll, let sv = scrollView {
                if let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager {
                    let docStart = tcm.documentRange.location
                    if let startLoc = tcm.location(docStart, offsetBy: targetRange.location) {
                        let endLoc = tcm.location(startLoc, offsetBy: max(0, targetRange.length)) ?? startLoc
                        if let textRange = NSTextRange(location: startLoc, end: endLoc) {
                            tlm.ensureLayout(for: textRange)
                            var segRect = NSRect.null
                            tlm.enumerateTextSegments(in: textRange, type: .standard, options: [.rangeNotRequired]) { _, frame, _, _ in
                                segRect = segRect.isNull ? frame : segRect.union(frame)
                                return false
                            }
                            if !segRect.isNull && segRect.height > 0 {
                                let centerY = max(0, segRect.midY + textView.textContainerInset.height - sv.contentView.bounds.height * 0.35)
                                sv.contentView.scroll(to: NSPoint(x: 0, y: centerY))
                                sv.reflectScrolledClipView(sv.contentView)
                            } else {
                                textView.scrollRangeToVisible(targetRange)
                            }
                        } else {
                            textView.scrollRangeToVisible(targetRange)
                        }
                    } else {
                        textView.scrollRangeToVisible(targetRange)
                    }
                } else if let lm = textView.layoutManager, let tc = textView.textContainer {
                    // Bounded TextKit 1 fallback when TextKit 2 is unavailable.
                    let layoutStart = max(0, targetRange.location - 2_048)
                    let layoutEnd = min(textLength, targetRange.location + targetRange.length + 2_048)
                    if layoutEnd > layoutStart {
                        lm.ensureLayout(forCharacterRange: NSRange(location: layoutStart, length: layoutEnd - layoutStart))
                    }
                    let glyphRange = lm.glyphRange(forCharacterRange: targetRange, actualCharacterRange: nil)
                    var rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                    if rect.height <= 0 {
                        rect = lm.extraLineFragmentRect
                    }
                    let centerY = max(0, rect.midY + textView.textContainerInset.height - sv.contentView.bounds.height * 0.35)
                    sv.contentView.scroll(to: NSPoint(x: 0, y: centerY))
                    sv.reflectScrolledClipView(sv.contentView)
                } else {
                    textView.scrollRangeToVisible(targetRange)
                }
            } else {
                textView.scrollRangeToVisible(targetRange)
            }

            let visible = currentVisibleLineRange(for: textView)
            if lastReportedVisibleLines != visible {
                lastReportedVisibleLines = visible
                parent.onVisibleLinesChanged(visible)
            }

            let ns = (textView.textStorage?.string as NSString?) ?? (textView.string as NSString)
            DispatchQueue.main.async { [weak self] in
                self?.updateCursorState(text: ns, range: targetRange)
            }
        }

        func jumpToLine(_ line: Int) {
            guard let tv = textView else { return }
            let ns = (tv.textStorage?.string as NSString?) ?? (tv.string as NSString)
            let offset = OrbitCodeEditorLogic.utf16Offset(
                line: line,
                column: 1,
                lineStarts: tv.lineStartOffsets,
                textLength: ns.length
            )
            tv.setSelectedRange(NSRange(location: offset, length: 0))
            tv.scrollRangeToVisible(NSRange(location: offset, length: 0))
            updateCursorState(text: ns, range: NSRange(location: offset, length: 0))
        }

        private func currentVisibleLineRange(for tv: OrbitCodeEditorTextView) -> ClosedRange<Int> {
            let starts = tv.lineStartOffsets
            let totalLines = max(1, starts.count)
            guard let tc = tv.textContainer else {
                return 1...min(totalLines, 80)
            }
            let visibleRect = tv.visibleRect
            let insetY = tv.textContainerInset.height
            let rect = NSRect(
                x: 0,
                y: max(0, visibleRect.origin.y - insetY),
                width: max(1, tc.containerSize.width),
                height: max(120, visibleRect.height + insetY * 2)
            )
            // Query TextKit 2 FIRST — accessing `.layoutManager` silently downgrades TextKit 2 to TextKit 1!
            if let tlm = tv.textLayoutManager, let tcm = tlm.textContentManager {
                tlm.ensureLayout(for: rect)
                let startOff = tv.characterOffsetForVerticalPoint(rect.minY)
                let endOff = max(startOff, tv.characterOffsetForVerticalPoint(rect.maxY))
                let startLine = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: startOff, lineStarts: starts)
                let endLine = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: endOff, lineStarts: starts)
                return min(startLine, endLine)...max(startLine, min(totalLines, max(endLine + 2, startLine)))
            }
            guard let lm = tv.layoutManager else {
                return 1...min(totalLines, 80)
            }
            let glyphRange = lm.glyphRange(forBoundingRect: rect, in: tc)
            guard glyphRange.length > 0 else {
                return 1...min(totalLines, 80)
            }
            let charRange = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let startLine = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: charRange.location, lineStarts: starts)
            let endOffset = max(charRange.location, charRange.location + charRange.length - 1)
            let endLine = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: endOffset, lineStarts: starts)
            return min(startLine, endLine)...max(startLine, endLine)
        }

        func applySyntaxHighlightingAndDiagnostics(
            lineSlots: [FfiHighlightedLine?],
            diagnostics: [OrbitEditorDiagnostic],
            palette: OrbitPalette,
            density: OrbitPlatformDensity,
            resetFullDocumentBase: Bool = false
        ) {
            guard let tv = textView, !tv.hasMarkedText(), let storage = tv.textStorage else { return }
            let totalLen = storage.length
            guard totalLen > 0 else { return }

            let baseFont = density.nsCodeFont(size: density.codeFontSize, weight: .regular, italic: false)
            let boldFont = density.nsCodeFont(size: density.codeFontSize, weight: .semibold, italic: false)
            let italicFont = density.nsCodeFont(size: density.codeFontSize, weight: .regular, italic: true)
            let boldItalicFont = density.nsCodeFont(size: density.codeFontSize, weight: .semibold, italic: true)
            let defaultFg = NSColor(palette.fgPrimary)
            let errorUnderlineColor = NSColor(palette.danger)
            let warningUnderlineColor = NSColor(palette.warning)
            let starts = tv.lineStartOffsets
            let totalLines = max(1, starts.count)
            let isLargeFile = totalLines > OrbitCodeEditorLogic.largeFileLineThreshold

            let window: ClosedRange<Int>
            if isLargeFile {
                let visible = currentVisibleLineRange(for: tv)
                window = OrbitCodeEditorLogic.highlightLineWindow(
                    visibleLines: visible,
                    totalLineCount: totalLines,
                    overscan: OrbitCodeEditorLogic.highlightViewportOverscanLines
                )
            } else {
                window = 1...totalLines
            }

            let winStartOff = starts[min(max(0, window.lowerBound - 1), starts.count - 1)]
            let winEndOff: Int = (window.upperBound < starts.count)
                ? starts[window.upperBound]
                : totalLen
            let clampedWinStart = min(max(0, winStartOff), totalLen)
            let clampedWinLen = max(0, min(winEndOff, totalLen) - clampedWinStart)
            let windowRange = NSRange(location: clampedWinStart, length: clampedWinLen)

            let performStyleUpdate = {
                storage.beginEditing()
                if !isLargeFile || resetFullDocumentBase {
                    let fullRange = NSRange(location: 0, length: totalLen)
                    storage.setAttributes([.font: baseFont, .foregroundColor: defaultFg], range: fullRange)
                } else if windowRange.length > 0 {
                    storage.setAttributes([.font: baseFont, .foregroundColor: defaultFg], range: windowRange)
                }

                if !lineSlots.isEmpty {
                    let loLine = max(1, window.lowerBound)
                    let hiLine = min(min(totalLines, lineSlots.count), window.upperBound)
                    if loLine <= hiLine {
                        for lineNum in loLine...hiLine {
                            let lineIdx = lineNum - 1
                            guard lineIdx >= 0, lineIdx < starts.count, let hLine = lineSlots[lineIdx] else { continue }
                            var cursor = starts[lineIdx]
                            let lineLimit: Int = (lineIdx + 1 < starts.count)
                                ? max(cursor, starts[lineIdx + 1] - 1)
                                : totalLen
                            for token in hLine.tokens {
                                let tokLen = (token.text as NSString).length
                                guard tokLen > 0 else { continue }
                                if cursor >= totalLen || cursor >= lineLimit { break }
                                let clampedLen = min(tokLen, lineLimit - cursor)
                                guard clampedLen > 0 else { break }

                                let fg = NSColor.orbitTokenColor(token, isDark: palette.isDark, fallback: defaultFg)
                                let font: NSFont
                                if token.bold && token.italic {
                                    font = boldItalicFont
                                } else if token.bold {
                                    font = boldFont
                                } else if token.italic {
                                    font = italicFont
                                } else {
                                    font = baseFont
                                }
                                storage.addAttributes(
                                    [.foregroundColor: fg, .font: font],
                                    range: NSRange(location: cursor, length: clampedLen)
                                )
                                cursor += tokLen
                            }
                        }
                    }
                }

                if !diagnostics.isEmpty {
                    let ns = storage.string as NSString
                    for diag in diagnostics {
                        if isLargeFile && (diag.endLine < window.lowerBound || diag.line > window.upperBound) {
                            continue
                        }
                        let startOff = OrbitCodeEditorLogic.utf16Offset(
                            line: diag.line,
                            column: diag.col,
                            lineStarts: starts,
                            textLength: totalLen
                        )
                        var endOff = OrbitCodeEditorLogic.utf16Offset(
                            line: diag.endLine,
                            column: diag.endCol,
                            lineStarts: starts,
                            textLength: totalLen
                        )
                        if endOff <= startOff {
                            let ident = OrbitCodeEditorLogic.identifierRange(in: ns, around: startOff)
                            endOff = ident.length > 0 ? (ident.location + ident.length) : min(totalLen, startOff + 1)
                        }
                        let lo = min(max(0, startOff), totalLen)
                        let len = max(0, min(endOff - lo, totalLen - lo))
                        guard len > 0 else { continue }
                        let underlineColor = diag.isError ? errorUnderlineColor : warningUnderlineColor
                        storage.addAttributes(
                            [
                                .underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
                                .underlineColor: underlineColor,
                            ],
                            range: NSRange(location: lo, length: len)
                        )
                    }
                }

                storage.endEditing()
            }

            if let ropeStorage = tv.ropeContentStorage {
                ropeStorage.performEditingTransaction(performStyleUpdate)
                if lineSlots.isEmpty {
                    let directLang = OrbitDirectSyntaxLanguage.detect(
                        identifier: tv.languageIdentifier,
                        filePath: tv.filePath
                    )
                    if directLang != .plainText {
                        ropeStorage.syntaxLanguage = directLang
                        ropeStorage.palette = palette
                        ropeStorage.codeFont = baseFont
                        ropeStorage.highlightLinesDirectCABI(
                            in: max(0, window.lowerBound - 1)...max(0, window.upperBound - 1)
                        )
                    }
                }
            } else {
                performStyleUpdate()
            }
            lastHighlightedWindow = window
            tv.typingAttributes = [.font: baseFont, .foregroundColor: defaultFg]
        }

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            if !isApplyingUpdate, let replacementString {
                pendingIncrementalEdit = (range: affectedCharRange, replacement: replacementString)
            } else {
                pendingIncrementalEdit = nil
            }
            return true
        }

        func handleUnmarkText() {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            pendingIncrementalEdit = nil
            let current = tv.string
            if parent.documentBox.text != current {
                parent.documentBox.text = current
                rebuildLineOffsets(for: current as NSString)
                parent.onTextEdited()
            }
            updateCursorState(text: current as NSString, range: tv.selectedRange())
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            let current = tv.string
            parent.documentBox.text = current
            updateLineOffsetsIncrementally(for: current as NSString)
            if let sv = scrollView {
                syncViewportSizing(for: tv, scrollView: sv, wordWrap: parent.wordWrap)
            }
            parent.onTextEdited()
            updateCursorState(text: current as NSString, range: tv.selectedRange())
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            let ns = (tv.textStorage?.string as NSString?) ?? (tv.string as NSString)
            updateCursorState(text: ns, range: tv.selectedRange())
        }

        func updateCursorState(text: NSString, range: NSRange) {
            let clamped = min(max(0, range.location), text.length)
            let starts = textView?.lineStartOffsets ?? parent.documentBox.lineStartOffsets
            let loc = OrbitCodeEditorLogic.lineAndColumn(
                utf16Offset: clamped,
                lineStarts: starts,
                textLength: text.length
            )
            parent.cursorState.utf16Offset = clamped
            parent.cursorState.selectionLength = range.length
            if parent.cursorState.line != loc.line { parent.cursorState.line = loc.line }
            if parent.cursorState.column != loc.column { parent.cursorState.column = loc.column }
            if parent.cursorState.selectedCharCount != range.length {
                parent.cursorState.selectedCharCount = range.length
            }
            if textView?.activeLineNumber != loc.line {
                textView?.activeLineNumber = loc.line
                textView?.needsDisplay = true
            }
            if gutterView?.activeLine != loc.line {
                gutterView?.activeLine = loc.line
                gutterView?.needsDisplay = true
            }
            if let anchor = textView?.ghostAnchorOffset, anchor != clamped || range.length > 0 {
                parent.onCursorMovedAwayFromGhost()
            }
        }
    }
}
