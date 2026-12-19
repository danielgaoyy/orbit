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
    var codeFont: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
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
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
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
        let bg = NSColor(palette.code)
        bg.setFill()
        rect.fill()

        let sep = NSColor(palette.hairline)
        sep.setFill()
        NSRect(x: bounds.maxX - 0.5, y: rect.minY, width: 0.5, height: rect.height).fill()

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
        let baseFont = font ?? .monospacedSystemFont(ofSize: 12.5, weight: .regular)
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

        if !hasMarkedText() {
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

            if let typed = event.characters, typed.count == 1,
               flags.intersection([.command, .control, .option]).isEmpty,
               ghostText != nil {
                _ = onTypeThroughCandidate?(typed)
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
                if noCmdCtrlOpt, let typed = event.characters, typed.count == 1 {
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
    let highlightedLines: [FfiHighlightedLine]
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
            lines: highlightedLines,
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
                lines: highlightedLines,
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
                Task { @MainActor [weak self] in
                    self?.handleScrollBoundsDidChange()
                }
            }
            scrollFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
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
                        textView.layoutManager?.ensureLayout(for: tc)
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
                    lines: self.parent.highlightedLines,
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
                    textView.layoutManager?.ensureLayout(for: tc)
                }
                textView.needsDisplay = true
                gutter.needsDisplay = true
            }
            return changed
        }

        func rebuildLineOffsets(for ns: NSString) {
            let starts = OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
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
            let updated = OrbitCodeEditorLogic.updateLineStartOffsets(
                tv.lineStartOffsets,
                editedRange: edit.range,
                replacement: rep,
                newTextLength: ns.length
            )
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

            if req.centerScroll, let lm = textView.layoutManager, let tc = textView.textContainer, let sv = scrollView {
                lm.ensureLayout(for: tc)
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
            guard let lm = tv.layoutManager, let tc = tv.textContainer else {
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
            lines: [FfiHighlightedLine],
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

            storage.beginEditing()
            if !isLargeFile || resetFullDocumentBase {
                let fullRange = NSRange(location: 0, length: totalLen)
                storage.setAttributes([.font: baseFont, .foregroundColor: defaultFg], range: fullRange)
            } else if windowRange.length > 0 {
                storage.setAttributes([.font: baseFont, .foregroundColor: defaultFg], range: windowRange)
            }

            if !lines.isEmpty {
                var startIdx = 0
                if isLargeFile && lines.count > 64 {
                    var lo = 0
                    var hi = lines.count - 1
                    while lo <= hi {
                        let mid = (lo + hi) >> 1
                        if Int(lines[mid].lineNumber) < window.lowerBound {
                            lo = mid + 1
                        } else {
                            hi = mid - 1
                        }
                    }
                    startIdx = min(lo, lines.count)
                }

                for idx in startIdx..<lines.count {
                    let hLine = lines[idx]
                    let lineNum = Int(hLine.lineNumber)
                    if isLargeFile && lineNum > window.upperBound {
                        break
                    }
                    let lineIdx = lineNum - 1
                    guard lineIdx >= 0, lineIdx < starts.count, window.contains(lineNum) else { continue }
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

                        let hex = OrbitSyntaxHighlightRenderer.resolveTokenHex(OrbitSyntaxToken(ffi: token), palette: palette)
                        let fg = hex.map { NSColor.orbitHex($0) } ?? defaultFg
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
