import SwiftUI
import UIKit

/// Custom `UITextView` subclass that intercepts Backspace at caret offset 0
/// so an active inline slash directive (e.g. `/plan`) can be removed directly from the keyboard,
/// and provides hardware keyboard navigation for active autocomplete panels.
final class OrbitComposerUITextView: UITextView {
    var onBackspaceAtStart: (() -> Bool)?
    var onPasteImage: ((UIImage) -> Void)?
    var onLargeTextPaste: ((String) -> Void)?
    var onWindowAttached: ((OrbitComposerUITextView) -> Void)?
    var onLayout: ((OrbitComposerUITextView) -> Void)?
    var isAutocompleteActive: Bool = false
    var onAutocompleteMoveUp: (() -> Void)?
    var onAutocompleteMoveDown: (() -> Void)?
    var onAutocompleteConfirm: (() -> Void)?
    var onAutocompleteDismiss: (() -> Void)?
    var onSubmit: (() -> Void)?

    private static let autocompleteKeyCommands: [UIKeyCommand] = {
        let specs: [(String, Selector)] = [
            (UIKeyCommand.inputUpArrow, #selector(OrbitComposerUITextView.handleAutocompleteUp)),
            (UIKeyCommand.inputDownArrow, #selector(OrbitComposerUITextView.handleAutocompleteDown)),
            ("\r", #selector(OrbitComposerUITextView.handleAutocompleteConfirm)),
            ("\t", #selector(OrbitComposerUITextView.handleAutocompleteConfirm)),
            (UIKeyCommand.inputEscape, #selector(OrbitComposerUITextView.handleAutocompleteDismiss)),
        ]
        return specs.map { input, selector in
            let command = UIKeyCommand(input: input, modifierFlags: [], action: selector)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }()

    private static let submitKeyCommands: [UIKeyCommand] = [
        UIKeyModifierFlags.command,
        UIKeyModifierFlags.control,
    ].map { modifiers in
        let command = UIKeyCommand(
            input: "\r",
            modifierFlags: modifiers,
            action: #selector(OrbitComposerUITextView.handleKeyboardSubmit)
        )
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    private static let shiftReturnNewlineCommand: UIKeyCommand = {
        let command = UIKeyCommand(
            input: "\r",
            modifierFlags: .shift,
            action: #selector(OrbitComposerUITextView.handleShiftReturnNewline)
        )
        command.wantsPriorityOverSystemBehavior = true
        return command
    }()

    override var keyCommands: [UIKeyCommand]? {
        let base = super.keyCommands ?? []
        guard markedTextRange == nil else {
            return base
        }
        if isAutocompleteActive {
            return Self.autocompleteKeyCommands + base
        }
        return [Self.shiftReturnNewlineCommand] + Self.submitKeyCommands + base
    }

    @objc private func handleShiftReturnNewline() {
        insertText("\n")
    }

    @objc private func handleKeyboardSubmit() {
        onSubmit?()
    }

    @objc private func handleAutocompleteUp() {
        onAutocompleteMoveUp?()
    }

    @objc private func handleAutocompleteDown() {
        onAutocompleteMoveDown?()
    }

    @objc private func handleAutocompleteConfirm() {
        onAutocompleteConfirm?()
    }

    @objc private func handleAutocompleteDismiss() {
        onAutocompleteDismiss?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindowAttached?(self) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?(self)
    }

    override func deleteBackward() {
        if selectedRange.location == 0,
           selectedRange.length == 0,
           markedTextRange == nil,
           onBackspaceAtStart?() == true {
            return
        }
        super.deleteBackward()
    }

    override func paste(_ sender: Any?) {
        let pb = UIPasteboard.general
        if let image = pb.image, pb.string == nil {
            onPasteImage?(image)
            return
        }
        if let pastedString = pb.string, OrbitComposerLogic.isLargeTextPaste(pastedString) {
            onLargeTextPaste?(pastedString)
            return
        }
        super.paste(sender)
    }
}

/// Native multi-line `UITextView` wrapper supporting first-line inline indentation
/// (for active directives like `/plan`), reliable cursor offset tracking for `@` / `/`,
/// IME composition safety, and 1..6 line auto-sizing.
struct ComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var cursorOffset: Int
    var draftScope: String = ""
    let focusNonce: Int
    let blurNonce: Int
    let firstLineHeadIndent: CGFloat
    let textColor: UIColor
    let tintColor: UIColor
    var maxLines: Int = 6
    var customMaxHeight: CGFloat? = nil
    var cursorIsUtf16: Bool = false
    var isAutocompleteActive: Bool = false
    var enterToSend: Bool = true
    let onBackspaceAtStart: () -> Bool
    var onFocusChanged: ((Bool) -> Void)? = nil
    var onPasteImage: ((UIImage) -> Void)? = nil
    var onLargeTextPaste: ((String) -> Void)? = nil
    var onAutocompleteMoveUp: (() -> Void)? = nil
    var onAutocompleteMoveDown: (() -> Void)? = nil
    var onAutocompleteConfirm: (() -> Void)? = nil
    var onAutocompleteDismiss: (() -> Void)? = nil
    var onSubmit: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static let baseBodyPointSize: CGFloat = 15
    static let maxScaledBodyPointSize: CGFloat = 28
    static let bodyFont: UIFont = .systemFont(ofSize: baseBodyPointSize, weight: .regular)
    static let lineSpacing: CGFloat = 4

    static func scaledBodyFont(for traitCollection: UITraitCollection? = nil) -> UIFont {
        let base = UIFont.systemFont(ofSize: baseBodyPointSize, weight: .regular)
        return UIFontMetrics(forTextStyle: .body).scaledFont(
            for: base,
            maximumPointSize: maxScaledBodyPointSize,
            compatibleWith: traitCollection
        )
    }

    private func resolvedMaxHeight(for font: UIFont) -> CGFloat {
        let singleLine = ceil(font.lineHeight) + 8
        let cap = ceil((font.lineHeight + Self.lineSpacing) * CGFloat(max(1, maxLines))) + 6
        if let customMaxHeight {
            return min(cap, max(singleLine, customMaxHeight))
        }
        return cap
    }

    static func inlineDirectiveIndent(
        for directive: OrbitSlashDirective?,
        traitCollection: UITraitCollection? = nil
    ) -> CGFloat {
        guard let directive else { return 0 }
        let font = scaledBodyFont(for: traitCollection)
        let labelWidth = (directive.rawValue as NSString)
            .size(withAttributes: [.font: font])
            .width
        // 15pt icon + 6pt gap + directive text + 8pt breathing gap before text/caret
        return ceil(15 + 6 + labelWidth + 8)
    }

    static func makeTypingAttributes(
        indent: CGFloat,
        textColor: UIColor,
        font: UIFont? = nil
    ) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.firstLineHeadIndent = indent
        return [
            .font: font ?? scaledBodyFont(),
            .foregroundColor: textColor,
            .paragraphStyle: style,
        ]
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> OrbitComposerUITextView {
        let view = OrbitComposerUITextView(usingTextLayoutManager: false)
        let activeFont = Self.scaledBodyFont(for: view.traitCollection)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = activeFont
        view.adjustsFontForContentSizeCategory = true
        view.textColor = textColor
        view.tintColor = tintColor
        view.textContainerInset = UIEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.autocorrectionType = .default
        view.returnKeyType = enterToSend ? .send : .default
        view.enablesReturnKeyAutomatically = false
        view.showsVerticalScrollIndicator = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityLabel = OrbitL10n.tr("Prompt input")
        view.accessibilityIdentifier = "orbit.composer.textView"
        // Enable first-class Apple Pencil (USB-C) Scribble handwriting on iPhone Duo & iPad
        // while dismissing overlapping autocomplete popovers when a Scribble stroke starts.
        view.addInteraction(UIScribbleInteraction(delegate: context.coordinator))

        let resolvedCG = textColor.resolvedColor(with: view.traitCollection).cgColor
        let attrs = Self.makeTypingAttributes(
            indent: firstLineHeadIndent,
            textColor: textColor,
            font: activeFont
        )
        view.typingAttributes = attrs
        if !text.isEmpty {
            view.attributedText = NSAttributedString(string: text, attributes: attrs)
        }
        view.isAutocompleteActive = isAutocompleteActive
        view.onBackspaceAtStart = onBackspaceAtStart
        view.onPasteImage = onPasteImage
        view.onLargeTextPaste = onLargeTextPaste
        view.onAutocompleteMoveUp = onAutocompleteMoveUp
        view.onAutocompleteMoveDown = onAutocompleteMoveDown
        let coordinator = context.coordinator
        view.onAutocompleteConfirm = { [weak coordinator, weak view] in
            if let view {
                coordinator?.flushLiveTextIfNeeded(from: view)
            }
            coordinator?.parent.onAutocompleteConfirm?()
        }
        view.onAutocompleteDismiss = onAutocompleteDismiss
        view.onSubmit = { [weak coordinator, weak view] in
            if let view {
                coordinator?.flushLiveTextIfNeeded(from: view)
            }
            coordinator?.parent.onSubmit?()
        }
        context.coordinator.lastDraftScope = draftScope
        context.coordinator.lastAppliedIndent = firstLineHeadIndent
        context.coordinator.lastAppliedCGColor = resolvedCG
        context.coordinator.lastAppliedFontPointSize = activeFont.pointSize
        context.coordinator.lastContentSizeCategory = view.traitCollection.preferredContentSizeCategory
        context.coordinator.lastDynamicTypeSize = dynamicTypeSize
        context.coordinator.lastResolvedMaxHeight = resolvedMaxHeight(for: activeFont)
        view.onWindowAttached = { [weak coordinator] view in
            coordinator?.scheduleResponderUpdate(for: view)
        }
        view.onLayout = { [weak coordinator] view in
            guard let coordinator,
                  view.bounds.width.isFinite,
                  view.bounds.width > 0,
                  abs(view.bounds.width - coordinator.lastLayoutWidth) > 0.5 else { return }
            coordinator.scheduleLayoutUpdate(for: view)
        }
        return view
    }

    func updateUIView(_ uiView: OrbitComposerUITextView, context: Context) {
        context.coordinator.parent = self
        uiView.isAutocompleteActive = isAutocompleteActive
        uiView.onBackspaceAtStart = onBackspaceAtStart
        uiView.onPasteImage = onPasteImage
        uiView.onLargeTextPaste = onLargeTextPaste
        let coordinator = context.coordinator
        uiView.onAutocompleteMoveUp = onAutocompleteMoveUp
        uiView.onAutocompleteMoveDown = onAutocompleteMoveDown
        uiView.onAutocompleteConfirm = { [weak coordinator, weak uiView] in
            if let uiView {
                coordinator?.flushLiveTextIfNeeded(from: uiView)
            }
            coordinator?.parent.onAutocompleteConfirm?()
        }
        uiView.onAutocompleteDismiss = onAutocompleteDismiss
        uiView.onSubmit = { [weak coordinator, weak uiView] in
            if let uiView {
                coordinator?.flushLiveTextIfNeeded(from: uiView)
            }
            coordinator?.parent.onSubmit?()
        }

        let targetReturnKeyType: UIReturnKeyType = enterToSend ? .send : .default
        if uiView.returnKeyType != targetReturnKeyType {
            uiView.returnKeyType = targetReturnKeyType
            if uiView.isFirstResponder {
                uiView.reloadInputViews()
            }
        }

        let localizedLabel = OrbitL10n.tr("Prompt input")
        if uiView.accessibilityLabel != localizedLabel {
            uiView.accessibilityLabel = localizedLabel
        }
        if uiView.tintColor != tintColor {
            uiView.tintColor = tintColor
        }

        context.coordinator.scheduleResponderUpdate(for: uiView)

        let scopeChanged = context.coordinator.lastDraftScope != draftScope
        if scopeChanged {
            context.coordinator.lastDraftScope = draftScope
            if uiView.markedTextRange != nil {
                context.coordinator.isUpdatingProgrammatically = true
                uiView.unmarkText()
                context.coordinator.isUpdatingProgrammatically = false
            }
        }

        // Never overwrite attributedText while Chinese/Japanese IME composition or Apple Pencil Scribble is active
        guard uiView.markedTextRange == nil, !context.coordinator.isScribbleWriting else { return }

        let activeFont = Self.scaledBodyFont(for: uiView.traitCollection)
        let maxHeight = resolvedMaxHeight(for: activeFont)
        let resolvedCG = textColor.resolvedColor(with: uiView.traitCollection).cgColor
        let textChanged = scopeChanged || uiView.text != text
        let indentChanged = abs(context.coordinator.lastAppliedIndent - firstLineHeadIndent) > 0.25
        let colorChanged = context.coordinator.lastAppliedCGColor != resolvedCG
        let categoryChanged = context.coordinator.lastContentSizeCategory != uiView.traitCollection.preferredContentSizeCategory
            || context.coordinator.lastDynamicTypeSize != dynamicTypeSize
        let fontChanged = categoryChanged
            || abs(context.coordinator.lastAppliedFontPointSize - activeFont.pointSize) > 0.1
        let maxHeightChanged = abs(context.coordinator.lastResolvedMaxHeight - maxHeight) > 0.5

        guard textChanged || indentChanged || colorChanged || fontChanged else {
            if maxHeightChanged {
                context.coordinator.lastResolvedMaxHeight = maxHeight
                updateScrollEnabledAndIntrinsicHeightIfNeeded(uiView, coordinator: context.coordinator, font: activeFont)
            }
            return
        }

        let attrs = Self.makeTypingAttributes(
            indent: firstLineHeadIndent,
            textColor: textColor,
            font: activeFont
        )

        context.coordinator.isUpdatingProgrammatically = true
        defer { context.coordinator.isUpdatingProgrammatically = false }

        let prevRange = uiView.selectedRange
        if textChanged {
            uiView.typingAttributes = attrs
            uiView.attributedText = NSAttributedString(string: text, attributes: attrs)
            uiView.typingAttributes = attrs
            let utf16Len = (text as NSString).length
            let targetLoc = cursorIsUtf16
                ? min(max(0, cursorOffset), utf16Len)
                : Self.utf16Location(fromStringOffset: cursorOffset, in: text)
            uiView.selectedRange = NSRange(location: targetLoc, length: 0)
        } else {
            // Apply attribute-only changes (theme, indent, Dynamic Type) via textStorage to preserve undo history.
            let storageLength = uiView.textStorage.length
            if storageLength > 0 {
                uiView.textStorage.beginEditing()
                uiView.textStorage.addAttributes(attrs, range: NSRange(location: 0, length: storageLength))
                uiView.textStorage.endEditing()
            } else if fontChanged {
                uiView.font = activeFont
            }
            uiView.typingAttributes = attrs
            let clampedLoc = min(prevRange.location, storageLength)
            let clampedLen = min(prevRange.length, max(0, storageLength - clampedLoc))
            if uiView.selectedRange.location != clampedLoc || uiView.selectedRange.length != clampedLen {
                uiView.selectedRange = NSRange(location: clampedLoc, length: clampedLen)
            }
        }

        context.coordinator.lastDraftScope = draftScope
        context.coordinator.lastAppliedIndent = firstLineHeadIndent
        context.coordinator.lastAppliedCGColor = resolvedCG
        context.coordinator.lastAppliedFontPointSize = activeFont.pointSize
        context.coordinator.lastContentSizeCategory = uiView.traitCollection.preferredContentSizeCategory
        context.coordinator.lastDynamicTypeSize = dynamicTypeSize
        context.coordinator.lastResolvedMaxHeight = maxHeight
        updateScrollEnabledAndIntrinsicHeightIfNeeded(uiView, coordinator: context.coordinator, font: activeFont)
    }

    private func updateScrollEnabledAndIntrinsicHeightIfNeeded(
        _ uiView: OrbitComposerUITextView,
        coordinator: Coordinator,
        font: UIFont? = nil
    ) {
        let width = uiView.bounds.width
        guard width.isFinite, width > 0 else { return }
        coordinator.lastLayoutWidth = width
        let activeFont = font ?? Self.scaledBodyFont(for: uiView.traitCollection)
        let minHeight = ceil(activeFont.lineHeight) + 4
        let maxHeight = resolvedMaxHeight(for: activeFont)
        let rawContentHeight = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let contentHeight = rawContentHeight.isFinite ? rawContentHeight : minHeight
        let needsScroll = uiView.isScrollEnabled
            ? (contentHeight > maxHeight - 1)
            : (contentHeight > maxHeight + 2)
        if uiView.isScrollEnabled != needsScroll {
            uiView.isScrollEnabled = needsScroll
        }
        let clamped = min(max(contentHeight, minHeight), maxHeight)
        if abs(clamped - coordinator.lastIntrinsicHeight) > 0.5 {
            coordinator.lastIntrinsicHeight = clamped
            uiView.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: OrbitComposerUITextView,
        context: Context
    ) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width.isFinite, width > 0 else { return nil }

        let activeFont = Self.scaledBodyFont(for: uiView.traitCollection)
        let minHeight = ceil(activeFont.lineHeight) + 4
        let maxHeight = resolvedMaxHeight(for: activeFont)
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let safeHeight = fitting.height.isFinite ? fitting.height : minHeight
        let clamped = min(max(safeHeight, minHeight), maxHeight)
        return CGSize(width: width, height: clamped)
    }

    private static func stringOffset(fromUtf16Location utf16Loc: Int, in string: String) -> Int {
        let clamped = min(max(0, utf16Loc), string.utf16.count)
        var idx = string.utf16.index(string.utf16.startIndex, offsetBy: clamped)
        while idx > string.utf16.startIndex && idx.samePosition(in: string) == nil {
            idx = string.utf16.index(before: idx)
        }
        if let valid = idx.samePosition(in: string) {
            return string.distance(from: string.startIndex, to: valid)
        }
        return string.count
    }

    private static func utf16Location(fromStringOffset offset: Int, in string: String) -> Int {
        let clamped = min(max(0, offset), string.count)
        let idx = string.index(string.startIndex, offsetBy: clamped)
        return string.utf16.distance(from: string.utf16.startIndex, to: idx)
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIScribbleInteractionDelegate {
        var parent: ComposerTextView
        var lastDraftScope: String
        var isScribbleWriting: Bool = false
        var lastAppliedIndent: CGFloat = 0
        var lastAppliedCGColor: CGColor? = nil
        var lastAppliedFontPointSize: CGFloat = 0
        var lastContentSizeCategory: UIContentSizeCategory = .unspecified
        var lastDynamicTypeSize: DynamicTypeSize? = nil
        var lastIntrinsicHeight: CGFloat = 0
        var lastResolvedMaxHeight: CGFloat = 0
        var lastLayoutWidth: CGFloat = 0
        private var lastHandledFocusNonce: Int = 0
        private var lastHandledBlurNonce: Int
        private var responderUpdateScheduled = false
        private var layoutUpdateScheduled = false
        var isUpdatingProgrammatically: Bool = false

        init(_ parent: ComposerTextView) {
            self.parent = parent
            self.lastDraftScope = parent.draftScope
            self.lastHandledBlurNonce = parent.blurNonce
        }

        func scheduleLayoutUpdate(for view: OrbitComposerUITextView) {
            guard !layoutUpdateScheduled else { return }
            layoutUpdateScheduled = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                self.layoutUpdateScheduled = false
                guard let view, view.window != nil else { return }
                self.parent.updateScrollEnabledAndIntrinsicHeightIfNeeded(view, coordinator: self)
            }
        }

        func scheduleResponderUpdate(for view: OrbitComposerUITextView) {
            guard view.window != nil, !responderUpdateScheduled,
                  parent.focusNonce != lastHandledFocusNonce || parent.blurNonce != lastHandledBlurNonce else {
                return
            }
            responderUpdateScheduled = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                self.responderUpdateScheduled = false
                guard let view, view.window != nil else { return }
                if self.parent.blurNonce != self.lastHandledBlurNonce {
                    self.lastHandledBlurNonce = self.parent.blurNonce
                    self.lastHandledFocusNonce = self.parent.focusNonce
                    if view.isFirstResponder { view.resignFirstResponder() }
                } else if self.parent.focusNonce != self.lastHandledFocusNonce,
                          view.isFirstResponder || view.becomeFirstResponder() {
                    self.lastHandledFocusNonce = self.parent.focusNonce
                }
            }
        }

        func flushLiveTextIfNeeded(from textView: UITextView) {
            guard !isUpdatingProgrammatically, textView.markedTextRange == nil else { return }
            let liveText = textView.text ?? ""
            let nextOffset = parent.cursorIsUtf16
                ? min(max(0, textView.selectedRange.location), liveText.utf16.count)
                : ComposerTextView.stringOffset(
                    fromUtf16Location: textView.selectedRange.location,
                    in: liveText
                )
            if parent.cursorOffset != nextOffset {
                parent.cursorOffset = nextOffset
            }
            if parent.text != liveText {
                parent.text = liveText
            }
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            if text == "\n",
               textView.markedTextRange == nil,
               parent.isAutocompleteActive,
               let confirm = parent.onAutocompleteConfirm {
                flushLiveTextIfNeeded(from: textView)
                confirm()
                return false
            }
            guard OrbitComposerLogic.shouldSubmitOnReturnKey(
                replacementText: text,
                enterToSend: parent.enterToSend,
                hasMarkedText: textView.markedTextRange != nil
            ) else {
                return true
            }
            flushLiveTextIfNeeded(from: textView)
            parent.onSubmit?()
            return false
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            #if DEBUG
            OrbitPerfProbe.shared.record(event: "composer_focus_begin")
            #endif
            parent.onFocusChanged?(true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            #if DEBUG
            OrbitPerfProbe.shared.record(event: "composer_focus_end")
            #endif
            parent.onFocusChanged?(false)
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isUpdatingProgrammatically else { return }
            if textView.markedTextRange != nil {
                return
            }
            let nextText = textView.text ?? ""
            if nextText.isEmpty {
                let attrs = ComposerTextView.makeTypingAttributes(
                    indent: parent.firstLineHeadIndent,
                    textColor: parent.textColor,
                    font: ComposerTextView.scaledBodyFont(for: textView.traitCollection)
                )
                textView.typingAttributes = attrs
            }
            flushLiveTextIfNeeded(from: textView)
            if let tv = textView as? OrbitComposerUITextView {
                scheduleLayoutUpdate(for: tv)
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isUpdatingProgrammatically, textView.markedTextRange == nil else { return }
            let currentText = textView.text ?? ""
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView,
                      textView.isFirstResponder, textView.markedTextRange == nil,
                      (textView.text ?? "") == currentText else { return }
                let nextOffset = self.parent.cursorIsUtf16
                    ? min(max(0, textView.selectedRange.location), currentText.utf16.count)
                    : ComposerTextView.stringOffset(
                        fromUtf16Location: textView.selectedRange.location,
                        in: currentText
                    )
                if self.parent.cursorOffset != nextOffset {
                    self.parent.cursorOffset = nextOffset
                }
            }
        }

        func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool {
            true
        }

        func scribbleInteractionWillBeginWriting(_ interaction: UIScribbleInteraction) {
            isScribbleWriting = true
            if parent.isAutocompleteActive {
                parent.onAutocompleteDismiss?()
            }
        }

        func scribbleInteractionDidFinishWriting(_ interaction: UIScribbleInteraction) {
            isScribbleWriting = false
            if let tv = interaction.view as? OrbitComposerUITextView {
                scheduleLayoutUpdate(for: tv)
            }
        }
    }
}
