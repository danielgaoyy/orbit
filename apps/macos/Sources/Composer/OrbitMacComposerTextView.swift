import AppKit
import OrbitAppleDesign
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
    private var lastAppliedContentFontFamily: String? = nil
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

    /// Updates `font` and `typingAttributes` strictly when `fontSize` or `contentFontFamily`
    /// actually changes (avoiding AppKit text-storage attribute churn and layout invalidation on
    /// every keystroke). Returns `true` when the font changed so callers can force a re-measure.
    @discardableResult
    func applyFontIfNeeded(_ fontSize: CGFloat, contentFontFamily: String? = nil) -> Bool {
        let normalizedFamily = OrbitFontFamilySettings.normalizeFamilyName(contentFontFamily)
        guard abs(fontSize - lastAppliedFontSize) > 0.01 || normalizedFamily != lastAppliedContentFontFamily else {
            return false
        }
        lastAppliedFontSize = fontSize
        lastAppliedContentFontFamily = normalizedFamily
        lastEditWasPureInsertion = false
        lastHighlightedText = ""
        let resolvedFont = OrbitPlatformDensity.resolveNSFont(
            family: normalizedFamily,
            size: fontSize,
            weight: .regular
        )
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
        let baseFont = font ?? OrbitPlatformDensity.resolveNSFont(
            family: lastAppliedContentFontFamily,
            size: resolvedPointSize,
            weight: .regular
        )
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
                let highlightFont = OrbitPlatformDensity.resolveNSFont(
                    family: lastAppliedContentFontFamily,
                    size: baseFont.pointSize,
                    weight: .medium
                )
                let highlightAttrs: [NSAttributedString.Key: Any] = [
                    .font: highlightFont,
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
        // Collapse giant plain-text pastes (>= 60 lines or >= 4800 chars) so multi-thousand-line
        // `⇧⌥⌘V` pastes never stall `@MainActor` text layout.
        if let onLargeTextPasted,
           let pastedString = pb.string(forType: .string),
           Self.shouldCollapseLargePaste(pastedString),
           onLargeTextPasted(pastedString) {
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
