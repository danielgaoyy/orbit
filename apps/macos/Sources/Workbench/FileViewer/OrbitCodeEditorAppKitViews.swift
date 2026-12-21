import AppKit
import Foundation
import Observation
import OrbitAppleLogic
import SwiftUI

// MARK: - Internal Document & Isolated Cursor State (Zero Keystroke SwiftUI Bloat)

@MainActor
final class OrbitCodeEditorDocumentBox {
    var activePath: String = ""
    var text: String = ""
    var lineStartOffsets: [Int] = [0]
    var syntaxHighlightGeneration: UInt64 = 0
    var preserveUndoOnNextReplace: Bool = false

    // Non-observable syntax highlight caches (prevents offscreen chunks from invalidating SwiftUI body).
    var highlightedLines: [FfiHighlightedLine] = []
    var highlightedByLineNumber: [Int: FfiHighlightedLine] = [:]
    var completedHighlightChunks: Set<Int> = []
    var inFlightHighlightChunks: Set<Int> = []

    // Non-observable Git gutter marker memoization keyed on `(hostId, cwd, path, diffRevision)`.
    var cachedGitMarkersKey: String = ""
    var cachedGitMarkersByLine: [Int: OrbitGutterGitMarker] = [:]
}

struct OrbitCodeEditorCursorRequest: Equatable {
    let nonce: UInt64
    let offset: Int
    let endOffset: Int?
    let centerScroll: Bool
}

@MainActor
@Observable
final class OrbitCodeEditorCursorState {
    var line: Int = 1
    var column: Int = 1
    var selectedCharCount: Int = 0
    @ObservationIgnored var utf16Offset: Int = 0
    @ObservationIgnored var selectionLength: Int = 0
}

// MARK: - Authentic AppKit NSRulerView Gutter (120Hz Line Numbers, Git Diff Bars, Clickable Diagnostic Dots)

@MainActor
final class OrbitCodeEditorGutterRulerView: NSRulerView {
    weak var editorTextView: OrbitCodeEditorTextView?
    var palette: OrbitPalette = .raycastObsidian
    var codeFont: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var activeLine: Int = 1
    var focusRange: ClosedRange<Int>? = nil
    var diagnosticsByLine: [Int: [OrbitEditorDiagnostic]] = [:]
    var gitMarkersByLine: [Int: OrbitGutterGitMarker] = [:]
    var lineStartOffsets: [Int] = [0]
    var onDiagnosticDotClicked: ((Int, [OrbitEditorDiagnostic]) -> Void)?
    var onLineClicked: ((Int) -> Void)?

    init(scrollView: NSScrollView, textView: OrbitCodeEditorTextView) {
        self.editorTextView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 46
        // macOS 14+ defaults `NSView.clipsToBounds` to `false`, and macOS 26/27 Tahoe's
        // `_NSRulerContentView` expands its backing `ContentLayer` across the full `NSScrollView`
        // width (and into negative Y above it). Clip strictly to `bounds` so gutter fills never
        // blanket the code editor `NSTextView`, editor header, or Inspector tab bar.
        self.clipsToBounds = true
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        self.clipsToBounds = true
    }

    func updateRuleThicknessIfNeeded() {
        let lineCount = max(1, lineStartOffsets.count)
        let digits = max(3, String(lineCount).count)
        let desired = CGFloat(22 + digits * 8)
        if abs(ruleThickness - desired) > 1.0 {
            ruleThickness = desired
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let tv = editorTextView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer else {
            super.mouseDown(with: event)
            return
        }
        let localPt = convert(event.locationInWindow, from: nil)
        let relativeY = localPt.y + tv.visibleRect.origin.y - tv.textContainerInset.height
        let glyphIdx = lm.glyphIndex(for: NSPoint(x: 0, y: max(0, relativeY)), in: tc)
        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        let clickedLine = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: charIdx, lineStarts: lineStartOffsets)
        if let diags = diagnosticsByLine[clickedLine], !diags.isEmpty {
            onDiagnosticDotClicked?(clickedLine, diags)
        } else {
            onLineClicked?(clickedLine)
        }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        // Strictly intersect `rect` with `bounds`: macOS 26/27 Tahoe passes an oversized dirty rect
        // covering the full `NSScrollView` width and negative Y above the ruler; filling raw `rect`
        // paints an opaque sheet over the entire code text and headers!
        let clippedRect = rect.intersection(bounds)
        guard !clippedRect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: bounds).addClip()

        let bg = NSColor(palette.code)
        bg.setFill()
        clippedRect.fill()

        let sep = NSColor(palette.hairline)
        sep.setFill()
        NSRect(x: bounds.maxX - 0.5, y: clippedRect.minY, width: 0.5, height: clippedRect.height).fill()

        guard let tv = editorTextView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer else { return }

        let visibleRect = tv.visibleRect
        let textInsetY = tv.textContainerInset.height
        let containerRect = NSRect(
            x: 0,
            y: max(0, visibleRect.origin.y - textInsetY),
            width: max(1, tc.containerSize.width),
            height: visibleRect.height + textInsetY * 2
        )

        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let activeNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        let normalColor = NSColor(palette.fgFaint)
        let activeColor = NSColor(palette.fgPrimary)
        let focusTintColor = NSColor(palette.accentSky).withAlphaComponent(0.16)
        let activeTintColor = NSColor(palette.subtleFill).withAlphaComponent(0.55)
        let addedBarColor = NSColor(palette.added)
        let modifiedBarColor = NSColor(palette.accentSky)
        let deletedBarColor = NSColor(palette.removed)
        let errorDotColor = NSColor(palette.danger)
        let warningDotColor = NSColor(palette.warning)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right

        let glyphRange = lm.glyphRange(forBoundingRect: containerRect, in: tc)
        var lastDrawnLine = 0

        let drawRow: (Int, NSRect) -> Void = { lineNum, lineRect in
            let yPos = lineRect.origin.y + textInsetY - visibleRect.origin.y
            let rowHeight = max(14, lineRect.height)

            if let focus = self.focusRange, focus.contains(lineNum) {
                focusTintColor.setFill()
                NSRect(x: 0, y: yPos, width: self.bounds.width - 0.5, height: rowHeight).fill()
            } else if lineNum == self.activeLine && tv.isEditable {
                activeTintColor.setFill()
                NSRect(x: 0, y: yPos, width: self.bounds.width - 0.5, height: rowHeight).fill()
            }

            if let marker = self.gitMarkersByLine[lineNum] {
                let barColor: NSColor
                switch marker {
                case .added:
                    barColor = addedBarColor
                case .modified:
                    barColor = modifiedBarColor
                case .deleted:
                    barColor = deletedBarColor
                }
                barColor.setFill()
                NSRect(x: self.bounds.width - 3, y: yPos + 1, width: 2, height: max(2, rowHeight - 2)).fill()
            }

            if let diags = self.diagnosticsByLine[lineNum], !diags.isEmpty {
                let hasError = diags.contains(where: \.isError)
                let dotColor = hasError ? errorDotColor : warningDotColor
                dotColor.setFill()
                let dotSize: CGFloat = 6
                let dotRect = NSRect(
                    x: 5,
                    y: yPos + (rowHeight - dotSize) * 0.5,
                    width: dotSize,
                    height: dotSize
                )
                NSBezierPath(ovalIn: dotRect).fill()
            }

            let isCur = lineNum == self.activeLine && tv.isEditable
            let attrs: [NSAttributedString.Key: Any] = [
                .font: isCur ? activeNumberFont : numberFont,
                .foregroundColor: isCur ? activeColor : normalColor,
                .paragraphStyle: paragraph,
            ]
            let label = "\(lineNum)" as NSString
            let textSize = label.size(withAttributes: attrs)
            let labelRect = NSRect(
                x: 10,
                y: yPos + (rowHeight - textSize.height) * 0.5,
                width: max(12, self.bounds.width - 18),
                height: textSize.height
            )
            label.draw(in: labelRect, withAttributes: attrs)
        }

        if glyphRange.length > 0 {
            lm.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, fragmentGlyphRange, _ in
                let charIdx = lm.characterIndexForGlyph(at: fragmentGlyphRange.location)
                let lineNum = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: charIdx, lineStarts: self.lineStartOffsets)
                if lineNum != lastDrawnLine {
                    lastDrawnLine = lineNum
                    drawRow(lineNum, lineRect)
                }
            }
        }

        let extraRect = lm.extraLineFragmentRect
        if extraRect.height > 0 {
            let extraLine = max(1, lineStartOffsets.count)
            if extraLine != lastDrawnLine {
                drawRow(extraLine, extraRect)
            }
        } else if lastDrawnLine == 0 {
            let defaultHeight = ceil(codeFont.ascender - codeFont.descender + codeFont.leading)
            drawRow(1, NSRect(x: 0, y: 0, width: bounds.width, height: max(16, defaultHeight)))
        }
    }
}

// MARK: - Interactive AppKit Code Editor NSTextView (Preserved Class Name for `OrbitMacNativeServices`)

@MainActor
final class OrbitCodeEditorTextView: NSTextView {
    var onSaveRequested: (() -> Void)?
    var onToggleEditRequested: (() -> Void)?
    var onInlineAiEditRequested: (() -> Void)?
    var onQuickFixRequested: ((Int, Int) -> Void)?
    var onGoToLineRequested: (() -> Void)?
    var onSymbolOutlineRequested: (() -> Void)?
    var onAcceptFimAll: (() -> Bool)?
    var onAcceptFimWord: (() -> Bool)?
    var onDismissFimOrPopover: (() -> Bool)?
    var onHoverRequested: ((Int, Int) -> Void)?
    var onDefinitionRequested: ((Int, Int) -> Void)?
    var onReferencesRequested: ((Int, Int) -> Void)?
    var onCompletionsRequested: ((Int, Int) -> Void)?
    var onRenameRequested: ((Int, Int) -> Void)?
    var onFormatRequested: (() -> Void)?
    var onUnmarkText: (() -> Void)?
    var onTypeThroughCandidate: ((String) -> Bool)?

    var palette: OrbitPalette = .raycastObsidian
    var languageIdentifier: String = ""
    var filePath: String = ""
    var activeLineNumber: Int = 1
    var focusLineRange: ClosedRange<Int>? = nil
    var lineStartOffsets: [Int] = [0]
    var ghostText: String? = nil {
        didSet {
            if oldValue != ghostText {
                needsDisplay = true
            }
        }
    }
    var ghostAnchorOffset: Int? = nil

    convenience init() {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = false
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        self.init(frame: .zero, textContainer: tc)
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        isRichText = false
        allowsUndo = true
        isSelectable = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        textContainerInset = NSSize(width: 10, height: 10)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func unmarkText() {
        super.unmarkText()
        onUnmarkText?()
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let tc = textContainer else { return }

        if let focus = focusLineRange {
            let totalLen = textStorage?.length ?? (string as NSString).length
            let startOff = OrbitCodeEditorLogic.utf16Offset(line: focus.lowerBound, column: 1, lineStarts: lineStartOffsets, textLength: totalLen)
            let endOff: Int = (focus.upperBound < lineStartOffsets.count)
                ? max(startOff, lineStartOffsets[focus.upperBound] - 1)
                : totalLen
            let safeRange = NSRange(location: min(startOff, totalLen), length: max(0, min(endOff, totalLen) - min(startOff, totalLen)))
            let glyphRange = lm.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
            var bandRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            if bandRect.height <= 0 {
                bandRect = lm.extraLineFragmentRect
            }
            if bandRect.height > 0 {
                let fillRect = NSRect(
                    x: rect.minX,
                    y: bandRect.minY + textContainerInset.height,
                    width: max(rect.width, bounds.width),
                    height: bandRect.height
                )
                let tint = NSColor(palette.accentSky).withAlphaComponent(palette.isDark ? 0.14 : 0.10)
                tint.setFill()
                fillRect.fill()
            }
        }

        if isEditable && selectedRange().length == 0 {
            let caretLineRect = lineRectForCaret(lm: lm, tc: tc)
            if caretLineRect.height > 0 {
                let fillRect = NSRect(
                    x: rect.minX,
                    y: caretLineRect.minY + textContainerInset.height,
                    width: max(rect.width, bounds.width),
                    height: caretLineRect.height
                )
                let tint = NSColor(palette.subtleFill).withAlphaComponent(palette.isDark ? 0.55 : 0.65)
                tint.setFill()
                fillRect.fill()
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawInlineGhostTextIfNeeded()
    }

    private func lineRectForCaret(lm: NSLayoutManager, tc: NSTextContainer) -> NSRect {
        let loc = selectedRange().location
        let len = textStorage?.length ?? 0
        if len == 0 {
            return lm.extraLineFragmentRect
        }
        if loc >= len {
            let extra = lm.extraLineFragmentRect
            if extra.height > 0 { return extra }
            let lastGlyph = lm.glyphIndexForCharacter(at: max(0, len - 1))
            return lm.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
        }
        let glyphIdx = lm.glyphIndexForCharacter(at: loc)
        if glyphIdx < lm.numberOfGlyphs {
            return lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        }
        return lm.extraLineFragmentRect
    }

    private func drawInlineGhostTextIfNeeded() {
        guard isEditable,
              let ghost = ghostText,
              !ghost.isEmpty,
              !hasMarkedText(),
              selectedRange().length == 0,
              let anchor = ghostAnchorOffset,
              selectedRange().location == anchor,
              let lm = layoutManager,
              let tc = textContainer else { return }

        let caretOrigin = caretDrawPoint(at: anchor, lm: lm, tc: tc)
        let baseFont = font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        let italicDescriptor = baseFont.fontDescriptor.withSymbolicTraits(.italic)
        let ghostFont = NSFont(descriptor: italicDescriptor, size: baseFont.pointSize) ?? baseFont
        let ghostColor = NSColor(palette.fgMuted).withAlphaComponent(0.68)

        let normalized = ghost.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let firstLine = lines.first ?? ""
        let extraCount = max(0, lines.count - 1)

        let displayString: String
        if extraCount > 0 {
            displayString = firstLine.isEmpty ? "↵ +\(extraCount) lines  ⇥" : "\(firstLine)  ↵ +\(extraCount)L ⇥"
        } else {
            displayString = firstLine
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: ghostFont,
            .foregroundColor: ghostColor,
        ]
        (displayString as NSString).draw(at: caretOrigin, withAttributes: attrs)
    }

    private func caretDrawPoint(at utf16Offset: Int, lm: NSLayoutManager, tc: NSTextContainer) -> NSPoint {
        let len = textStorage?.length ?? 0
        if len == 0 {
            return NSPoint(x: textContainerInset.width + tc.lineFragmentPadding, y: textContainerInset.height)
        }
        if utf16Offset >= len {
            let extra = lm.extraLineFragmentRect
            if extra.height > 0 {
                return NSPoint(
                    x: extra.minX + textContainerInset.width + tc.lineFragmentPadding,
                    y: extra.minY + textContainerInset.height
                )
            }
            let lastGlyph = lm.glyphIndexForCharacter(at: max(0, len - 1))
            let rect = lm.boundingRect(forGlyphRange: NSRange(location: lastGlyph, length: 1), in: tc)
            return NSPoint(x: rect.maxX + textContainerInset.width, y: rect.minY + textContainerInset.height)
        }
        let glyphIdx = lm.glyphIndexForCharacter(at: utf16Offset)
        if glyphIdx < lm.numberOfGlyphs {
            let rect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIdx, length: 1), in: tc)
            return NSPoint(x: rect.minX + textContainerInset.width, y: rect.minY + textContainerInset.height)
        }
        return NSPoint(x: textContainerInset.width + tc.lineFragmentPadding, y: textContainerInset.height)
    }

    override func mouseDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCmd = flags.contains(.command) && !flags.contains(.option) && !flags.contains(.control)
        let hasOpt = flags.contains(.option) && !flags.contains(.command) && !flags.contains(.control)

        if (hasCmd || hasOpt), let loc = lineAndColumn(forWindowPoint: event.locationInWindow) {
            if hasCmd {
                onDefinitionRequested?(loc.line, loc.column)
                return
            }
            if hasOpt {
                onHoverRequested?(loc.line, loc.column)
                return
            }
        }
        super.mouseDown(with: event)
    }

    private func lineAndColumn(forWindowPoint windowPoint: NSPoint) -> (line: Int, column: Int)? {
        guard let lm = layoutManager, let tc = textContainer else { return nil }
        let viewPt = convert(windowPoint, from: nil)
        let containerPt = NSPoint(
            x: max(0, viewPt.x - textContainerInset.width),
            y: max(0, viewPt.y - textContainerInset.height)
        )
        let glyphIdx = lm.glyphIndex(for: containerPt, in: tc)
        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        let totalLen = textStorage?.length ?? (string as NSString).length
        return OrbitCodeEditorLogic.lineAndColumn(utf16Offset: charIdx, lineStarts: lineStartOffsets, textLength: totalLen)
    }

    private func currentCaretLineAndColumn() -> (line: Int, column: Int) {
        let totalLen = textStorage?.length ?? (string as NSString).length
        return OrbitCodeEditorLogic.lineAndColumn(
            utf16Offset: selectedRange().location,
            lineStarts: lineStartOffsets,
            textLength: totalLen
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, !hasMarkedText() else {
            return super.performKeyEquivalent(with: event)
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let lowerChars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == .command, lowerChars == "s" {
            onSaveRequested?()
            return true
        }
        if flags == .command, lowerChars == "e" {
            onToggleEditRequested?()
            return true
        }
        if flags == [.command, .shift], lowerChars == "e" {
            onInlineAiEditRequested?()
            return true
        }
        if flags == .command, lowerChars == "i" {
            let loc = currentCaretLineAndColumn()
            onHoverRequested?(loc.line, loc.column)
            return true
        }
        if flags == .command, lowerChars == "." {
            let loc = currentCaretLineAndColumn()
            onQuickFixRequested?(loc.line, loc.column)
            return true
        }
        if flags == .command, lowerChars == "/" {
            if isEditable {
                performToggleLineComment()
            }
            return true
        }
        if flags == .control, lowerChars == "g" {
            onGoToLineRequested?()
            return true
        }
        if flags == [.command, .shift], lowerChars == "o" {
            onSymbolOutlineRequested?()
            return true
        }
        if flags == [.shift, .option], lowerChars == "f" {
            onFormatRequested?()
            return true
        }

        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let lowerChars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if !hasMarkedText() {
            // Keep Ctrl+Space, F12, and F2 strictly gated on `!hasMarkedText()` so CJK IME composition is never interrupted.
            if flags == .control, event.keyCode == 49 {
                let loc = currentCaretLineAndColumn()
                onCompletionsRequested?(loc.line, loc.column)
                return
            }
            if event.keyCode == 111 {
                let loc = currentCaretLineAndColumn()
                if flags.contains(.shift) {
                    onReferencesRequested?(loc.line, loc.column)
                } else {
                    onDefinitionRequested?(loc.line, loc.column)
                }
                return
            }
            if event.keyCode == 120 {
                let loc = currentCaretLineAndColumn()
                onRenameRequested?(loc.line, loc.column)
                return
            }

            if flags.contains(.command), !flags.contains(.shift), !flags.contains(.option), event.keyCode == 124 {
                if onAcceptFimWord?() == true {
                    return
                }
            }
            if flags.intersection([.command, .control, .option, .shift]).isEmpty {
                if event.keyCode == 48, onAcceptFimAll?() == true {
                    return
                }
                if event.keyCode == 53, onDismissFimOrPopover?() == true {
                    return
                }
            }

            if isEditable, flags == .option {
                if event.keyCode == 126 {
                    performMoveLines(direction: -1)
                    return
                }
                if event.keyCode == 125 {
                    performMoveLines(direction: 1)
                    return
                }
            }

            var consumedByFimTypeThrough = false
            if let typed = event.characters, typed.count == 1,
               flags.intersection([.command, .control, .option]).isEmpty,
               ghostText != nil {
                consumedByFimTypeThrough = onTypeThroughCandidate?(typed) ?? false
            }

            if isEditable {
                let noCmdCtrlOpt = flags.intersection([.command, .control, .option]).isEmpty
                if noCmdCtrlOpt && !flags.contains(.shift), (event.keyCode == 36 || event.keyCode == 76) {
                    if performAutoIndentReturn() {
                        return
                    }
                }
                if noCmdCtrlOpt && !flags.contains(.shift), event.keyCode == 51 {
                    if performSmartPairBackspace() {
                        return
                    }
                }
                if !consumedByFimTypeThrough, noCmdCtrlOpt, let typed = event.characters, typed.count == 1 {
                    if performSmartPairOrSkipOver(typed: typed) {
                        return
                    }
                }
            }

            if flags == .control, lowerChars == "g" {
                onGoToLineRequested?()
                return
            }
        }

        super.keyDown(with: event)
    }

    private func applyUndoableEdit(
        replacement: String,
        in range: NSRange,
        nextSelectedRange: NSRange
    ) -> Bool {
        guard let storage = textStorage else { return false }
        let safeLoc = min(max(0, range.location), storage.length)
        let safeLen = min(max(0, range.length), max(0, storage.length - safeLoc))
        let safeRange = NSRange(location: safeLoc, length: safeLen)
        guard shouldChangeText(in: safeRange, replacementString: replacement) else { return false }
        storage.beginEditing()
        storage.replaceCharacters(in: safeRange, with: replacement)
        storage.endEditing()
        didChangeText()
        let updatedLen = storage.length
        let selLoc = min(max(0, nextSelectedRange.location), updatedLen)
        let selLen = min(max(0, nextSelectedRange.length), max(0, updatedLen - selLoc))
        setSelectedRange(NSRange(location: selLoc, length: selLen))
        scrollRangeToVisible(NSRange(location: selLoc, length: selLen))
        return true
    }

    private func performAutoIndentReturn() -> Bool {
        let ns = (textStorage?.string as NSString?) ?? (string as NSString)
        let sel = selectedRange()
        let plan = OrbitCodeEditorEditingLogic.autoIndentInsertion(in: ns, at: sel.location)
        let nextCaret = sel.location + plan.cursorAdvance
        return applyUndoableEdit(
            replacement: plan.insertText,
            in: sel,
            nextSelectedRange: NSRange(location: nextCaret, length: 0)
        )
    }

    private func performSmartPairBackspace() -> Bool {
        let sel = selectedRange()
        guard sel.length == 0 else { return false }
        let ns = (textStorage?.string as NSString?) ?? (string as NSString)
        guard OrbitCodeEditorEditingLogic.isEmptyAutoClosePair(in: ns, at: sel.location) else {
            return false
        }
        return applyUndoableEdit(
            replacement: "",
            in: NSRange(location: sel.location - 1, length: 2),
            nextSelectedRange: NSRange(location: sel.location - 1, length: 0)
        )
    }

    private func performSmartPairOrSkipOver(typed: String) -> Bool {
        let sel = selectedRange()
        let ns = (textStorage?.string as NSString?) ?? (string as NSString)

        if sel.length == 0 && OrbitCodeEditorEditingLogic.shouldSkipClosingDelimiter(typed, in: ns, at: sel.location) {
            let nextLoc = min(sel.location + (typed as NSString).length, ns.length)
            setSelectedRange(NSRange(location: nextLoc, length: 0))
            return true
        }

        guard let closing = OrbitCodeEditorEditingLogic.closingPair(for: typed),
              OrbitCodeEditorEditingLogic.shouldAutoClose(opening: typed, in: ns, selectedRange: sel) else {
            return false
        }

        if sel.length > 0 {
            let selectedText = ns.substring(with: sel)
            let wrapped = "\(typed)\(selectedText)\(closing)"
            let nextSel = NSRange(location: sel.location + (typed as NSString).length, length: sel.length)
            return applyUndoableEdit(replacement: wrapped, in: sel, nextSelectedRange: nextSel)
        } else {
            let pair = "\(typed)\(closing)"
            let nextCaret = sel.location + (typed as NSString).length
            return applyUndoableEdit(
                replacement: pair,
                in: sel,
                nextSelectedRange: NSRange(location: nextCaret, length: 0)
            )
        }
    }

    private func performToggleLineComment() {
        let current = string
        let sel = selectedRange()
        guard let result = OrbitCodeEditorEditingLogic.toggleLineComment(
            in: current,
            selectedRange: sel,
            language: languageIdentifier,
            path: filePath
        ) else {
            return
        }
        let fullRange = NSRange(location: 0, length: (current as NSString).length)
        breakUndoCoalescing()
        _ = applyUndoableEdit(replacement: result.text, in: fullRange, nextSelectedRange: result.selectedRange)
        breakUndoCoalescing()
    }

    private func performMoveLines(direction: Int) {
        let current = string
        let sel = selectedRange()
        guard let result = OrbitCodeEditorEditingLogic.moveLines(
            in: current,
            selectedRange: sel,
            direction: direction
        ) else {
            return
        }
        let fullRange = NSRange(location: 0, length: (current as NSString).length)
        breakUndoCoalescing()
        _ = applyUndoableEdit(replacement: result.text, in: fullRange, nextSelectedRange: result.selectedRange)
        breakUndoCoalescing()
    }
}
