import SwiftUI
import UIKit

/// Custom `UITextView` subclass that intercepts Backspace at caret offset 0
/// so an active inline slash directive (e.g. `/plan`) can be removed directly from the keyboard.
final class OrbitComposerUITextView: UITextView {
    var onBackspaceAtStart: (() -> Bool)?
    var onPasteImage: ((UIImage) -> Void)?
    var onLargeTextPaste: ((String) -> Void)?
    var onWindowAttached: ((OrbitComposerUITextView) -> Void)?
    var onLayout: ((OrbitComposerUITextView) -> Void)?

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
    let focusNonce: Int
    let blurNonce: Int
    let firstLineHeadIndent: CGFloat
    let textColor: UIColor
    let tintColor: UIColor
    var maxLines: Int = 6
    var customMaxHeight: CGFloat? = nil
    let onBackspaceAtStart: () -> Bool
    var onFocusChanged: ((Bool) -> Void)? = nil
    var onPasteImage: ((UIImage) -> Void)? = nil
    var onLargeTextPaste: ((String) -> Void)? = nil

    static let bodyFont: UIFont = .systemFont(ofSize: 15, weight: .regular)
    static let lineSpacing: CGFloat = 4

    private var resolvedMaxHeight: CGFloat {
        let cap = ceil((Self.bodyFont.lineHeight + Self.lineSpacing) * CGFloat(max(1, maxLines))) + 6
        if let customMaxHeight {
            return min(cap, max(ceil(Self.bodyFont.lineHeight) + 8, customMaxHeight))
        }
        return cap
    }

    static func inlineDirectiveIndent(for directive: OrbitSlashDirective?) -> CGFloat {
        guard let directive else { return 0 }
        let labelWidth = (directive.rawValue as NSString)
            .size(withAttributes: [.font: bodyFont])
            .width
        // 15pt icon + 5.5pt gap + directive text + 8pt breathing gap before text/caret
        return ceil(15 + 5.5 + labelWidth + 8)
    }

    static func makeTypingAttributes(indent: CGFloat, textColor: UIColor) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.firstLineHeadIndent = indent
        return [
            .font: bodyFont,
            .foregroundColor: textColor,
            .paragraphStyle: style,
        ]
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> OrbitComposerUITextView {
        let view = OrbitComposerUITextView(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = Self.bodyFont
        view.textColor = textColor
        view.tintColor = tintColor
        view.textContainerInset = UIEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.autocorrectionType = .default
        view.showsVerticalScrollIndicator = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityLabel = "Prompt input"
        view.accessibilityIdentifier = "orbit.composer.textView"

        let resolvedCG = textColor.resolvedColor(with: view.traitCollection).cgColor
        let attrs = Self.makeTypingAttributes(indent: firstLineHeadIndent, textColor: textColor)
        view.typingAttributes = attrs
        if !text.isEmpty {
            view.attributedText = NSAttributedString(string: text, attributes: attrs)
        }
        view.onBackspaceAtStart = onBackspaceAtStart
        view.onPasteImage = onPasteImage
        view.onLargeTextPaste = onLargeTextPaste
        context.coordinator.lastAppliedIndent = firstLineHeadIndent
        context.coordinator.lastAppliedCGColor = resolvedCG
        let coordinator = context.coordinator
        view.onWindowAttached = { [weak coordinator] view in
            coordinator?.scheduleResponderUpdate(for: view)
        }
        view.onLayout = { [weak coordinator] view in
            guard let coordinator,
                  abs(view.bounds.width - coordinator.lastLayoutWidth) > 0.5 else { return }
            coordinator.parent.updateScrollEnabledAndIntrinsicHeightIfNeeded(view, coordinator: coordinator)
        }
        return view
    }

    func updateUIView(_ uiView: OrbitComposerUITextView, context: Context) {
        context.coordinator.parent = self
        uiView.onBackspaceAtStart = onBackspaceAtStart
        uiView.onPasteImage = onPasteImage
        uiView.onLargeTextPaste = onLargeTextPaste
        uiView.tintColor = tintColor

        context.coordinator.scheduleResponderUpdate(for: uiView)

        // Never overwrite attributedText while Chinese/Japanese IME composition is active
        guard uiView.markedTextRange == nil else { return }

        let resolvedCG = textColor.resolvedColor(with: uiView.traitCollection).cgColor
        let textChanged = uiView.text != text
        let indentChanged = abs(context.coordinator.lastAppliedIndent - firstLineHeadIndent) > 0.25
        let colorChanged = context.coordinator.lastAppliedCGColor != resolvedCG
        let maxHeightChanged = abs(context.coordinator.lastResolvedMaxHeight - resolvedMaxHeight) > 0.5

        let attrs = Self.makeTypingAttributes(indent: firstLineHeadIndent, textColor: textColor)
        if text.isEmpty && (textChanged || indentChanged || colorChanged) {
            uiView.typingAttributes = attrs
        }

        if !textChanged && !indentChanged && !colorChanged {
            if maxHeightChanged {
                context.coordinator.lastResolvedMaxHeight = resolvedMaxHeight
                updateScrollEnabledAndIntrinsicHeightIfNeeded(uiView, coordinator: context.coordinator)
            }
            return
        }

        context.coordinator.isUpdatingProgrammatically = true
        defer { context.coordinator.isUpdatingProgrammatically = false }

        let prevRange = uiView.selectedRange
        uiView.typingAttributes = attrs
        uiView.attributedText = NSAttributedString(string: text, attributes: attrs)
        uiView.typingAttributes = attrs

        let utf16Len = (text as NSString).length
        let targetLoc: Int
        if textChanged {
            targetLoc = Self.utf16Location(fromStringOffset: cursorOffset, in: text)
        } else {
            targetLoc = min(prevRange.location, utf16Len)
        }
        let targetLen = textChanged ? 0 : min(prevRange.length, max(0, utf16Len - targetLoc))
        uiView.selectedRange = NSRange(location: targetLoc, length: targetLen)

        context.coordinator.lastAppliedIndent = firstLineHeadIndent
        context.coordinator.lastAppliedCGColor = resolvedCG
        context.coordinator.lastResolvedMaxHeight = resolvedMaxHeight
        updateScrollEnabledAndIntrinsicHeightIfNeeded(uiView, coordinator: context.coordinator)
    }

    private func updateScrollEnabledAndIntrinsicHeightIfNeeded(
        _ uiView: OrbitComposerUITextView,
        coordinator: Coordinator
    ) {
        let width = uiView.bounds.width
        guard width > 0 else { return }
        coordinator.lastLayoutWidth = width
        let minHeight = ceil(Self.bodyFont.lineHeight) + 4
        let maxHeight = resolvedMaxHeight
        let contentHeight = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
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
        guard width > 0 else { return nil }

        let minHeight = ceil(Self.bodyFont.lineHeight) + 4
        let maxHeight = resolvedMaxHeight
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let clamped = min(max(fitting.height, minHeight), maxHeight)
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

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextView
        var lastAppliedIndent: CGFloat = 0
        var lastAppliedCGColor: CGColor? = nil
        var lastIntrinsicHeight: CGFloat = 0
        var lastResolvedMaxHeight: CGFloat = 0
        var lastLayoutWidth: CGFloat = 0
        private var lastHandledFocusNonce: Int = 0
        private var lastHandledBlurNonce: Int
        private var responderUpdateScheduled = false
        var isUpdatingProgrammatically: Bool = false

        init(_ parent: ComposerTextView) {
            self.parent = parent
            self.lastHandledBlurNonce = parent.blurNonce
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
                    textColor: parent.textColor
                )
                textView.typingAttributes = attrs
            }
            DispatchQueue.main.async {
                guard textView.markedTextRange == nil, (textView.text ?? "") == nextText else { return }
                let nextOffset = ComposerTextView.stringOffset(
                    fromUtf16Location: textView.selectedRange.location,
                    in: nextText
                )
                if self.parent.cursorOffset != nextOffset {
                    self.parent.cursorOffset = nextOffset
                }
                if self.parent.text != nextText {
                    self.parent.text = nextText
                }
                if let tv = textView as? OrbitComposerUITextView {
                    self.parent.updateScrollEnabledAndIntrinsicHeightIfNeeded(tv, coordinator: self)
                }
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isUpdatingProgrammatically, textView.markedTextRange == nil else { return }
            let currentText = textView.text ?? ""
            DispatchQueue.main.async {
                guard textView.isFirstResponder, textView.markedTextRange == nil,
                      (textView.text ?? "") == currentText else { return }
                let nextOffset = ComposerTextView.stringOffset(
                    fromUtf16Location: textView.selectedRange.location,
                    in: currentText
                )
                if self.parent.cursorOffset != nextOffset {
                    self.parent.cursorOffset = nextOffset
                }
            }
        }
    }
}
