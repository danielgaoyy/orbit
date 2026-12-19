import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - AppKit NSTextView Composer (CJK IME-Safe, Directives, Inline Mentions, Paste Collapse, Drag-Drop)

@MainActor
final class OrbitMacComposerTextView: NSTextView {
    static let largePasteLineThreshold: Int = 60
    static let largePasteCharThreshold: Int = 4_800

    var sendOnEnter: Bool = true
    var minMeasuredHeight: CGFloat = OrbitMacComposerLogic.minEditorHeight
    var maxMeasuredHeight: CGFloat = OrbitMacComposerLogic.maxEditorHeight

    var onSubmitRequested: (() -> Void)?
    var onEnterAction: ((NSEvent.ModifierFlags) -> Bool)?
    var onNavigationKey: ((UInt16) -> Bool)?
    var onSpaceKey: ((NSRange) -> Bool)?
    var onCyclePermissionMode: (() -> Bool)?
    var onAtomicMentionEdit: ((Bool, NSRange) -> Bool)?
    var onBackspaceAtStart: (() -> Bool)?
    var onEscapeKey: (() -> Bool)?
    var onHistoryNavigate: ((Int) -> Bool)?
    var onFilesDropped: (([URL]) -> Void)?
    var onDragTargetedChanged: ((Bool) -> Void)?
    var onImagePasted: ((Data, String) -> Void)?
    var onTiffImagePasted: ((Data, String) -> Void)?
    var onLargeTextPasted: ((String) -> Bool)?
    var onMarkedTextStateChanged: ((Bool) -> Void)?
    var onMeasuredHeightChanged: ((CGFloat) -> Void)?
    var onFocusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChanged?(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onFocusChanged?(false)
        }
        return resigned
    }

    private var lastReportedHeight: CGFloat = OrbitMacComposerLogic.minEditorHeight
    private var lastAppliedFontSize: CGFloat = 0
    private var lastMeasuredUtf16Length: Int = 0
    private var lastMeasuredWidth: CGFloat = 0
    private var lastReportedMarkedTextState: Bool = false
    private var lastEditWasPureInsertion: Bool = false
    private var lastHighlightedText: String = ""
    private var lastHighlightedTargets: [OrbitInlineMentionTarget] = []

    convenience init() {
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        self.init(frame: .zero, textContainer: textContainer)
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticSpellingCorrectionEnabled = true
        drawsBackground = false
        textColor = .labelColor
        insertionPointColor = .labelColor
        textContainerInset = NSSize(width: OrbitMacComposerLogic.editorCaretClearancePadding, height: 4)
        textContainer?.lineFragmentPadding = 0
        minSize = NSSize(width: 0, height: OrbitMacComposerLogic.minEditorHeight)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        registerForDraggedTypes([.fileURL])
    }

    /// Updates `font` and `typingAttributes` strictly when `fontSize` actually changes (avoiding
    /// AppKit text-storage attribute churn and layout invalidation on every keystroke).
    /// Returns `true` when the font changed so callers can force a wrapped-height re-measure.
    @discardableResult
    func applyFontIfNeeded(_ fontSize: CGFloat) -> Bool {
        guard abs(fontSize - lastAppliedFontSize) > 0.01 else { return false }
        lastAppliedFontSize = fontSize
        lastEditWasPureInsertion = false
        lastHighlightedText = ""
        let resolvedFont = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        font = resolvedFont
        typingAttributes = [
            .font: resolvedFont,
            .foregroundColor: NSColor.labelColor,
        ]
        return true
    }

    func resetForProgrammaticReplacement() {
        lastEditWasPureInsertion = false
    }

    /// Synchronizes `minMeasuredHeight`, `maxMeasuredHeight`, and AppKit `minSize.height` with
    /// the current font-scaled Composer bounds so measurement capping never diverges from SwiftUI.
    @discardableResult
    func updateHeightBounds(minHeight: CGFloat, maxHeight: CGFloat) -> Bool {
        let safeMin = max(20, ceil(minHeight.isFinite ? minHeight : OrbitMacComposerLogic.minEditorHeight))
        let safeMax = max(safeMin, ceil(maxHeight.isFinite ? maxHeight : OrbitMacComposerLogic.maxEditorHeight))
        let changed = abs(minMeasuredHeight - safeMin) > 0.5 || abs(maxMeasuredHeight - safeMax) > 0.5
        if changed {
            minMeasuredHeight = safeMin
            maxMeasuredHeight = safeMax
            minSize = NSSize(width: 0, height: safeMin)
            lastEditWasPureInsertion = false
        }
        return changed
    }

    /// Checks whether the start of the active selection lies on the first **visual** (soft-wrapped)
    /// line of the editor so `↑` moves up through wrapped paragraphs instead of hijacking history.
    func isSelectionOnFirstVisualLine() -> Bool {
        let ns = string as NSString
        guard ns.length > 0 else { return true }
        let sel = selectedRange()
        let clampedStart = min(max(0, sel.location), ns.length)
        if clampedStart == 0 { return true }

        guard let lm = layoutManager, let tc = textContainer else {
            return !ns.substring(to: clampedStart).contains("\n")
        }
        lm.ensureLayout(for: tc)
        let glyphCount = lm.numberOfGlyphs
        guard glyphCount > 0 else { return true }

        let firstLineMinY = lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).minY
        if clampedStart >= ns.length {
            if lm.extraLineFragmentRect.height > 0 {
                return abs(lm.extraLineFragmentRect.minY - firstLineMinY) <= 0.5
            }
            let lastLineMinY = lm.lineFragmentRect(forGlyphAt: glyphCount - 1, effectiveRange: nil).minY
            return abs(lastLineMinY - firstLineMinY) <= 0.5
        }

        let charIdx: Int = {
            if sel.length == 0,
               selectionAffinity == .upstream,
               clampedStart > 0,
               ns.character(at: clampedStart - 1) != 10 {
                return clampedStart - 1
            }
            return clampedStart
        }()
        let glyphIdx = min(glyphCount - 1, max(0, lm.glyphIndexForCharacter(at: charIdx)))
        let caretLineMinY = lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil).minY
        return abs(caretLineMinY - firstLineMinY) <= 0.5
    }

    /// Checks whether the end of the active selection lies on the last **visual** (soft-wrapped)
    /// line of the editor so `↓` moves down through wrapped paragraphs before stepping forward in history.
    func isSelectionOnLastVisualLine() -> Bool {
        let ns = string as NSString
        guard ns.length > 0 else { return true }
        let sel = selectedRange()
        let clampedEnd = min(max(0, sel.location + sel.length), ns.length)
        if clampedEnd >= ns.length { return true }

        guard let lm = layoutManager, let tc = textContainer else {
            return !ns.substring(from: clampedEnd).contains("\n")
        }
        lm.ensureLayout(for: tc)
        let glyphCount = lm.numberOfGlyphs
        guard glyphCount > 0 else { return true }

        let lastLineMinY: CGFloat = lm.extraLineFragmentRect.height > 0
            ? lm.extraLineFragmentRect.minY
            : lm.lineFragmentRect(forGlyphAt: glyphCount - 1, effectiveRange: nil).minY

        let charIdx: Int = {
            if sel.length == 0,
               selectionAffinity == .upstream,
               clampedEnd > 0,
               ns.character(at: clampedEnd - 1) != 10 {
                return clampedEnd - 1
            }
            return clampedEnd
        }()
        let glyphIdx = min(glyphCount - 1, max(0, lm.glyphIndexForCharacter(at: charIdx)))
        let caretLineMinY = lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil).minY
        return abs(caretLineMinY - lastLineMinY) <= 0.5
    }

    /// Highlights bound `@mention` spans natively via `NSTextStorage` attributes without disturbing
    /// CJK IME composition or leaking accent tint into subsequent `typingAttributes`.
    func applyInlineMentionHighlighting(targets: [OrbitInlineMentionTarget]) {
        guard !hasMarkedText(), let storage = textStorage else { return }
        let current = string
        guard current != lastHighlightedText || targets != lastHighlightedTargets else { return }
        lastHighlightedText = current
        lastHighlightedTargets = targets

        let length = storage.length
        let resolvedPointSize = max(12, lastAppliedFontSize > 0 ? lastAppliedFontSize : 14)
        let baseFont = font ?? NSFont.systemFont(ofSize: resolvedPointSize, weight: .regular)
        let fullRange = NSRange(location: 0, length: length)
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: NSColor.labelColor,
        ]

        if length > 0 {
            let savedSelection = selectedRanges
            storage.beginEditing()
            storage.setAttributes(baseAttrs, range: fullRange)
            if !targets.isEmpty {
                let spans = OrbitMacComposerLogic.findInlineMentionSpans(in: current, mentions: targets)
                let highlightAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: baseFont.pointSize, weight: .medium),
                    .foregroundColor: NSColor.controlAccentColor,
                    .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.12),
                ]
                for span in spans {
                    guard span.start >= 0, span.end > span.start, span.end <= length else { continue }
                    storage.addAttributes(
                        highlightAttrs,
                        range: NSRange(location: span.start, length: span.end - span.start)
                    )
                }
            }
            storage.endEditing()
            selectedRanges = savedSelection
        }
        typingAttributes = baseAttrs
    }

    private func syncMarkedTextStateIfChanged() {
        let marked = hasMarkedText()
        guard marked != lastReportedMarkedTextState else { return }
        lastReportedMarkedTextState = marked
        onMarkedTextStateChanged?(marked)
    }

    /// Computes true wrapped text height using AppKit's `NSLayoutManager`, including soft word
    /// wrapping and trailing empty lines (`Shift+Enter`).
    func measureWrappedContentHeight(forAvailableWidth explicitWidth: CGFloat? = nil) -> CGFloat {
        guard let layoutManager, let textContainer else {
            return minMeasuredHeight
        }
        let targetWidth = explicitWidth ?? enclosingScrollView?.contentSize.width ?? bounds.width
        if targetWidth > 1 {
            let insetWidth = max(1, targetWidth - textContainerInset.width * 2)
            if abs(textContainer.containerSize.width - insetWidth) > 0.5 {
                textContainer.containerSize = NSSize(width: insetWidth, height: CGFloat.greatestFiniteMagnitude)
            }
        }
        layoutManager.ensureLayout(for: textContainer)
        let usedRect = layoutManager.usedRect(for: textContainer)
        let extraHeight = layoutManager.extraLineFragmentRect.height > 0
            ? layoutManager.extraLineFragmentRect.maxY
            : 0
        let lineHeight = font.map { layoutManager.defaultLineHeight(for: $0) } ?? 18
        let contentHeight = max(max(usedRect.maxY, extraHeight), lineHeight)
        return ceil(contentHeight + textContainerInset.height * 2)
    }

    struct HeightMeasurement {
        let rawHeight: CGFloat
        let clampedHeight: CGFloat
        let usedFastPath: Bool
    }

    @discardableResult
    func reportMeasuredHeightIfNeeded(
        forAvailableWidth explicitWidth: CGFloat? = nil,
        allowMaxHeightFastPath: Bool = false
    ) -> HeightMeasurement {
        let currentLength = textStorage?.length ?? 0
        let targetWidth = explicitWidth ?? enclosingScrollView?.contentSize.width ?? bounds.width
        let widthChanged = targetWidth > 1 && abs(targetWidth - lastMeasuredWidth) > 0.5
        let lengthDelta = currentLength - lastMeasuredUtf16Length

        // Fast path: once the editor has reached `maxMeasuredHeight`, pure incremental insertions
        // (`affectedCharRange.length == 0`, 1–4 UTF-16 units) can never shrink height below max —
        // skip O(L) `NSLayoutManager.ensureLayout`. Replacements, deletes, pastes, font changes,
        // programmatic session switches, and width changes always re-measure.
        if allowMaxHeightFastPath,
           !widthChanged,
           lastReportedHeight >= maxMeasuredHeight - 0.5,
           lengthDelta > 0,
           lengthDelta <= 4 {
            lastMeasuredUtf16Length = currentLength
            return HeightMeasurement(
                rawHeight: max(frame.height, maxMeasuredHeight),
                clampedHeight: lastReportedHeight,
                usedFastPath: true
            )
        }

        lastMeasuredUtf16Length = currentLength
        if targetWidth > 1 {
            lastMeasuredWidth = targetWidth
        }

        let rawHeight = measureWrappedContentHeight(forAvailableWidth: explicitWidth)
        let clamped: CGFloat = {
            guard rawHeight.isFinite, rawHeight > 0 else { return minMeasuredHeight }
            return min(maxMeasuredHeight, max(minMeasuredHeight, ceil(rawHeight)))
        }()
        if abs(clamped - lastReportedHeight) > 0.5 {
            lastReportedHeight = clamped
            DispatchQueue.main.async { [weak self] in
                self?.onMeasuredHeightChanged?(clamped)
            }
        }
        return HeightMeasurement(rawHeight: rawHeight, clampedHeight: clamped, usedFastPath: false)
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        let allowed = super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
        if allowed {
            lastEditWasPureInsertion = (affectedCharRange.length == 0)
        }
        return allowed
    }

    override func didChangeText() {
        let isPureInsertion = lastEditWasPureInsertion
        lastEditWasPureInsertion = false
        super.didChangeText()
        syncMarkedTextStateIfChanged()
        if !lastHighlightedTargets.isEmpty {
            applyInlineMentionHighlighting(targets: lastHighlightedTargets)
        }
        let measurement = reportMeasuredHeightIfNeeded(allowMaxHeightFastPath: isPureInsertion)
        if !measurement.usedFastPath,
           let composerScroll = enclosingScrollView as? OrbitMacComposerScrollView {
            composerScroll.syncAfterTextChange(
                targetHeight: measurement.clampedHeight,
                rawContentHeight: measurement.rawHeight,
                isEmpty: string.isEmpty
            )
        } else {
            scrollRangeToVisible(selectedRange())
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if replacementRange.length > 0 {
            lastEditWasPureInsertion = false
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        syncMarkedTextStateIfChanged()
        reportMeasuredHeightIfNeeded(allowMaxHeightFastPath: false)
    }

    override func unmarkText() {
        lastEditWasPureInsertion = false
        super.unmarkText()
        syncMarkedTextStateIfChanged()
        if !lastHighlightedTargets.isEmpty {
            applyInlineMentionHighlighting(targets: lastHighlightedTargets)
        }
        reportMeasuredHeightIfNeeded(allowMaxHeightFastPath: false)
    }

    override func keyDown(with event: NSEvent) {
        // Never intercept navigation, directives, or Return/Enter while a CJK/dead-key IME composition is active!
        if !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let hasPrimaryModifiers = !flags.intersection([.command, .option, .control]).isEmpty
            let hasNoModifiers = !hasPrimaryModifiers && !flags.contains(.shift)

            // 1. Shift+Tab cycles permission modes.
            if event.keyCode == 48 && flags.contains(.shift) && !hasPrimaryModifiers {
                if onCyclePermissionMode?() == true {
                    return
                }
            }

            // 2. Space tokenizes leading inline slash directives (`/btw `, `/goal `, `/plan `, `/orbit-advisor `).
            if event.keyCode == 49 && hasNoModifiers {
                let sel = selectedRange()
                if sel.length == 0, onSpaceKey?(sel) == true {
                    return
                }
            }

            // 3. Autocomplete popup navigation (Return, Tab, Esc, Up, Down).
            if hasNoModifiers {
                switch event.keyCode {
                case 36, 76, 48, 53, 125, 126:
                    if onNavigationKey?(event.keyCode) == true {
                        return
                    }
                default:
                    break
                }
            }

            // 4. Atomic `@mention` Backspace (51) / Forward Delete (117).
            if !hasPrimaryModifiers && (event.keyCode == 51 || event.keyCode == 117) {
                let isForwardDelete = (event.keyCode == 117)
                if onAtomicMentionEdit?(isForwardDelete, selectedRange()) == true {
                    return
                }
            }

            // 5. Backspace at column 0 clears active inline directive token chip.
            if !hasPrimaryModifiers && event.keyCode == 51 {
                let sel = selectedRange()
                if sel.location == 0 && sel.length == 0 {
                    if onBackspaceAtStart?() == true {
                        return
                    }
                }
            }

            // 6. Escape: cancel voice recording or trigger Esc-Esc double-tap interrupt (< 420ms).
            if event.keyCode == 53 && hasNoModifiers {
                if onEscapeKey?() == true {
                    return
                }
            }

            // 7. Up/Down prompt history recall strictly on the first/last **visual** wrapped line
            // so soft-wrapped paragraphs scroll & navigate line-by-line before stepping history.
            if hasNoModifiers && (event.keyCode == 126 || event.keyCode == 125) {
                if event.keyCode == 126 {
                    if isSelectionOnFirstVisualLine(), onHistoryNavigate?(-1) == true {
                        return
                    }
                } else {
                    if isSelectionOnLastVisualLine(), onHistoryNavigate?(1) == true {
                        return
                    }
                }
            }

            // 8. Enter / Alternate ⌘↵ (Queue <-> Steer override).
            let isReturnKey = event.keyCode == 36 || event.keyCode == 76
            if isReturnKey {
                if let onEnterAction {
                    if onEnterAction(flags) {
                        return
                    }
                } else {
                    let wantsNewline = flags.contains(.shift) || flags.contains(.option) || flags.contains(.control)
                    let wantsSubmit = sendOnEnter ? !wantsNewline : flags.contains(.command)
                    if wantsSubmit {
                        onSubmitRequested?()
                        return
                    }
                }
            }
        }
        super.keyDown(with: event)
        syncMarkedTextStateIfChanged()
    }

    static func makeClipboardImageFilename(ext: String = "png") -> String {
        let ts = Int(Date().timeIntervalSince1970)
        let uid = UUID().uuidString.prefix(6).lowercased()
        let cleanExt = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "clipboard-\(ts)-\(uid).\(cleanExt.isEmpty ? "png" : cleanExt)"
    }

    enum ClipboardPastePayload {
        case fileURLs([URL])
        case imageBytes(data: Data, filename: String, needsPngConversion: Bool)
    }

    private static let jpegPasteboardType = NSPasteboard.PasteboardType("public.jpeg")
    private static let webpPasteboardType = NSPasteboard.PasteboardType("org.webmproject.webp")
    private static let gifPasteboardType = NSPasteboard.PasteboardType("com.compuserve.gif")
    private static let heicPasteboardType = NSPasteboard.PasteboardType("public.heic")

    private static func hasRichTextAlongsideTiffOnly(in pb: NSPasteboard) -> Bool {
        let hasDirectEncodedImage = pb.availableType(from: [
            .png,
            jpegPasteboardType,
            webpPasteboardType,
            gifPasteboardType,
            heicPasteboardType,
            .fileURL,
        ]) != nil
        guard !hasDirectEncodedImage else { return false }
        guard pb.availableType(from: [.rtf, .rtfd]) != nil else { return false }
        let plain = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !plain.isEmpty
    }

    /// Fast O(1) pasteboard capability check for `validateUserInterfaceItem(_:)` so macOS enables
    /// `Edit → Paste` (`⌘V`) when the clipboard holds an image or file URL even though
    /// `OrbitMacComposerTextView` sets `isRichText = false` and `importsGraphics = false`.
    static func canPasteImageOrFiles(from pb: NSPasteboard = .general) -> Bool {
        let supportedTypes: [NSPasteboard.PasteboardType] = [
            .png,
            jpegPasteboardType,
            webpPasteboardType,
            gifPasteboardType,
            heicPasteboardType,
            .tiff,
            .fileURL,
        ]
        if pb.availableType(from: supportedTypes) != nil {
            return true
        }
        return pb.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    /// Extracts file URLs or raw clipboard image bytes across all common macOS clipboard formats
    /// (Finder file copies, macOS screenshots, Chrome/Safari/WeChat/Lark/Preview/CleanShot copies).
    static func inspectClipboardImageOrFiles(from pb: NSPasteboard = .general) -> ClipboardPastePayload? {
        // 1. Check real local file URLs first so Finder `⌘C` on an image/file attaches the actual
        //    full-resolution file instead of Finder's low-res `.tiff` icon representation.
        if let urls = pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            let existing = urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
            if !existing.isEmpty {
                return .fileURLs(existing)
            }
        }

        // 2. Direct encoded image bytes (PNG, JPEG, WebP, GIF, HEIC).
        if let png = pb.data(forType: .png), !png.isEmpty {
            return .imageBytes(data: png, filename: makeClipboardImageFilename(ext: "png"), needsPngConversion: false)
        }
        if let jpeg = pb.data(forType: jpegPasteboardType), !jpeg.isEmpty {
            return .imageBytes(data: jpeg, filename: makeClipboardImageFilename(ext: "jpg"), needsPngConversion: false)
        }
        if let webp = pb.data(forType: webpPasteboardType), !webp.isEmpty {
            return .imageBytes(data: webp, filename: makeClipboardImageFilename(ext: "webp"), needsPngConversion: false)
        }
        if let gif = pb.data(forType: gifPasteboardType), !gif.isEmpty {
            return .imageBytes(data: gif, filename: makeClipboardImageFilename(ext: "gif"), needsPngConversion: false)
        }
        if let heic = pb.data(forType: heicPasteboardType), !heic.isEmpty {
            return .imageBytes(data: heic, filename: makeClipboardImageFilename(ext: "png"), needsPngConversion: true)
        }

        // Spreadsheet/document apps (Numbers, Excel, Pages, Keynote) sometimes attach a `.tiff`
        // snapshot alongside `.rtf` + plain text when copying styled text/cells. Preserve plain-text
        // paste in that case unless an explicit image format or file URL was copied.
        if hasRichTextAlongsideTiffOnly(in: pb) {
            return nil
        }

        if let tiff = pb.data(forType: .tiff), !tiff.isEmpty {
            return .imageBytes(data: tiff, filename: makeClipboardImageFilename(ext: "png"), needsPngConversion: true)
        }

        // 3. Promised / generic `NSImage` fallback (Preview, Photos, web drag-copy, etc.).
        if let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation, !tiff.isEmpty {
            return .imageBytes(data: tiff, filename: makeClipboardImageFilename(ext: "png"), needsPngConversion: true)
        }
        return nil
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSText.paste(_:))
            || item.action == #selector(NSTextView.pasteAsPlainText(_:)) {
            if (onImagePasted != nil || onTiffImagePasted != nil || onFilesDropped != nil),
               Self.canPasteImageOrFiles(from: .general) {
                return true
            }
        }
        return super.validateUserInterfaceItem(item)
    }

    private func handleClipboardImageOrFilePaste(from pb: NSPasteboard) -> Bool {
        guard let payload = Self.inspectClipboardImageOrFiles(from: pb) else {
            return false
        }
        switch payload {
        case let .fileURLs(urls):
            if let onFilesDropped {
                onFilesDropped(urls)
                return true
            }
        case let .imageBytes(data, filename, needsPngConversion):
            if needsPngConversion, let onTiffImagePasted {
                onTiffImagePasted(data, filename)
                return true
            }
            if !needsPngConversion, let onImagePasted {
                onImagePasted(data, filename)
                return true
            }
        }
        return false
    }

    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        if handleClipboardImageOrFilePaste(from: pb) {
            return
        }
        // Collapse giant text pastes (>= 60 lines or >= 4800 chars) into an inspectable paste chip.
        if let onLargeTextPasted,
           let pastedString = pb.string(forType: .string),
           Self.shouldCollapseLargePaste(pastedString),
           onLargeTextPasted(pastedString) {
            return
        }
        // Always paste plain text so web/IDE styling never pollutes the coding prompt.
        super.pasteAsPlainText(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        let pb = NSPasteboard.general
        if handleClipboardImageOrFilePaste(from: pb) {
            return
        }
        super.pasteAsPlainText(sender)
    }

    static func shouldCollapseLargePaste(_ text: String) -> Bool {
        if text.count >= largePasteCharThreshold {
            return true
        }
        var lineCount = 1
        for scalar in text.unicodeScalars where scalar == "\n" {
            lineCount += 1
            if lineCount >= largePasteLineThreshold {
                return true
            }
        }
        return false
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if onFilesDropped != nil,
           sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
            onDragTargetedChanged?(true)
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDragTargetedChanged?(false)
        super.draggingExited(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        onDragTargetedChanged?(false)
        super.concludeDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDragTargetedChanged?(false)
        if let onFilesDropped,
           let urls = sender.draggingPasteboard.readObjects(
               forClasses: [NSURL.self],
               options: [.urlReadingFileURLsOnly: true]
           ) as? [URL], !urls.isEmpty {
            onFilesDropped(urls)
            return true
        }
        return super.performDragOperation(sender)
    }
}

/// Shared Composer `NSScrollView` used across Main OmniComposer, Subagent/Peer MiniComposer,
/// and Side-Question Composer. Eliminates history-recall and resize scroll anomalies by:
/// 1. Disabling automatic AppKit safe-area content-inset drift (`automaticallyAdjustsContentInsets = false`).
/// 2. Reconciling `documentView.frame.height` and clamping `contentView.bounds.origin.y` whenever
///    **either** width OR height changes (preventing phantom scroll space after shrinking from a long prompt).
/// 3. Deferring `scrollRangeToVisible` until SwiftUI finishes applying a pending height resize so
///    recalling a multi-line prompt from a 1-line box never flashes to the bottom of a 33pt slit first.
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

        // Height resize is pending on SwiftUI's next frame:
        // - If content fits without scrolling (or is cleared), reset origin to 0 immediately so
        //   shrinking from a scrolled long prompt never flashes a stale bottom offset.
        // - If content overflows and needs scrolling, defer `scrollRangeToVisible` until `layout()`
        //   receives the resized viewport height so it never yanks clipView inside a 1-line slit.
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

private struct OrbitComposerCursorRequest: Equatable {
    let nonce: UInt64
    let offset: Int
}

private struct OrbitMacComposerTextViewBridge: NSViewRepresentable {
    @Binding var text: String
    @Binding var hasMarkedText: Bool
    let cursorRequest: OrbitComposerCursorRequest?
    @Binding var measuredHeight: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let fontSize: CGFloat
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
        _ = textView.applyFontIfNeeded(fontSize)
        coordinator.lastAppliedSendOnEnter = sendOnEnter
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
        let fontChanged = textView.applyFontIfNeeded(fontSize)

        // Fast-path skip O(L) `textView.string` bridge when `text` matches what the coordinator
        // already echoed from `textDidChange` or `unmarkText` (standard 120Hz typing path).
        let storageLength = textView.textStorage?.length ?? 0
        let matchesLastSynced = (text == coordinator.lastSyncedText && storageLength == text.utf16.count)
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
                if !isFocused {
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
        var lastSyncedText: String = ""
        var wasMarkedTextActive: Bool = false
        var isApplyingUpdate: Bool = false

        init(parent: OrbitMacComposerTextViewBridge) {
            self.parent = parent
        }

        func handleMarkedTextChanged(_ marked: Bool) {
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

// MARK: - Preview Support Models

private struct OrbitComposerPendingClipboardUpload: Identifiable, Equatable {
    let id: String
    let displayName: String
    let localPreviewImage: NSImage?

    static func == (lhs: OrbitComposerPendingClipboardUpload, rhs: OrbitComposerPendingClipboardUpload) -> Bool {
        lhs.id == rhs.id && lhs.displayName == rhs.displayName
    }
}

private struct OrbitComposerTextPreviewTarget: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let content: String
}

// MARK: - Bounded Image Thumbnail Cache (`NSCache` + Off-Main-Thread ImageIO Downsampling)

final class OrbitMacComposerThumbnailCache: @unchecked Sendable {
    static let shared = OrbitMacComposerThumbnailCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()

    func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString)
    }

    static func downsampleThumbnail(from data: Data, maxPixelSize: CGFloat = 96) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(data: data)
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width / 2, height: cgImage.height / 2))
    }

    static func downsampleThumbnail(fromFileURL url: URL, maxPixelSize: CGFloat = 96) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(contentsOf: url)
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width / 2, height: cgImage.height / 2))
    }
}

// MARK: - Raycast-Inspired Floating Liquid Glass OmniComposer Bar (Zero External Bottom Footer!)

struct OrbitMacComposerBarView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let focusNonce: Int

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasActiveMarkedText: Bool = false
    @State private var isEditorFocused: Bool = false
    @State private var cursorRequest: OrbitComposerCursorRequest?
    @State private var measuredEditorHeight: CGFloat = OrbitMacComposerLogic.minEditorHeight
    @State private var autocompleteState = OrbitMacComposerAutocompleteState()
    @State private var voiceController = OrbitMacVoiceDictationController()
    @State private var localFocusNonce: Int = 0
    @State private var isDropTargeted: Bool = false
    @State private var historyCursor: Int? = nil
    @State private var savedDraftBeforeHistory: String? = nil
    @State private var lastEscapeTapUptime: TimeInterval = 0
    @State private var pendingClipboardUploads: [OrbitComposerPendingClipboardUpload] = []

    var body: some View {
        let activeAgent = store.activeAgent
        let activeScope = store.activeScope
        let isForegroundRunning = activeAgent?.isForegroundRunning ?? store.activeAgentBusy
        let isAwaitingPermission = store.composer.isAwaitingDecision
        let isTurnBusy = isForegroundRunning || isAwaitingPermission
        let isSubmitting = store.isComposerSubmitting
        let isPersonalAgentSession = store.isActiveSessionPersonalRouter
        let activeDirective = store.activeComposerSlashDirective
        let directivePresentation = activeDirective.map { OrbitMacComposerLogic.directiveChipPresentation(for: $0) }
        let activeTurnBehavior: OrbitActiveTurnSendBehavior =
            isPersonalAgentSession
                ? .queue
                : (store.composer.effectiveDeliveryMode == .steer ? .steer : .queue)

        let richAttachments = store.activeRichAttachments
        let inlineMentionRecords = decodeInlineMentions(from: store.composer.inlineMentionsJson)
        let inlineMentionTargets = inlineMentionRecords.map(\.mentionTarget)

        let isTextBlank = store.composer.text.allSatisfy(\.isWhitespace)
        let allowsEmptyDirective = directivePresentation?.allowsEmptySubmission ?? false
        let hasPayload = !isTextBlank
            || !richAttachments.isEmpty
            || allowsEmptyDirective

        let editorHeightBounds = OrbitMacComposerLogic.scaledEditorHeightBounds(
            forReadingFontSize: preferences.density.readingFontSize
        )
        let fontScale = max(0.85, min(1.35, preferences.density.readingFontSize / 14.0))
        let editorHeight = OrbitMacComposerLogic.clampedEditorHeight(
            measuredHeight: store.composer.text.isEmpty && !hasActiveMarkedText
                ? editorHeightBounds.min
                : measuredEditorHeight,
            fontScale: fontScale
        )
        let placeholderText = OrbitMacComposerLogic.resolveDynamicPlaceholder(
            slashDirectiveRaw: activeDirective?.rawValue,
            isPersonalAgentSession: isPersonalAgentSession,
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            activeTurnSendBehavior: activeTurnBehavior,
            hasCurrentAgent: activeAgent != nil,
            isDraft: store.isDraftNewSession,
            sendOnEnter: preferences.sendOnEnter
        )
        let actionState = OrbitMacComposerLogic.resolveActionButtonState(
            hasPayload: hasPayload,
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            isPersonalAgentSession: isPersonalAgentSession,
            isSubmitting: isSubmitting,
            activeTurnSendBehavior: activeTurnBehavior,
            sendOnEnter: preferences.sendOnEnter,
            voiceEnabled: true,
            voiceRecording: voiceController.isRecording,
            voiceTranscribing: voiceController.isTranscribing
        )

        let activeMode = store.effectiveComposerMode
        let effectiveProvider = activeAgent?.provider ?? store.draftProvider
        let queuedPrompts = activeAgent?.queuedPrompts ?? []
        let activeStageStore = store.activeStageStore
        let hasDockGoalRun: Bool = {
            guard !store.isDraftNewSession, let scope = activeScope else { return false }
            return store.dockGoalForSession(hostId: scope.hostId, agentId: scope.agentId) != nil
        }()
        let hasContextTrayContent = !richAttachments.isEmpty
            || !pendingClipboardUploads.isEmpty
            || !inlineMentionRecords.isEmpty
        let shelfVisibilitySignature = "\(store.isDraftNewSession)|\(activeStageStore != nil)|\(hasDockGoalRun)|\(!queuedPrompts.isEmpty)|\(voiceController.isRecording)"

        VStack(alignment: .leading, spacing: 8) {
            // MARK: Top Shelves Above Floating Liquid Glass Composer Pill (740pt Column)

            if store.isDraftNewSession {
                OrbitMacComposerHeroHeaderView(store: store, preferences: preferences)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if !store.isDraftNewSession, let stageStore = activeStageStore {
                OrbitMacComposerPlanShelfView(
                    store: store,
                    preferences: preferences,
                    stageStore: stageStore
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if !store.isDraftNewSession, let scope = activeScope, hasDockGoalRun {
                OrbitMacComposerGoalShelfView(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    agentId: scope.agentId
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if !store.isDraftNewSession, let scope = activeScope, !queuedPrompts.isEmpty {
                OrbitMacComposerQueueStripView(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    queuedPrompts: queuedPrompts
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // Isolated autocomplete strip: pre-indexed slash/mention search + debounced Rust ranking
            // & symbol search; arrow-key selection updates ONLY `autocompleteState.selectedIndex`.
            OrbitMacComposerAutocompleteStrip(
                store: store,
                state: autocompleteState,
                preferences: preferences,
                onSelect: { item, token in
                    acceptCompletion(item, replacing: token)
                }
            )

            // MARK: Floating Liquid Glass Composer Pill (Zero External Footer Bar!)

            VStack(alignment: .leading, spacing: 0) {
                if hasContextTrayContent {
                    OrbitMacComposerContextTrayView(
                        store: store,
                        richAttachments: richAttachments,
                        pendingClipboardUploads: pendingClipboardUploads,
                        inlineMentions: inlineMentionRecords,
                        onRemoveRichAttachment: { id in
                            store.removeRichAttachment(id: id)
                        },
                        onRetryRichAttachment: { id in
                            store.retryFailedRichAttachment(id: id)
                        },
                        onRemoveInlineMention: { token in
                            removeInlineMention(token: token)
                        }
                    )
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                }

                // Inline Directive Chip + Native CJK-IME-Safe NSTextView Input Area
                HStack(alignment: .top, spacing: 6) {
                    if let presentation = directivePresentation {
                        OrbitMacDirectiveTokenChip(
                            presentation: presentation,
                            onFocus: {
                                localFocusNonce &+= 1
                            },
                            onClear: {
                                clearActiveDirective()
                            }
                        )
                        .padding(.top, 3)
                    }

                    ZStack(alignment: .topLeading) {
                        if store.composer.text.isEmpty && !hasActiveMarkedText {
                            Text(placeholderText)
                                .font(.system(size: preferences.density.readingFontSize, weight: .regular))
                                .foregroundStyle(Color(nsColor: .placeholderTextColor))
                                .padding(.leading, OrbitMacComposerLogic.editorCaretClearancePadding)
                                .padding(.top, 4)
                                .lineLimit(1)
                                .allowsHitTesting(false)
                        }

                        OrbitMacComposerTextViewBridge(
                            text: Binding(
                                get: { store.composer.text },
                                set: { store.composer.text = $0 }
                            ),
                            hasMarkedText: $hasActiveMarkedText,
                            cursorRequest: cursorRequest,
                            measuredHeight: $measuredEditorHeight,
                            minHeight: editorHeightBounds.min,
                            maxHeight: editorHeightBounds.max,
                            fontSize: preferences.density.readingFontSize,
                            sendOnEnter: preferences.sendOnEnter,
                            focusNonce: focusNonce &+ localFocusNonce,
                            inlineMentionTargets: inlineMentionTargets,
                            onTextEdited: {
                                historyCursor = nil
                                savedDraftBeforeHistory = nil
                                autocompleteState.clearDismissal()
                                pruneOrphanedInlineMentions(in: store.composer.text)
                                store.scheduleComposerDraftPersist()
                            },
                            onClearDismissal: {
                                autocompleteState.clearDismissal()
                            },
                            onActiveTokenChanged: { nextToken in
                                handleActiveTokenChanged(nextToken)
                            },
                            onEnterAction: { flags in
                                handleEnterKey(
                                    flags: flags,
                                    isTurnBusy: isTurnBusy,
                                    activeTurnBehavior: activeTurnBehavior,
                                    isAwaitingPermission: isAwaitingPermission
                                )
                            },
                            onNavigationKey: handleAutocompleteNavigationKey,
                            onSpaceKey: handleSpaceTokenizeDirective,
                            onCyclePermissionMode: handleCyclePermissionMode,
                            onAtomicMentionEdit: handleAtomicMentionEdit,
                            onBackspaceAtStart: handleBackspaceAtStart,
                            onEscapeKey: handleEscapeKey,
                            onHistoryNavigate: handleHistoryNavigate,
                            onDropFiles: { urls in
                                handleFilesDropped(urls)
                            },
                            onDragTargetedChanged: { targeted in
                                if isDropTargeted != targeted {
                                    isDropTargeted = targeted
                                }
                            },
                            onPasteImage: { data, filename in
                                let pendingId = enqueuePendingClipboardUpload(data: data, filename: filename)
                                store.stageClipboardImageAttachment(pngData: data, filename: filename) { _ in
                                    clearPendingClipboardUpload(id: pendingId)
                                }
                            },
                            onPasteTiffImage: { tiffData, filename in
                                let pendingId = enqueuePendingClipboardUpload(data: tiffData, filename: filename)
                                store.stageClipboardTiffImageAttachment(tiffData: tiffData, filename: filename) { _ in
                                    clearPendingClipboardUpload(id: pendingId)
                                }
                            },
                            onLargeTextPasted: { largeText in
                                store.addLargePasteChip(content: largeText)
                                return true
                            },
                            onFocusChanged: { focused in
                                if isEditorFocused != focused {
                                    isEditorFocused = focused
                                }
                            }
                        )
                        .frame(height: editorHeight)
                    }
                }
                .padding(
                    .horizontal,
                    OrbitMacComposerLogic.editorHorizontalPadding - OrbitMacComposerLogic.editorCaretClearancePadding
                )
                .padding(.top, OrbitMacComposerLogic.editorTopPadding)
                .padding(.bottom, OrbitMacComposerLogic.editorBottomPadding)

                // Live Native Voice Recording Strip (shown strictly while capturing microphone audio)
                if voiceController.isRecording {
                    OrbitMacVoiceRecordingStripView(
                        audioLevel: voiceController.audioLevel,
                        elapsedMs: voiceController.elapsedMs,
                        partialTranscript: voiceController.partialTranscript,
                        onCancel: {
                            voiceController.cancelRecording()
                        }
                    )
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // Composer Bottom Toolbar (Left: [+] + Model Picker | Right: Permissions/PA + Voice + 6-State Action Circle)
                // Strictly NO Queue/Steer toggle buttons and NO external bottom footer strip!
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Menu {
                            Section {
                                Button {
                                    pickFilesFromDisk()
                                } label: {
                                    Label(OrbitL10n.tr("Attach File…"), systemImage: "paperclip")
                                }
                                Button {
                                    insertTriggerPrefix("@")
                                } label: {
                                    Label(OrbitL10n.tr("Mention File or Agent (@)"), systemImage: "at")
                                }
                                Button {
                                    insertTriggerPrefix("/")
                                } label: {
                                    Label(OrbitL10n.tr("Commands (/)"), systemImage: "command")
                                }
                            }
                            Section {
                                Button {
                                    attachClipboardImageFromMenu()
                                } label: {
                                    Label(OrbitL10n.tr("Paste Clipboard Image"), systemImage: "photo.on.rectangle")
                                }
                                Button {
                                    attachLatestScreenshot()
                                } label: {
                                    Label(OrbitL10n.tr("Attach Latest Screenshot"), systemImage: "camera.viewfinder")
                                }
                                Button {
                                    attachActiveWindowsContext()
                                } label: {
                                    Label(OrbitL10n.tr("Attach Active Windows Context"), systemImage: "macwindow.on.rectangle")
                                }
                            }
                        } label: {
                            OrbitMacComposerAttachIconLabel()
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(OrbitL10n.tr("Attach Context (Files, Screenshot, Active Windows)"))

                        // Unified Two-Level Cascading Model + Thinking Effort + Profiles Picker
                        OrbitMacUnifiedModelEffortButton(
                            store: store,
                            preferences: preferences,
                            profiles: mappedDraftProfiles,
                            selectedProfileId: store.composerParity.draftProfileId,
                            onSelectProfile: { option in
                                store.selectComposerProfile(option.id)
                            }
                        )
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if isPersonalAgentSession {
                            if isForegroundRunning && !voiceController.isRecording && activeScope != nil {
                                OrbitMacPersonalAgentProcessingPill {
                                    store.stopActiveAgent()
                                }
                            }
                        } else {
                            Menu {
                                Section(OrbitL10n.tr("Access Permissions")) {
                                    if case let .custom(customName) = activeMode {
                                        Toggle(isOn: Binding(
                                            get: { true },
                                            set: { _ in store.selectComposerMode(.custom(name: customName)) }
                                        )) {
                                            Label(customName, systemImage: "shield")
                                        }
                                    }
                                    ForEach(OrbitMacComposerLogic.standardPermissionModes, id: \.self) { mode in
                                        let isSelected = activeMode == mode
                                        Button {
                                            store.selectComposerMode(mode)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Label(
                                                    OrbitMacComposerLogic.permissionModeLabel(mode),
                                                    systemImage: isSelected
                                                        ? "checkmark"
                                                        : OrbitMacComposerLogic.permissionModeSymbol(mode)
                                                )
                                                Text(OrbitMacComposerLogic.permissionModeDescription(mode))
                                            }
                                        }
                                    }
                                }
                                if effectiveProvider == .pi {
                                    Section {
                                        Text(OrbitMacComposerLogic.piModeLimitedHint)
                                    }
                                }
                            } label: {
                                OrbitMacComposerMenuPill {
                                    Image(systemName: OrbitMacComposerLogic.permissionModeSymbol(activeMode))
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    Text(OrbitMacComposerLogic.permissionModeLabel(activeMode))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .orbitPointingHandCursor()
                            .orbitKbdTooltip(
                                OrbitL10n.fmt("Access Permissions: %@", OrbitMacComposerLogic.permissionModeLabel(activeMode)),
                                shortcut: "⇧Tab"
                            )
                        }

                        // Secondary Voice / Stop-Speaking button whenever the stationary Action Circle
                        // is occupied by Send/Queue/Steer or while TTS playback is active.
                        if voiceController.isSpeaking {
                            OrbitMacGhostActionButton(cornerRadius: 13, horizontalPadding: 0, minSize: CGSize(width: 26, height: 26)) {
                                voiceController.stopSpeaking()
                            } label: { isHovered in
                                Image(systemName: "speaker.slash.fill")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                            }
                            .help(OrbitL10n.tr("Stop Speech Playback"))
                        } else if actionState.kind != .voice && !voiceController.isRecording {
                            OrbitMacGhostActionButton(cornerRadius: 13, horizontalPadding: 0, minSize: CGSize(width: 26, height: 26)) {
                                startVoiceDictation()
                            } label: { isHovered in
                                Image(systemName: "mic")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                            }
                            .disabled(voiceController.isTranscribing)
                            .help(OrbitL10n.tr("Voice Dictation"))
                        }

                        // Stationary 6-State Action Circle (Send / Stop / Queue / Steer / Voice / PA Processing)
                        OrbitMacComposerActionCircleButton(
                            state: actionState,
                            isVoiceRecording: voiceController.isRecording,
                            onAction: {
                                handleActionCircleTap(actionState)
                            }
                        )
                    }
                }
                .padding(.horizontal, OrbitMacComposerLogic.bottomBarHorizontalPadding)
                .padding(.vertical, OrbitMacComposerLogic.bottomBarVerticalPadding)
            }
            .orbitLiquidGlassSurface(cornerRadius: 20)
            .overlay {
                if !isDropTargeted {
                    let isPlan = directivePresentation?.isPlanTint == true
                    let borderColor: Color = {
                        if isPlan {
                            return palette.link.opacity(isEditorFocused ? 0.68 : 0.42)
                        }
                        if isEditorFocused {
                            return palette.focusRing
                        }
                        return Color.clear
                    }()
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isEditorFocused || isPlan ? 1.0 : 0.5)
                        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isEditorFocused)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if isDropTargeted {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color(nsColor: .controlAccentColor).opacity(0.08))
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color(nsColor: .controlAccentColor).opacity(0.8), lineWidth: 1.5)
                        HStack(spacing: 6) {
                            Image(systemName: "tray.and.arrow.down.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text(OrbitL10n.tr("Drop files to attach"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(Color(nsColor: .controlAccentColor))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                    }
                    .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDropProviders(providers)
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: shelfVisibilitySignature)
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDropTargeted)
        .sheet(
            item: Binding(
                get: { store.ui.editGoalRequest },
                set: { store.ui.editGoalRequest = $0 }
            )
        ) { request in
            OrbitMacEditGoalSheet(
                store: store,
                request: request,
                onDismiss: {
                    store.ui.editGoalRequest = nil
                }
            )
        }
        .sheet(
            item: Binding(
                get: { store.composerParity.pendingReplaceGoalRequest },
                set: { store.composerParity.pendingReplaceGoalRequest = $0 }
            )
        ) { request in
            OrbitMacReplaceGoalConfirmSheet(
                store: store,
                request: request,
                onDismiss: {
                    store.composerParity.pendingReplaceGoalRequest = nil
                }
            )
        }
        .task(id: store.fleet.selectedHostId) {
            await voiceController.refreshHostVoiceConfig(store: store)
        }
        .onChange(of: store.composer.activeDraftKey) { _, nextKey in
            autocompleteState.reset()
            historyCursor = nil
            savedDraftBeforeHistory = nil
            if store.composer.text.isEmpty {
                measuredEditorHeight = OrbitMacComposerLogic.scaledEditorHeightBounds(
                    forReadingFontSize: preferences.density.readingFontSize
                ).min
            }
            pendingClipboardUploads.removeAll()
            store.hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: nextKey)
        }
        .onChange(of: richAttachments.count) { _, _ in
            reconcilePendingClipboardUploads(with: richAttachments)
        }
        .onDisappear {
            if voiceController.isRecording {
                voiceController.cancelRecording()
            }
            voiceController.stopSpeaking()
        }
    }

    // MARK: - Action Circle & Voice Dictation Flow

    private func handleActionCircleTap(_ state: OrbitMacComposerLogic.ComposerActionButtonState) {
        switch state.kind {
        case .voice:
            if voiceController.isRecording {
                stopVoiceAndTranscribe()
            } else {
                startVoiceDictation()
            }
        case .stop, .paProcessing:
            store.stopActiveAgent()
        case .send:
            submitNow(steerOverride: nil)
        case .queue:
            let altFlip = NSEvent.modifierFlags.contains(.command)
            submitNow(steerOverride: altFlip ? true : false)
        case .steer:
            let altFlip = NSEvent.modifierFlags.contains(.command)
            submitNow(steerOverride: altFlip ? false : true)
        }
    }

    private func startVoiceDictation() {
        Task { @MainActor in
            _ = await voiceController.startRecording(onError: { message in
                store.showToast(message, style: .error)
            })
        }
    }

    private func stopVoiceAndTranscribe() {
        Task { @MainActor in
            guard let outcome = await voiceController.stopAndTranscribe(store: store) else {
                return
            }
            await voiceController.executeTranscriptionResult(
                outcome,
                store: store,
                onAppendText: { spoken in
                    let current = store.composer.text
                    let next: String
                    if current.allSatisfy(\.isWhitespace) {
                        next = spoken
                    } else if current.hasSuffix(" ") || current.hasSuffix("\n") {
                        next = current + spoken
                    } else {
                        next = current + " " + spoken
                    }
                    store.composer.text = next
                    requestCursorMove(to: (next as NSString).length)
                    localFocusNonce &+= 1
                    store.scheduleComposerDraftPersist()
                },
                onSubmitPrompt: { steerOverride in
                    submitNow(steerOverride: steerOverride)
                }
            )
        }
    }

    // MARK: - Keyboard Handlers (Enter/Alt-Enter, Space Directive, Atomic Mention, Esc Esc, History, ⇧Tab)

    private func handleEnterKey(
        flags: NSEvent.ModifierFlags,
        isTurnBusy: Bool,
        activeTurnBehavior: OrbitActiveTurnSendBehavior,
        isAwaitingPermission: Bool
    ) -> Bool {
        let action = OrbitMacComposerLogic.resolveEnterAction(
            isReturnKey: true,
            metaKey: flags.contains(.command),
            ctrlKey: flags.contains(.control),
            shiftKey: flags.contains(.shift),
            altKey: flags.contains(.option),
            sendOnEnter: preferences.sendOnEnter,
            isTurnBusy: isTurnBusy,
            activeTurnSendBehavior: activeTurnBehavior,
            isAwaitingPermission: isAwaitingPermission
        )
        guard action.submit else { return false }
        let steerOverride: Bool? = (isTurnBusy && !isAwaitingPermission) ? action.steerImmediately : nil
        submitNow(steerOverride: steerOverride)
        return true
    }

    private func handleSpaceTokenizeDirective(_ selection: NSRange) -> Bool {
        guard store.activeComposerSlashDirective == nil,
              selection.length == 0 else {
            return false
        }
        guard let tokenized = OrbitMacComposerLogic.tryTokenizeLeadingDirectiveOnSpace(
            text: store.composer.text,
            cursorUtf16Offset: selection.location,
            currentDirective: nil
        ) else {
            return false
        }
        store.setComposerSlashDirective(tokenized.directive)
        store.composer.text = tokenized.remainingText
        requestCursorMove(to: tokenized.cursorUtf16Offset)
        autocompleteState.reset()
        store.scheduleComposerDraftPersist()
        return true
    }

    private func handleCyclePermissionMode() -> Bool {
        guard !store.isActiveSessionPersonalRouter else { return false }
        let nextMode = OrbitMacComposerLogic.nextCycledPermissionMode(after: store.effectiveComposerMode)
        store.selectComposerMode(nextMode)
        store.showToast(
            OrbitL10n.fmt("Permissions: %@", OrbitMacComposerLogic.permissionModeLabel(nextMode)),
            style: .info,
            durationSeconds: 1.8
        )
        return true
    }

    private func handleAtomicMentionEdit(_ isForwardDelete: Bool, range: NSRange) -> Bool {
        guard !autocompleteState.isVisible else { return false }
        let records = decodeInlineMentions(from: store.composer.inlineMentionsJson)
        guard !records.isEmpty else { return false }
        let targets = records.map(\.mentionTarget)
        let selectionStart = range.location
        let selectionEnd = range.location + range.length
        let editResult: OrbitAtomicMentionEditResult? = isForwardDelete
            ? OrbitMacComposerLogic.resolveAtomicMentionDelete(
                text: store.composer.text,
                selectionStart: selectionStart,
                selectionEnd: selectionEnd,
                mentions: targets
            )
            : OrbitMacComposerLogic.resolveAtomicMentionBackspace(
                text: store.composer.text,
                selectionStart: selectionStart,
                selectionEnd: selectionEnd,
                mentions: targets
            )
        guard let editResult else { return false }
        store.composer.text = editResult.nextText
        requestCursorMove(to: editResult.nextCursor)
        pruneOrphanedInlineMentions(in: editResult.nextText)
        store.scheduleComposerDraftPersist()
        return true
    }

    private func handleBackspaceAtStart() -> Bool {
        guard OrbitMacComposerLogic.shouldClearDirectiveOnBackspace(
            selection: NSRange(location: 0, length: 0),
            hasMarkedText: hasActiveMarkedText,
            currentDirective: store.activeComposerSlashDirective
        ) else {
            return false
        }
        clearActiveDirective()
        return true
    }

    private func handleEscapeKey() -> Bool {
        if voiceController.isRecording {
            voiceController.cancelRecording()
            return true
        }
        guard store.activeAgentBusy, !autocompleteState.isVisible else {
            lastEscapeTapUptime = 0
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEscapeTapUptime < 0.42 {
            lastEscapeTapUptime = 0
            store.stopActiveAgent()
            store.showToast(OrbitL10n.tr("Stopped active agent"), style: .info, durationSeconds: 2.0)
            return true
        }
        lastEscapeTapUptime = now
        return true
    }

    private func handleHistoryNavigate(_ delta: Int) -> Bool {
        guard !autocompleteState.isVisible else { return false }
        if delta < 0, !(store.composer.text.isEmpty || historyCursor != nil) {
            return false
        }
        if delta > 0, historyCursor == nil {
            return false
        }
        guard let nextText = store.composer.historyEntry(
            movingDelta: delta,
            currentDraft: store.composer.text,
            cursor: &historyCursor,
            savedDraft: &savedDraftBeforeHistory
        ) else {
            return false
        }
        store.composer.text = nextText
        requestCursorMove(to: (nextText as NSString).length)
        store.scheduleComposerDraftPersist()
        return true
    }

    private func clearActiveDirective() {
        store.setComposerSlashDirective(nil)
        localFocusNonce &+= 1
    }

    // MARK: - Autocomplete, Ranked Mentions, Symbols & Managed Skills Integration

    private func requestCursorMove(to offset: Int) {
        let nextNonce = (cursorRequest?.nonce ?? 0) &+ 1
        cursorRequest = OrbitComposerCursorRequest(nonce: nextNonce, offset: offset)
    }

    /// Synchronously ranks completion items on the exact event turn the token changes, and delegates
    /// off-main-thread Rust mention ranking (`rankMentionCandidatesWithWorkspace`), symbol search
    /// (`searchWorkspaceSymbolsJson`), and managed skill hydration (`listManagedSkills`) cleanly to
    /// `OrbitMacComposerAutocompleteState`.
    private func handleActiveTokenChanged(_ nextToken: OrbitComposerActiveToken?) {
        // Suppress `/` menu when a slash directive chip is already active or mid-message.
        let effectiveToken: OrbitComposerActiveToken? = {
            guard let nextToken else { return nil }
            if nextToken.trigger == .slash {
                if store.activeComposerSlashDirective != nil { return nil }
                let ns = store.composer.text as NSString
                let before = ns.substring(to: min(nextToken.replaceRange.location, ns.length))
                if before.contains(where: { !$0.isWhitespace }) { return nil }
            }
            return nextToken
        }()

        let tokenChanged = autocompleteState.activeToken != effectiveToken
        autocompleteState.setActiveToken(effectiveToken)
        guard let effectiveToken else { return }
        if !tokenChanged && !autocompleteState.items.isEmpty {
            return
        }
        if effectiveToken.trigger == .at {
            store.ensureWorkspaceFilesLoaded()
        } else if effectiveToken.trigger == .slash {
            autocompleteState.ensureManagedSkillsLoaded(store: store)
        }
        let richContext = OrbitMacComposerAutocompleteState.buildStoreRichContext(
            store: store,
            managedSkills: autocompleteState.managedSkills
        )
        autocompleteState.recomputeItems(
            for: effectiveToken,
            slashCommands: store.slashCommands,
            slashCommandsVersion: store.slashCommandsVersion,
            workspaceFiles: store.activeWorkspaceFiles,
            workspaceFilesVersion: store.workspaceFilesVersion,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            agentHandlesProvider: { store.autocompleteAgentHandles },
            isDraftSession: store.isDraftNewSession,
            richContext: richContext
        )
        if effectiveToken.trigger == .at {
            autocompleteState.scheduleAsyncAtEnrichment(for: effectiveToken, store: store)
        }
    }

    private func handleAutocompleteNavigationKey(_ keyCode: UInt16) -> Bool {
        guard let token = autocompleteState.activeToken, !autocompleteState.items.isEmpty else {
            return false
        }
        switch keyCode {
        case 126: // Up Arrow
            autocompleteState.moveSelection(delta: -1)
            return true
        case 125: // Down Arrow
            autocompleteState.moveSelection(delta: 1)
            return true
        case 48, 36, 76: // Tab or Return
            let idx = autocompleteState.clampedSelectedIndex
            acceptCompletion(autocompleteState.items[idx], replacing: token)
            return true
        case 53: // Escape
            autocompleteState.dismissCurrent()
            return true
        default:
            return false
        }
    }

    private func acceptCompletion(_ item: OrbitComposerCompletionItem, replacing token: OrbitComposerActiveToken) {
        if item.trigger == .slash {
            // 1. Tokenize inline directives directly into the leading Liquid Glass directive chip.
            if store.activeComposerSlashDirective == nil,
               let directive = OrbitMacComposerLogic.parseDirectiveToken(item.insertionText) {
                let ns = store.composer.text as NSString
                let safeLoc = min(max(0, token.replaceRange.location), ns.length)
                let safeLen = min(max(0, token.replaceRange.length), max(0, ns.length - safeLoc))
                let updated = ns.replacingCharacters(in: NSRange(location: safeLoc, length: safeLen), with: "")
                var cleaned = updated
                while cleaned.hasPrefix(" ") { cleaned.removeFirst() }
                store.setComposerSlashDirective(directive)
                store.composer.text = cleaned
                requestCursorMove(to: 0)
                autocompleteState.reset()
                store.scheduleComposerDraftPersist()
                return
            }

            // 2. Attach managed skills cleanly as structured skill context chips.
            if item.isSkill {
                let slug = OrbitSlashCommandLogic.normalizeDirectiveLabel(item.insertionText)
                if !slug.isEmpty {
                    let ns = store.composer.text as NSString
                    let safeLoc = min(max(0, token.replaceRange.location), ns.length)
                    let safeLen = min(max(0, token.replaceRange.length), max(0, ns.length - safeLoc))
                    let updated = ns.replacingCharacters(in: NSRange(location: safeLoc, length: safeLen), with: "")
                    store.composer.text = updated
                    requestCursorMove(to: safeLoc)
                    store.addRichAttachment(
                        OrbitMacRichAttachment(
                            kind: .skill(name: slug),
                            displayName: "/\(slug)",
                            subtitle: item.subtitle.isEmpty ? nil : item.subtitle
                        )
                    )
                    autocompleteState.reset()
                    store.scheduleComposerDraftPersist()
                    return
                }
            }
        }

        let applied = OrbitComposerCompletionParser.apply(
            item: item,
            replacing: token,
            in: store.composer.text
        )
        store.composer.text = applied.text
        requestCursorMove(to: applied.cursorUtf16Offset)

        if item.trigger == .at && !item.keepsMenuOpenOnSelect {
            let insertedToken = OrbitComposerCompletionParser.formattedInsertionText(for: item)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            registerInlineMention(from: item, insertedToken: insertedToken)
        }

        if !item.keepsMenuOpenOnSelect {
            autocompleteState.reset()
        }
        store.scheduleComposerDraftPersist()
    }

    // MARK: - Inline Mention Persistence & Synchronization

    private func registerInlineMention(from item: OrbitComposerCompletionItem, insertedToken: String) {
        guard !insertedToken.isEmpty else { return }
        var records = decodeInlineMentions(from: store.composer.inlineMentionsJson)
        if records.contains(where: { $0.token == insertedToken }) {
            return
        }
        let kind: String = {
            switch item.kind {
            case .codeSymbol: return "code_symbol"
            case .folder, .folderHint: return "folder"
            case .gitDiff: return "git_diff"
            case .gitStagedDiff: return "git_staged_diff"
            case .terminalOutput: return "terminal_output"
            case .pullRequest: return "pr"
            case .web, .webHint: return "web"
            case .agentHandle, .subagent: return "workspace_peer"
            case .artifact: return "artifact"
            case .pathRule: return "path_rule"
            case .skill: return "skill"
            default: return "file"
            }
        }()
        let unwrappedTokenPayload: String = {
            var payload = insertedToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if payload.hasPrefix("@") {
                payload = String(payload.dropFirst())
            }
            if payload.count >= 2 && payload.hasPrefix("\"") && payload.hasSuffix("\"") {
                payload = String(payload.dropFirst().dropLast())
            }
            return payload
        }()
        let rawPath: String = {
            if let fp = item.filePath, !fp.isEmpty {
                return fp
            }
            if kind == "folder", unwrappedTokenPayload.lowercased().hasPrefix("folder:") {
                return String(unwrappedTokenPayload.dropFirst(7))
            }
            if kind == "web", unwrappedTokenPayload.lowercased().hasPrefix("web:") {
                return String(unwrappedTokenPayload.dropFirst(4))
            }
            return unwrappedTokenPayload
        }()
        let prNumber: Int? = {
            guard kind == "pr" else { return nil }
            let digits = unwrappedTokenPayload
                .drop(while: { !$0.isNumber })
                .prefix(while: { $0.isNumber })
            if !digits.isEmpty, let num = Int(digits), num > 0 {
                return num
            }
            let titleDigits = item.title
                .drop(while: { !$0.isNumber })
                .prefix(while: { $0.isNumber })
            if !titleDigits.isEmpty, let num = Int(titleDigits), num > 0 {
                return num
            }
            return nil
        }()
        let record = OrbitComposerInlineMentionRecord(
            token: insertedToken,
            kind: kind,
            path: rawPath,
            label: item.title,
            symbolName: kind == "code_symbol" ? item.title : nil,
            symbolKind: item.symbolKind,
            startLine: item.startLine,
            endLine: item.endLine,
            symbolContainer: item.symbolContainer,
            symbolSignature: item.symbolSignature,
            language: item.language,
            url: kind == "web" ? rawPath : nil,
            number: prNumber,
            title: item.subtitle,
            staged: item.kind == .gitStagedDiff ? true : nil
        )
        records.append(record)
        saveInlineMentions(records)
    }

    private func removeInlineMention(token: String) {
        let updatedText = OrbitInlineMentionsLogic.removeMention(from: store.composer.text, token: token)
        if updatedText != store.composer.text {
            store.composer.text = updatedText
        }
        var records = decodeInlineMentions(from: store.composer.inlineMentionsJson)
        records.removeAll { $0.token == token }
        saveInlineMentions(records)
        store.scheduleComposerDraftPersist()
    }

    private func pruneOrphanedInlineMentions(in text: String) {
        let records = decodeInlineMentions(from: store.composer.inlineMentionsJson)
        guard !records.isEmpty else { return }
        let kept = records.filter { record in
            OrbitSymbolMentionsLogic.containsInlineMentionToken(draft: text, token: record.token)
        }
        if kept.count != records.count {
            saveInlineMentions(kept)
        }
    }

    private func saveInlineMentions(_ records: [OrbitComposerInlineMentionRecord]) {
        store.composer.inlineMentionsJson = OrbitComposerInlineMentionRecord.encodeArray(records)
    }

    private func decodeInlineMentions(from json: String?) -> [OrbitComposerInlineMentionRecord] {
        OrbitComposerInlineMentionRecord.decodeArray(from: json)
    }

    // MARK: - Files, Clipboard Image Uploads, Drop & Context Actions

    private func handleFilesDropped(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        store.stageDroppedFilesSmart(urls)
        localFocusNonce &+= 1
    }

    @discardableResult
    private func enqueuePendingClipboardUpload(data: Data, filename: String) -> String {
        let preview = OrbitMacComposerThumbnailCache.downsampleThumbnail(from: data)
        let pending = OrbitComposerPendingClipboardUpload(
            id: UUID().uuidString,
            displayName: filename,
            localPreviewImage: preview
        )
        pendingClipboardUploads.append(pending)
        let pendingId = pending.id
        Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 12_000_000_000)
            } catch {
                return
            }
            pendingClipboardUploads.removeAll { $0.id == pendingId }
        }
        return pendingId
    }

    private func clearPendingClipboardUpload(id: String) {
        pendingClipboardUploads.removeAll { $0.id == id }
    }

    private func reconcilePendingClipboardUploads(with attachments: [OrbitMacRichAttachment]) {
        guard !pendingClipboardUploads.isEmpty else { return }
        let stagedNames = Set(attachments.map(\.displayName))
        pendingClipboardUploads.removeAll { stagedNames.contains($0.displayName) }
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in fileProviders {
                let resolved: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data,
                           let url = URL(dataRepresentation: data, relativeTo: nil) {
                            continuation.resume(returning: url)
                        } else if let url = item as? URL {
                            continuation.resume(returning: url)
                        } else if let nsurl = item as? NSURL {
                            continuation.resume(returning: nsurl as URL)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let resolved {
                    urls.append(resolved)
                }
            }
            if !urls.isEmpty {
                handleFilesDropped(urls)
            }
        }
        return true
    }

    private func pickFilesFromDisk() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            handleFilesDropped(panel.urls)
        }
    }

    private func attachClipboardImageFromMenu() {
        let pb = NSPasteboard.general
        if let payload = OrbitMacComposerTextView.inspectClipboardImageOrFiles(from: pb) {
            switch payload {
            case let .fileURLs(urls):
                handleFilesDropped(urls)
                return
            case let .imageBytes(data, filename, needsPngConversion):
                let pendingId = enqueuePendingClipboardUpload(data: data, filename: filename)
                if needsPngConversion {
                    store.stageClipboardTiffImageAttachment(
                        tiffData: data,
                        filename: filename,
                        showFailureToast: true
                    ) { _ in
                        clearPendingClipboardUpload(id: pendingId)
                    }
                } else {
                    store.stageClipboardImageAttachment(pngData: data, filename: filename) { _ in
                        clearPendingClipboardUpload(id: pendingId)
                    }
                }
                return
            }
        }
        store.showToast(OrbitL10n.tr("No image found on clipboard"))
    }

    private func attachLatestScreenshot() {
        store.attachLatestScreenshotAsync()
    }

    private func attachActiveWindowsContext() {
        let targetDraftKey = store.composer.activeDraftKey
        Task { @MainActor in
            let windows = await Task.detached(priority: .userInitiated) {
                OrbitMacContextCaptureService.activeVisibleWindowSummaries()
            }.value
            guard store.composer.activeDraftKey == targetDraftKey else { return }
            guard !windows.isEmpty else {
                store.showToast(OrbitL10n.tr("No visible desktop windows found"))
                return
            }
            let snippet = "[Active macOS Windows: \(windows.joined(separator: "; "))]\n"
            if store.composer.text.isEmpty {
                store.composer.text = snippet
            } else {
                store.composer.text += "\n" + snippet
            }
            requestCursorMove(to: (store.composer.text as NSString).length)
            store.scheduleComposerDraftPersist()
        }
    }

    private func insertTriggerPrefix(_ prefix: String) {
        let current = store.composer.text
        let needsLeadingSpace = !current.isEmpty
            && !current.hasSuffix(" ")
            && !current.hasSuffix("\n")
        let insertion = needsLeadingSpace ? " \(prefix)" : prefix
        store.composer.text = current + insertion
        requestCursorMove(to: (store.composer.text as NSString).length)
        autocompleteState.clearDismissal()
        autocompleteState.selectedIndex = 0
        localFocusNonce &+= 1
        store.scheduleComposerDraftPersist()
    }

    private func submitNow(steerOverride: Bool?) {
        let directive = store.activeComposerSlashDirective
        historyCursor = nil
        savedDraftBeforeHistory = nil
        Task { @MainActor in
            await store.submitComposerWithDirective(directive: directive, steerOverride: steerOverride)
        }
    }

    private var mappedDraftProfiles: [OrbitMacAgentProfileOption] {
        guard store.isDraftNewSession else { return [] }
        return store.activeHostProfiles.compactMap { summary in
            guard let provider = summary.providerKind else { return nil }
            let effort = summary.effort
                .flatMap { OrbitReasoningEffort(rawValue: $0.lowercased()) }
                .map(OrbitMacComposerLogic.convertEffort)
            let mode: FfiSessionMode = {
                switch summary.mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "auto": return .auto
                case "accept_edits", "acceptedits", "edits": return .acceptEdits
                case "full_access", "fullaccess", "full": return .fullAccess
                case "default", "supervised", "": return .default
                default: return .custom(name: summary.mode)
                }
            }()
            return OrbitMacAgentProfileOption(
                id: summary.profileId,
                name: summary.name,
                provider: provider,
                acpAgentId: summary.acpAgentId,
                model: summary.model,
                effort: effort,
                fastMode: summary.fastMode,
                mode: mode
            )
        }
    }
}

// MARK: - Inline Directive Token Chip (Liquid Glass Leading Pill)

private struct OrbitMacDirectiveTokenChip: View, Equatable {
    let presentation: OrbitMacComposerLogic.DirectiveChipPresentation
    let onFocus: () -> Void
    let onClear: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: OrbitMacDirectiveTokenChip, rhs: OrbitMacDirectiveTokenChip) -> Bool {
        lhs.presentation == rhs.presentation
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onFocus) {
                HStack(spacing: 4) {
                    Image(systemName: presentation.sfSymbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(
                            presentation.isPlanTint
                                ? Color(nsColor: .controlAccentColor)
                                : Color(nsColor: .secondaryLabelColor)
                        )
                    Text(presentation.displayLabel)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(
                        isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .tertiaryLabelColor)
                    )
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.fmt("Remove /%@ directive", presentation.displayLabel))
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 24)
        .background(
            presentation.isPlanTint
                ? Color(nsColor: .controlAccentColor).opacity(0.14)
                : Color(nsColor: .quaternarySystemFill),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                presentation.isPlanTint
                    ? Color(nsColor: .controlAccentColor).opacity(0.38)
                    : Color(nsColor: .separatorColor).opacity(0.45),
                lineWidth: 0.5
            )
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(presentation.commandLabel) — \(presentation.description)")
    }
}

// MARK: - Live Native Voice Recording Strip (5-Bar RMS Waveform + Elapsed Timer + Live Transcript)

private struct OrbitMacVoiceRecordingStripView: View {
    let audioLevel: CGFloat
    let elapsedMs: Int64
    let partialTranscript: String
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let barWeights: [CGFloat] = [0.45, 0.78, 1.0, 0.72, 0.42]

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color(nsColor: .systemRed))
                .frame(width: 7, height: 7)

            HStack(spacing: 2.5) {
                ForEach(0..<barWeights.count, id: \.self) { idx in
                    let scale = min(1.0, max(0.22, 0.22 + audioLevel * barWeights[idx] * 0.95))
                    Capsule()
                        .fill(Color(nsColor: .secondaryLabelColor).opacity(0.85))
                        .frame(width: 2.2, height: 13 * scale)
                }
            }
            .frame(height: 14)
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: audioLevel)

            Text(OrbitMacVoiceDictationController.formatDuration(ms: elapsedMs))
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))

            Text(partialTranscript.isEmpty ? OrbitL10n.tr("Listening…") : partialTranscript)
                .font(.system(size: 12))
                .foregroundStyle(
                    partialTranscript.isEmpty
                        ? Color(nsColor: .tertiaryLabelColor)
                        : Color(nsColor: .labelColor)
                )
                .lineLimit(1)
                .truncationMode(.head)

            Spacer(minLength: 4)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 20, height: 20)
                    .background(Color(nsColor: .quaternarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .help("\(OrbitL10n.tr("Cancel Recording")) (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.4))
                .frame(height: 0.5)
        }
    }
}

// MARK: - Stationary 6-State Action Circle + Personal Agent "Processing" Pill

private struct OrbitMacPersonalAgentProcessingPill: View {
    let onStop: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onStop) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 6, height: 6)
                Text(OrbitL10n.tr("Processing"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(
                (isHovered ? Color(nsColor: .systemFill) : Color(nsColor: .quaternarySystemFill)),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(OrbitL10n.tr("Stop Agent")) (Esc Esc)")
    }
}

private struct OrbitMacComposerActionCircleButton: View {
    let state: OrbitMacComposerLogic.ComposerActionButtonState
    let isVoiceRecording: Bool
    let onAction: () -> Void

    var body: some View {
        let isRedStop = state.kind == .stop
        let isQuietVoiceIdle = state.kind == .voice && !isVoiceRecording && !state.isSubmitting
        let isMutedDisabled = !state.isEnabled && !state.isSubmitting

        Button(action: onAction) {
            Group {
                if state.isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.72)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: symbolForState)
                        .font(.system(size: iconFontSize, weight: iconFontWeight))
                        .frame(width: 14, height: 14)
                }
            }
            .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .controlSize(.regular)
        .tint(tintForState(isRedStop: isRedStop, isQuietVoiceIdle: isQuietVoiceIdle))
        .disabled(isMutedDisabled || state.isSubmitting)
        .accessibilityLabel(state.accessibilityLabel)
        .help(state.tooltip)
    }

    private var symbolForState: String {
        switch state.kind {
        case .stop, .paProcessing:
            return "stop.fill"
        case .voice:
            return isVoiceRecording ? "stop.fill" : "mic.fill"
        case .steer:
            return "arrow.turn.up.right"
        case .queue:
            return "arrow.up.circle.fill"
        case .send:
            return "arrow.up"
        }
    }

    private var iconFontSize: CGFloat {
        switch state.kind {
        case .stop, .paProcessing:
            return 10
        case .voice:
            return isVoiceRecording ? 10 : 11.5
        case .send, .queue, .steer:
            return 11.5
        }
    }

    private var iconFontWeight: Font.Weight {
        switch state.kind {
        case .stop, .paProcessing:
            return .bold
        case .voice:
            return isVoiceRecording ? .bold : .medium
        case .send, .queue, .steer:
            return .semibold
        }
    }

    private func tintForState(isRedStop: Bool, isQuietVoiceIdle: Bool) -> Color? {
        if isRedStop { return .red }
        if isQuietVoiceIdle { return Color(nsColor: .secondaryLabelColor).opacity(0.65) }
        return nil
    }
}

// MARK: - Upgraded Context / Attachment Tray (`OrbitMacRichAttachment` + Atomic Inline Mentions)

private struct OrbitMacComposerContextTrayView: View {
    @Bindable var store: OrbitMacAppStore
    let richAttachments: [OrbitMacRichAttachment]
    let pendingClipboardUploads: [OrbitComposerPendingClipboardUpload]
    let inlineMentions: [OrbitComposerInlineMentionRecord]
    let onRemoveRichAttachment: (String) -> Void
    let onRetryRichAttachment: (String) -> Void
    let onRemoveInlineMention: (String) -> Void

    @State private var activePreviewTarget: OrbitComposerTextPreviewTarget? = nil

    var body: some View {
        let imageItems = richAttachments.filter(\.isImage)
        let nonImageItems = richAttachments.filter { !$0.isImage }

        VStack(alignment: .leading, spacing: 6) {
            // 1. 48×48 Image Thumbnail Row (with live upload spinner, retry on error & Lightbox on click)
            if !imageItems.isEmpty || !pendingClipboardUploads.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(imageItems) { item in
                            OrbitMacComposerImageThumbView(
                                store: store,
                                item: item,
                                onOpenPreview: {
                                    if let path = item.referencePath, !path.isEmpty {
                                        store.openMediaPreview(
                                            pathOrUrl: path,
                                            alt: item.displayName,
                                            mediaKind: "image"
                                        )
                                    }
                                },
                                onRetry: {
                                    onRetryRichAttachment(item.id)
                                },
                                onRemove: {
                                    onRemoveRichAttachment(item.id)
                                }
                            )
                        }
                        ForEach(pendingClipboardUploads) { pending in
                            OrbitMacComposerPendingImageThumbView(pending: pending)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // 2. Semantic Chips (Files, Large Pastes, Diff Quotes, PDF Citations, Media Timestamps, Skills, DOM, Symbols & Inline `@` Mentions)
            if !nonImageItems.isEmpty || !inlineMentions.isEmpty {
                OrbitMacContextChipFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(nonImageItems) { item in
                        OrbitMacComposerRichAttachmentChip(
                            item: item,
                            onOpenMedia: { path, mediaKind in
                                store.openMediaPreview(
                                    pathOrUrl: path,
                                    alt: item.displayName,
                                    mediaKind: mediaKind
                                )
                            },
                            onPreviewText: { title, subtitle, content in
                                activePreviewTarget = OrbitComposerTextPreviewTarget(
                                    id: item.id,
                                    title: title,
                                    subtitle: subtitle,
                                    content: content
                                )
                            },
                            onRetry: {
                                onRetryRichAttachment(item.id)
                            },
                            onRemove: {
                                onRemoveRichAttachment(item.id)
                            }
                        )
                    }

                    ForEach(inlineMentions) { mention in
                        OrbitMacComposerInlineMentionChip(
                            mention: mention,
                            onRemove: {
                                onRemoveInlineMention(mention.token)
                            }
                        )
                    }
                }
            }
        }
        .popover(item: $activePreviewTarget, arrowEdge: .top) { target in
            OrbitMacComposerTextPreviewPopover(target: target)
        }
    }
}

// MARK: - 48×48 Image Thumbnail View (Pre-Decoded Data + Local/Remote Cache + Upload Spinner + Retry + Hover ✕)

private struct OrbitMacComposerImageThumbView: View {
    @Bindable var store: OrbitMacAppStore
    let item: OrbitMacRichAttachment
    let onOpenPreview: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void

    @State private var loadedThumbnail: NSImage? = nil
    @State private var loadFailed: Bool = false
    @State private var isHovered: Bool = false

    private var hasError: Bool {
        item.errorMessage != nil
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button {
                if hasError {
                    onRetry()
                } else if !item.isUploading {
                    onOpenPreview()
                }
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .quaternarySystemFill))

                    if let image = resolvedImage {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 48, height: 48)
                            .clipped()
                    } else if loadFailed {
                        Image(systemName: "photo")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    } else if !item.isUploading {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.65)
                    }

                    if item.isUploading {
                        Color.black.opacity(0.42)
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.72)
                    } else if hasError {
                        Color.black.opacity(0.52)
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemRed))
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hasError
                                ? Color(nsColor: .systemRed).opacity(0.7)
                                : Color(nsColor: .separatorColor).opacity(0.55),
                            lineWidth: hasError ? 1 : 0.5
                        )
                )
            }
            .buttonStyle(.plain)
            .help(tooltipText)

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color(nsColor: .labelColor), Color(nsColor: .windowBackgroundColor))
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -4)
            .opacity(isHovered || hasError ? 1 : 0.001)
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", item.displayName))
        }
        .frame(width: 48, height: 48)
        .onHover { hovering in
            isHovered = hovering
        }
        .task(id: "\(item.id)::\(item.referencePath ?? "")::\(item.thumbnailData?.count ?? 0)") {
            await loadThumbnailIfNeeded()
        }
    }

    private var resolvedImage: NSImage? {
        if let loadedThumbnail { return loadedThumbnail }
        if let inlineData = item.thumbnailData {
            return OrbitMacComposerThumbnailCache.shared.image(forKey: "inline::\(item.id)")
                ?? NSImage(data: inlineData)
        }
        return nil
    }

    private var tooltipText: String {
        if let err = item.errorMessage {
            return "\(item.displayName) — \(err) (\(OrbitL10n.tr("Click to retry")))"
        }
        if item.isUploading {
            return OrbitL10n.fmt("Uploading %@…", item.displayName)
        }
        if let size = item.sizeBytes, size > 0 {
            let kb = max(1, Int((Double(size) / 1024.0).rounded()))
            return "\(item.displayName) (\(kb) KB)"
        }
        return item.displayName
    }

    private func loadThumbnailIfNeeded() async {
        if let inlineData = item.thumbnailData {
            let inlineKey = "inline::\(item.id)"
            if let cached = OrbitMacComposerThumbnailCache.shared.image(forKey: inlineKey) {
                loadedThumbnail = cached
                loadFailed = false
                return
            }
            let decoded: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: inlineData)
            }.value
            if let decoded {
                OrbitMacComposerThumbnailCache.shared.store(decoded, forKey: inlineKey)
                loadedThumbnail = decoded
                loadFailed = false
                return
            }
        }

        let path = (item.referencePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }

        let cacheKey = "\(store.activeComposerHostId ?? "local")::\(path)"
        if let cached = OrbitMacComposerThumbnailCache.shared.image(forKey: cacheKey) {
            loadedThumbnail = cached
            loadFailed = false
            return
        }

        if store.isActiveHostLocal, FileManager.default.fileExists(atPath: path) {
            let localImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(fromFileURL: URL(fileURLWithPath: path))
            }.value
            if let localImg {
                OrbitMacComposerThumbnailCache.shared.store(localImg, forKey: cacheKey)
                loadedThumbnail = localImg
                loadFailed = false
                return
            }
        }

        guard let core = store.session?.core,
              let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else {
            loadFailed = true
            return
        }
        let cwd = store.activeCwd
        do {
            let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: path)
            }
            guard let url = URL(string: resolved.url) else {
                loadFailed = true
                return
            }
            let (data, _) = try await URLSession.shared.data(from: url)
            let remoteImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: data)
            }.value
            if let remoteImg {
                OrbitMacComposerThumbnailCache.shared.store(remoteImg, forKey: cacheKey)
                loadedThumbnail = remoteImg
                loadFailed = false
            } else {
                loadFailed = true
            }
        } catch {
            loadFailed = true
        }
    }
}

private struct OrbitMacComposerPendingImageThumbView: View {
    let pending: OrbitComposerPendingClipboardUpload

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .quaternarySystemFill))
            if let image = pending.localPreviewImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipped()
            }
            Color.black.opacity(0.42)
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.72)
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
        )
        .help(OrbitL10n.fmt("Uploading %@…", pending.displayName))
    }
}

// MARK: - Rich Semantic Context Chips (`OrbitMacRichAttachment` + Atomic Inline Mentions)

private enum OrbitMacComposerSemanticIcon {
    static func sfSymbol(forFilePath path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "mp3", "wav", "m4a", "aac", "flac", "ogg": return "waveform"
        case "mp4", "mov", "webm", "mkv", "avi": return "film"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg": return "photo"
        case "swift": return "swift"
        case "rs", "ts", "tsx", "js", "jsx", "py", "go", "rb", "c", "cc", "cpp", "h", "hpp", "java", "kt":
            return "chevron.left.forwardslash.chevron.right"
        case "json", "yaml", "yml", "toml", "xml", "plist":
            return "curlybraces"
        case "sh", "zsh", "bash", "fish":
            return "apple.terminal"
        case "md", "mdx", "txt", "rst":
            return "doc.text"
        case "html", "css", "scss":
            return "globe"
        default:
            return "doc"
        }
    }

    static func mediaKind(forFilePath path: String) -> String? {
        let cleanPath = path.split(separator: "#").first.map(String.init) ?? path
        let ext = URL(fileURLWithPath: cleanPath).pathExtension.lowercased()
        if ext == "pdf" { return "pdf" }
        if ["mp3", "wav", "m4a", "aac", "flac", "ogg"].contains(ext) { return "audio" }
        if ["mp4", "mov", "webm", "mkv", "avi"].contains(ext) { return "video" }
        return nil
    }
}

private struct OrbitMacComposerRichAttachmentChip: View {
    let item: OrbitMacRichAttachment
    let onOpenMedia: (String, String) -> Void
    let onPreviewText: (String, String, String) -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void

    @State private var isRemoveHovered: Bool = false

    var body: some View {
        let hasError = item.errorMessage != nil
        let chipPresentation = resolvedPresentation()

        HStack(spacing: 5) {
            Button {
                if hasError {
                    onRetry()
                } else {
                    chipPresentation.onTap?()
                }
            } label: {
                HStack(spacing: 5) {
                    if item.isUploading {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.55)
                            .frame(width: 12, height: 12)
                    } else if hasError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemRed))
                    } else {
                        Image(systemName: chipPresentation.sfSymbol)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }

                    Text(chipPresentation.title)
                        .font(
                            .system(
                                size: 11.5,
                                weight: .medium,
                                design: chipPresentation.isMonospaced ? .monospaced : .default
                            )
                        )
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(1)

                    if let meta = chipPresentation.meta, !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasError && chipPresentation.onTap == nil)

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(
                        isRemoveHovered ? Color(nsColor: .secondaryLabelColor) : Color(nsColor: .tertiaryLabelColor)
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isRemoveHovered = hovering
            }
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", chipPresentation.title))
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 24)
        .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                hasError
                    ? Color(nsColor: .systemRed).opacity(0.65)
                    : Color(nsColor: .separatorColor).opacity(0.45),
                lineWidth: hasError ? 0.8 : 0.5
            )
        )
        .help(chipPresentation.tooltip)
    }

    private struct Presentation {
        let sfSymbol: String
        let title: String
        let meta: String?
        let isMonospaced: Bool
        let tooltip: String
        let onTap: (() -> Void)?
    }

    private func resolvedPresentation() -> Presentation {
        switch item.kind {
        case let .largePaste(content, lineCount, charCount):
            let title = item.displayName.isEmpty
                ? OrbitL10n.fmt("Pasted Text (%d lines)", max(1, lineCount))
                : item.displayName
            let subtitle = OrbitL10n.fmt("%d lines · %d chars", max(1, lineCount), charCount)
            return Presentation(
                sfSymbol: "doc.plaintext",
                title: title,
                meta: nil,
                isMonospaced: false,
                tooltip: OrbitL10n.tr("Click to inspect pasted text"),
                onTap: {
                    onPreviewText(title, subtitle, content)
                }
            )

        case let .diffQuote(path, lineRange, snippet):
            let base = OrbitPathLogic.basename(path)
            let title = lineRange.isEmpty ? base : "\(base):\(lineRange)"
            return Presentation(
                sfSymbol: "text.quote",
                title: title,
                meta: nil,
                isMonospaced: true,
                tooltip: snippet.isEmpty ? path : snippet,
                onTap: {
                    onPreviewText(title, path, snippet)
                }
            )

        case let .pdfCitation(path, page):
            let base = OrbitPathLogic.basename(path)
            return Presentation(
                sfSymbol: "doc.richtext",
                title: base,
                meta: page > 0 ? "p. \(page)" : nil,
                isMonospaced: false,
                tooltip: "\(path) · p. \(page)",
                onTap: {
                    onOpenMedia(path, "pdf")
                }
            )

        case let .mediaTimestamp(path, timestamp):
            let base = OrbitPathLogic.basename(path)
            let mediaKind = OrbitMacComposerSemanticIcon.mediaKind(forFilePath: path) ?? "video"
            let icon = mediaKind == "audio" ? "waveform" : "film"
            return Presentation(
                sfSymbol: icon,
                title: base,
                meta: timestamp.isEmpty ? nil : timestamp,
                isMonospaced: false,
                tooltip: "\(path) @ \(timestamp)",
                onTap: {
                    onOpenMedia(path, mediaKind)
                }
            )

        case let .skill(name):
            let clean = OrbitSlashCommandLogic.normalizeDirectiveLabel(name)
            return Presentation(
                sfSymbol: "sparkles",
                title: "/\(clean)",
                meta: nil,
                isMonospaced: true,
                tooltip: item.subtitle ?? "/\(clean)",
                onTap: nil
            )

        case let .domElement(selector, summary):
            return Presentation(
                sfSymbol: "viewfinder",
                title: selector,
                meta: nil,
                isMonospaced: true,
                tooltip: summary.isEmpty ? selector : summary,
                onTap: {
                    onPreviewText("@element \(selector)", OrbitL10n.tr("Browser DOM Element"), summary)
                }
            )

        case let .symbolMention(token, path, line):
            let cleanToken = token.hasPrefix("@") ? String(token.dropFirst()) : token
            return Presentation(
                sfSymbol: "function",
                title: cleanToken,
                meta: line > 0 ? ":L\(line)" : nil,
                isMonospaced: true,
                tooltip: "\(cleanToken) (\(path):L\(line))",
                onTap: nil
            )

        case .file, .image:
            let path = item.referencePath ?? item.displayName
            let mediaKind = OrbitMacComposerSemanticIcon.mediaKind(forFilePath: path)
            let symbol = OrbitMacComposerSemanticIcon.sfSymbol(forFilePath: path)
            let meta: String? = {
                if let size = item.sizeBytes, size > 0 {
                    if size >= 1_048_576 {
                        return String(format: "%.1f MB", Double(size) / 1_048_576.0)
                    }
                    return "\(max(1, Int((Double(size) / 1024.0).rounded()))) KB"
                }
                return nil
            }()
            let tapHandler: (() -> Void)? = {
                guard !item.isUploading, let mediaKind, let refPath = item.referencePath, !refPath.isEmpty else {
                    return nil
                }
                return { onOpenMedia(refPath, mediaKind) }
            }()
            return Presentation(
                sfSymbol: symbol,
                title: item.displayName,
                meta: meta,
                isMonospaced: false,
                tooltip: item.errorMessage ?? item.referencePath ?? item.displayName,
                onTap: tapHandler
            )
        }
    }
}

private struct OrbitMacComposerInlineMentionChip: View {
    let mention: OrbitComposerInlineMentionRecord
    let onRemove: () -> Void

    @State private var isRemoveHovered: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if mention.kind == "code_symbol" {
                let glyphMeta = OrbitSymbolMentionsLogic.symbolKindGlyph(mention.symbolKind ?? "symbol")
                Text(glyphMeta.glyph)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 15, height: 15)
                    .background(
                        Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
                Text(mention.symbolName ?? mention.label ?? mention.token)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                if let startLine = mention.startLine, startLine > 0 {
                    Text(":L\(startLine)")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
            } else {
                Image(systemName: symbolForMentionKind)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                Text(displayTitle)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
            }

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(
                        isRemoveHovered ? Color(nsColor: .secondaryLabelColor) : Color(nsColor: .tertiaryLabelColor)
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isRemoveHovered = hovering
            }
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", mention.token))
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 24)
        .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5)
        )
        .help(mention.path ?? mention.url ?? mention.token)
    }

    private var symbolForMentionKind: String {
        switch mention.kind {
        case "folder": return "folder"
        case "git_diff": return "arrow.left.arrow.right.square"
        case "git_staged_diff", "staged": return "doc.badge.plus"
        case "terminal_output", "terminal": return "apple.terminal"
        case "pr": return "arrow.triangle.pull"
        case "web": return "globe"
        case "workspace_peer", "subagent": return "sparkles"
        case "artifact": return "square.stack.3d.up"
        case "skill": return "sparkles"
        case "path_rule": return "checklist"
        default:
            return OrbitMacComposerSemanticIcon.sfSymbol(forFilePath: mention.path ?? mention.token)
        }
    }

    private var displayTitle: String {
        switch mention.kind {
        case "pr":
            if let num = mention.number { return "#\(num)" }
            return mention.token
        case "web":
            return mention.label ?? OrbitInlineMentionsLogic.shortWebUrlLabel(mention.url ?? mention.token)
        case "folder":
            return "\(mention.path ?? mention.token)/"
        case "file":
            return OrbitPathLogic.basename(mention.path ?? mention.token)
        default:
            return mention.label ?? mention.token
        }
    }
}

private struct OrbitMacComposerTextPreviewPopover: View {
    let target: OrbitComposerTextPreviewTarget

    @State private var copied: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.title)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(1)
                    if !target.subtitle.isEmpty {
                        Text(target.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(target.content, forType: .string)
                    copied = true
                    Task { @MainActor in
                        do {
                            try await Task.sleep(nanoseconds: 1_400_000_000)
                        } catch {
                            return
                        }
                        copied = false
                    }
                } label: {
                    Label(
                        copied ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy"),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                    .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            ScrollView([.vertical, .horizontal]) {
                Text(target.content)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minWidth: 380, maxWidth: 540, minHeight: 160, maxHeight: 320)
            .background(
                OrbitPalette.raycastObsidian.code.opacity(0.18),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 0.5)
            )
        }
        .padding(12)
    }
}

// MARK: - Native SwiftUI Wrapping Flow Layout for Context Chips

private struct OrbitMacContextChipFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            totalWidth = max(totalWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(maxWidth, totalWidth), height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

// MARK: - Shared Native Composer Chrome Triggers (Linear Hover Surface + Pointer Affordance)

private struct OrbitMacComposerMenuPill<Content: View>: View {
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            content()
        }
        .padding(.horizontal, 7)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? palette.subtleFill : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
    }
}

private struct OrbitMacComposerAttachIconLabel: View {
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        Image(systemName: "plus")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
            .frame(width: 26, height: 26)
            .background(
                Circle().fill(isHovered ? palette.subtleFill : Color.clear)
            )
            .contentShape(Circle())
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .orbitPointingHandCursor()
            .onHover { isHovered = $0 }
    }
}
