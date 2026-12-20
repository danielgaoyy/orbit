import SwiftUI
import UIKit

// MARK: - Inline Code / Math Rounded Pill Renderer (TextKit 1)

extension NSAttributedString.Key {
    static let orbitInlinePill = OrbitInlineCodeTextLogic.attributeKey
}

final class OrbitInlinePillStyle: NSObject {
    let color: UIColor
    let cornerRadius: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat

    init(
        color: UIColor,
        cornerRadius: CGFloat = 4,
        horizontalPadding: CGFloat = 2,
        verticalPadding: CGFloat = 2
    ) {
        self.color = color
        self.cornerRadius = cornerRadius
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? OrbitInlinePillStyle else { return false }
        return color.isEqual(other.color)
            && cornerRadius == other.cornerRadius
            && horizontalPadding == other.horizontalPadding
            && verticalPadding == other.verticalPadding
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(color)
        hasher.combine(cornerRadius)
        hasher.combine(horizontalPadding)
        hasher.combine(verticalPadding)
        return hasher.finalize()
    }
}

/// TextKit 1 layout manager that draws tight, rounded per-line backgrounds for `.orbitInlinePill`
/// runs. Unlike standard `NSAttributedString.Key.backgroundColor`, this anchors every segment to
/// actual laid-out glyph positions so wrapped inline code inside indented list items never bleeds
/// into the `headIndent` bullet gutter, skips trailing soft-wrap spaces, and leaves vertical
/// breathing room between stacked wrapped lines.
private final class OrbitInlinePillLayoutManager: NSLayoutManager {
    /// Set by `OrbitSelectableTextView` on content sync so plain prose, prompts, thinking text,
    /// code blocks, and line-number gutters skip `.orbitInlinePill` attribute enumeration in O(1).
    var hasInlinePills: Bool = false

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard hasInlinePills,
              let storage = textStorage,
              storage.length > 0,
              glyphsToShow.length > 0,
              let ctx = UIGraphicsGetCurrentContext() else {
            return
        }
        let nsString = storage.string as NSString
        let visibleCharRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard visibleCharRange.length > 0 else { return }
        var saved = false

        storage.enumerateAttribute(.orbitInlinePill, in: visibleCharRange, options: []) { value, attrCharRange, _ in
            guard let style = value as? OrbitInlinePillStyle, attrCharRange.length > 0 else { return }
            let runGlyphRange = glyphRange(forCharacterRange: attrCharRange, actualCharacterRange: nil)
            guard runGlyphRange.length > 0 else { return }
            let visibleRunGlyphs = NSIntersectionRange(runGlyphRange, glyphsToShow)
            guard visibleRunGlyphs.length > 0 else { return }

            enumerateLineFragments(forGlyphRange: visibleRunGlyphs) { lineRect, lineUsedRect, textContainer, lineGlyphRange, _ in
                var segRange = NSIntersectionRange(runGlyphRange, lineGlyphRange)
                guard segRange.length > 0 else { return }

                let isWrappedContinuation = segRange.location > runGlyphRange.location
                let continuesOntoNextLine = NSMaxRange(segRange) < NSMaxRange(runGlyphRange)

                // Trim control/null glyphs and soft-wrap trailing whitespace so wrapped runs never
                // paint an orphaned grey tail past the last visible character on the line.
                while segRange.length > 0 {
                    let lastGlyph = NSMaxRange(segRange) - 1
                    let prop = self.propertyForGlyph(at: lastGlyph)
                    if prop.contains(.controlCharacter) || prop.contains(.null) {
                        segRange.length -= 1
                        continue
                    }
                    let charIdx = self.characterIndexForGlyph(at: lastGlyph)
                    if charIdx < nsString.length {
                        let ch = nsString.character(at: charIdx)
                        let isNewline = (ch == 0x0A || ch == 0x0D)
                        let isSoftWrapSpace = continuesOntoNextLine && (ch == 0x20 || ch == 0x09)
                        if isNewline || isSoftWrapSpace {
                            segRange.length -= 1
                            continue
                        }
                    }
                    break
                }

                // Trim leading control/null glyphs and any soft-wrap space on continuation lines.
                while segRange.length > 0 {
                    let firstGlyph = segRange.location
                    let prop = self.propertyForGlyph(at: firstGlyph)
                    if prop.contains(.controlCharacter) || prop.contains(.null) {
                        segRange.location += 1
                        segRange.length -= 1
                        continue
                    }
                    let charIdx = self.characterIndexForGlyph(at: firstGlyph)
                    if charIdx < nsString.length {
                        let ch = nsString.character(at: charIdx)
                        let isNewline = (ch == 0x0A || ch == 0x0D)
                        let isLeadingWrapSpace = isWrappedContinuation && (ch == 0x20 || ch == 0x09)
                        if isNewline || isLeadingWrapSpace {
                            segRange.location += 1
                            segRange.length -= 1
                            continue
                        }
                    }
                    break
                }

                guard segRange.length > 0 else { return }

                let firstLoc = self.location(forGlyphAt: segRange.location)
                let lineOriginX = lineRect.minX
                let startLocX = lineOriginX + firstLoc.x
                let isAtLineStart = segRange.location == lineGlyphRange.location

                let endGlyph = NSMaxRange(segRange)
                let rawMinX: CGFloat
                let rawMaxX: CGFloat
                if endGlyph < NSMaxRange(lineGlyphRange) {
                    let nextProp = self.propertyForGlyph(at: endGlyph)
                    let nextIsControl = nextProp.contains(.controlCharacter) || nextProp.contains(.null)
                    if nextIsControl {
                        // Followed by a hard newline: end flush with the line's used glyph edge.
                        rawMinX = max(startLocX, lineUsedRect.minX)
                        rawMaxX = min(lineUsedRect.maxX, textContainer.size.width)
                    } else {
                        let nextLocX = lineOriginX + self.location(forGlyphAt: endGlyph).x
                        if nextLocX > startLocX {
                            // LTR fast path: skips redundant `boundingRect(forGlyphRange:in:)` call.
                            rawMinX = startLocX
                            rawMaxX = nextLocX
                        } else {
                            // RTL / BiDi fallback: compute exact glyph bounds clamped to used line.
                            let glyphBounds = self.boundingRect(forGlyphRange: segRange, in: textContainer)
                            rawMinX = max(glyphBounds.minX, lineUsedRect.minX)
                            rawMaxX = min(glyphBounds.maxX, lineUsedRect.maxX)
                        }
                    }
                } else {
                    let glyphBounds = self.boundingRect(forGlyphRange: segRange, in: textContainer)
                    rawMinX = max(startLocX, lineUsedRect.minX)
                    rawMaxX = min(max(glyphBounds.maxX, lineUsedRect.maxX), textContainer.size.width)
                }

                guard rawMaxX > rawMinX else { return }

                let firstCharIdx = min(self.characterIndexForGlyph(at: segRange.location), storage.length - 1)
                let runFont = (storage.attribute(.font, at: firstCharIdx, effectiveRange: nil) as? UIFont)
                    ?? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                let baselineY = lineRect.minY + firstLoc.y
                let unclampedTop = baselineY - runFont.ascender - style.verticalPadding
                let unclampedBottom = baselineY - runFont.descender + style.verticalPadding
                let minTop = lineRect.minY + 0.25
                let maxBottom = max(minTop + 1, lineRect.maxY - 0.75)
                let pillTop = max(minTop, unclampedTop)
                let pillBottom = min(maxBottom, unclampedBottom)
                guard pillBottom > pillTop else { return }

                let maxContainerWidth = textContainer.size.width.isFinite && textContainer.size.width > 0
                    ? textContainer.size.width
                    : rawMaxX + style.horizontalPadding
                // Preserve clean left margin alignment: never spill past x = 0 or into a list item's
                // hanging-indent bullet gutter.
                let lineAnchorX = isAtLineStart ? max(startLocX, lineUsedRect.minX) : lineUsedRect.minX
                let leftFloor = max(0, lineAnchorX - style.horizontalPadding)
                let pillMinX = max(leftFloor, rawMinX - style.horizontalPadding)
                let pillMaxX = min(maxContainerWidth, rawMaxX + style.horizontalPadding)
                guard pillMaxX > pillMinX else { return }

                let rect = CGRect(
                    x: origin.x + pillMinX,
                    y: origin.y + pillTop,
                    width: pillMaxX - pillMinX,
                    height: pillBottom - pillTop
                )
                if !saved {
                    ctx.saveGState()
                    saved = true
                }
                style.color.setFill()
                let radius = min(style.cornerRadius, min(rect.width, rect.height) * 0.5)
                let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.addPath(path)
                ctx.fillPath()
            }
        }
        if saved {
            ctx.restoreGState()
        }
    }
}

private final class OrbitSelectableUITextView: UITextView {
    let pillLayoutManager: OrbitInlinePillLayoutManager

    init(frame: CGRect, textContainer: NSTextContainer, pillLayoutManager: OrbitInlinePillLayoutManager) {
        self.pillLayoutManager = pillLayoutManager
        super.init(frame: frame, textContainer: textContainer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func copy(_ sender: Any?) {
        let sel = selectedRange
        if sel.length > 0, let attributed = attributedText {
            let normalized = OrbitInlineCodeTextLogic.plainTextNormalizingInlinePills(in: attributed, range: sel)
            let raw = (attributed.string as NSString).substring(with: NSIntersectionRange(sel, NSRange(location: 0, length: attributed.length)))
            if normalized != raw {
                UIPasteboard.general.string = normalized
                return
            }
        }
        super.copy(sender)
    }
}

/// Bounded main-actor reuse pool for `OrbitSelectableUITextView` + shared TextKit 1 measurement stack.
/// SwiftUI `LazyVStack` tears down and rebuilds `UIViewRepresentable` rows during rapid scrolling and
/// scrollbar thumb scrubbing; recycling configured TextKit 1 text views cuts mount+layout cost by ~6×.
@MainActor
private final class OrbitSelectableTextViewPool {
    static let shared = OrbitSelectableTextViewPool()

    private static let maxPoolSize = 28
    private static let emptyAttributed = NSAttributedString()
    private static let unboundedExtent: CGFloat = 10_000_000

    private var pool: [OrbitSelectableUITextView] = []
    private var lastKnownProseWidth: CGFloat = 358
    private var observers: [NSObjectProtocol] = []

    // Shared scratch stack for cold `sizeThatFits` measurements (avoids 3 ObjC allocations per miss).
    private let measureStorage = NSTextStorage()
    private let measureLayoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.usesFontLeading = true
        return lm
    }()
    private let measureContainer: NSTextContainer = {
        let tc = NSTextContainer(size: CGSize(width: 358, height: 10_000_000))
        tc.lineFragmentPadding = 0
        return tc
    }()

    private init() {
        pool.reserveCapacity(Self.maxPoolSize)
        measureLayoutManager.addTextContainer(measureContainer)
        measureStorage.addLayoutManager(measureLayoutManager)

        let center = NotificationCenter.default
        let memObs = center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.drain() }
        }
        let bgObs = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.drain() }
        }
        observers = [memObs, bgObs]
    }

    func recordObservedWidth(_ width: CGFloat) {
        guard width.isFinite, width >= 120, width <= 2000 else { return }
        lastKnownProseWidth = width
    }

    func dequeue() -> OrbitSelectableUITextView {
        while let reused = pool.popLast() {
            // Never hand SwiftUI a view still attached to an outgoing PlatformViewHost or window.
            guard reused.superview == nil, reused.window == nil else { continue }
            reused.textContainer.size = CGSize(width: lastKnownProseWidth, height: Self.unboundedExtent)
            return reused
        }
        let storage = NSTextStorage()
        let layoutManager = OrbitInlinePillLayoutManager()
        layoutManager.usesFontLeading = true
        let container = NSTextContainer(size: CGSize(width: lastKnownProseWidth, height: Self.unboundedExtent))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        let view = OrbitSelectableUITextView(
            frame: CGRect(x: 0, y: 0, width: lastKnownProseWidth, height: 1),
            textContainer: container,
            pillLayoutManager: layoutManager
        )
        view.isEditable = false
        view.isScrollEnabled = false
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.dataDetectorTypes = []
        view.linkTextAttributes = [:]
        view.adjustsFontForContentSizeCategory = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func recycle(_ view: OrbitSelectableUITextView) {
        if view.isFirstResponder {
            view.resignFirstResponder()
        }
        view.delegate = nil
        view.selectedTextRange = nil
        view.pillLayoutManager.hasInlinePills = false
        view.textStorage.setAttributedString(Self.emptyAttributed)
        view.textContainer.maximumNumberOfLines = 0
        view.textContainer.lineBreakMode = .byWordWrapping
        view.linkTextAttributes = [:]
        view.overrideUserInterfaceStyle = .unspecified
        view.isHidden = false
        view.alpha = 1
        // Defer returning the view to the pool past the current SwiftUI teardown commit so a
        // same-transaction `makeUIView` never reparents a UIView still owned by an outgoing host.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard view.superview == nil, view.window == nil else { return }
                guard self.pool.count < Self.maxPoolSize else { return }
                guard !self.pool.contains(where: { $0 === view }) else { return }
                self.pool.append(view)
            }
        }
    }

    func measure(
        _ text: NSAttributedString,
        constrainedWidth: CGFloat?,
        maxLines: Int,
        stretchesToWidth: Bool
    ) -> CGSize {
        guard text.length > 0 else {
            return CGSize(width: stretchesToWidth ? (constrainedWidth ?? 1) : 1, height: 1)
        }
        let containerWidth = constrainedWidth ?? Self.unboundedExtent
        measureContainer.size = CGSize(width: containerWidth, height: Self.unboundedExtent)
        measureContainer.maximumNumberOfLines = maxLines
        measureContainer.lineBreakMode = maxLines > 0 ? .byTruncatingTail : .byWordWrapping
        measureStorage.setAttributedString(text)
        measureLayoutManager.ensureLayout(for: measureContainer)
        let used = measureLayoutManager.usedRect(for: measureContainer)
        // Release reference to potentially large attributed string immediately after measuring.
        measureStorage.setAttributedString(Self.emptyAttributed)
        let height = max(1, ceil(used.height))
        if let safeProposed = constrainedWidth {
            if stretchesToWidth {
                return CGSize(width: safeProposed, height: height)
            }
            let tightWidth = min(safeProposed, max(1, ceil(used.width) + 2))
            return CGSize(width: tightWidth, height: height)
        }
        return CGSize(width: max(1, ceil(used.width) + 2), height: height)
    }

    func drain() {
        pool.removeAll(keepingCapacity: false)
    }
}

private func orbitContainsInlinePillAttribute(_ text: NSAttributedString) -> Bool {
    guard text.length > 0 else { return false }
    var found = false
    text.enumerateAttribute(.orbitInlinePill, in: NSRange(location: 0, length: text.length), options: []) { value, _, stop in
        if value != nil {
            found = true
            stop.pointee = true
        }
    }
    return found
}

// MARK: - Native Auto-Sizing Selectable TextView (Genuine iOS Range Selection)

struct OrbitSelectableTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    var stretchesToProposedWidth: Bool = true
    var maxLines: Int = 0
    var isDarkAppearance: Bool = false
    var linkColor: UIColor = .label
    var workspaceCwd: String? = nil
    var onQuoteSelection: ((String) -> Void)? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil
    var onOpenMathLightbox: ((OrbitLightboxContent) -> Void)? = nil
    var cacheKey: String? = nil
    var isStreaming: Bool = false
    var isSelectable: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = OrbitSelectableTextViewPool.shared.dequeue()
        view.isSelectable = isSelectable
        view.isUserInteractionEnabled = isSelectable
        view.tintColor = linkColor
        // Preserve per-run foreground colors & underlines (e.g., sky-blue inline math links vs prose links).
        view.linkTextAttributes = [:]
        view.delegate = context.coordinator
        view.setContentHuggingPriority(stretchesToProposedWidth ? .defaultLow : .required, for: .horizontal)
        syncContentIfNeeded(on: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        uiView.setContentHuggingPriority(stretchesToProposedWidth ? .defaultLow : .required, for: .horizontal)
        syncContentIfNeeded(on: uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        coordinator.lastAttributedText = nil
        coordinator.lastCacheKey = nil
        coordinator.lastMeasuredText = nil
        coordinator.lastMeasurement = nil
        if let pooled = uiView as? OrbitSelectableUITextView {
            OrbitSelectableTextViewPool.shared.recycle(pooled)
        } else {
            uiView.delegate = nil
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let coordinator = context.coordinator
        coordinator.parent = self

        let measurementWidth = proposal.width.flatMap { $0.isFinite && $0 > 1 ? $0 : nil }
        if let measurementWidth, stretchesToProposedWidth {
            OrbitSelectableTextViewPool.shared.recordObservedWidth(measurementWidth)
            if abs(uiView.textContainer.size.width - measurementWidth) > 0.5 && uiView.bounds.width <= 1 {
                uiView.textContainer.size = CGSize(width: measurementWidth, height: 10_000_000)
            }
        }
        let roundedWidth = measurementWidth.map { Int(($0 * 4).rounded()) }
        let contentSizeCategory = uiView.traitCollection.preferredContentSizeCategory
        let layoutDirection = uiView.effectiveUserInterfaceLayoutDirection

        if let prevText = coordinator.lastMeasuredText,
           prevText === attributedText,
           let cached = coordinator.lastMeasurement,
           cached.roundedWidth == roundedWidth,
           cached.maxLines == maxLines,
           cached.stretchesToWidth == stretchesToProposedWidth,
           cached.contentSizeCategory == contentSizeCategory,
           cached.layoutDirection == layoutDirection {
            if let safeProposed = measurementWidth, stretchesToProposedWidth {
                return CGSize(width: safeProposed, height: cached.size.height)
            }
            return cached.size
        }

        let identity: OrbitStyledTextCache.TextMeasureIdentity
        if let cacheKey, !cacheKey.isEmpty {
            identity = .keyed(cacheKey)
        } else {
            identity = .unkeyed(
                length: attributedText.length,
                fingerprint: OrbitStyledTextCache.unkeyedFingerprint(for: attributedText)
            )
        }

        let measureKey = OrbitStyledTextCache.MeasurementKey(
            identity: identity,
            roundedWidth: roundedWidth,
            maxLines: maxLines,
            stretchesToWidth: stretchesToProposedWidth,
            contentSizeCategory: contentSizeCategory,
            layoutDirection: layoutDirection
        )

        let measured = OrbitStyledTextCache.shared.measuredSize(forKey: measureKey, isStreaming: isStreaming) {
            Self.measureAttributedText(
                attributedText,
                constrainedWidth: measurementWidth,
                maxLines: maxLines,
                stretchesToWidth: stretchesToProposedWidth
            )
        }
        coordinator.lastMeasuredText = attributedText
        coordinator.lastMeasurement = Coordinator.CachedMeasurement(
            roundedWidth: roundedWidth,
            maxLines: maxLines,
            stretchesToWidth: stretchesToProposedWidth,
            contentSizeCategory: contentSizeCategory,
            layoutDirection: layoutDirection,
            size: measured
        )

        if let safeProposed = measurementWidth, stretchesToProposedWidth {
            return CGSize(width: safeProposed, height: measured.height)
        }
        return measured
    }

    @MainActor
    private static func measureAttributedText(
        _ text: NSAttributedString,
        constrainedWidth: CGFloat?,
        maxLines: Int,
        stretchesToWidth: Bool
    ) -> CGSize {
        OrbitSelectableTextViewPool.shared.measure(
            text,
            constrainedWidth: constrainedWidth,
            maxLines: maxLines,
            stretchesToWidth: stretchesToWidth
        )
    }

    private func syncContentIfNeeded(on uiView: UITextView, coordinator: Coordinator) {
        if coordinator.lastIsDark != isDarkAppearance {
            uiView.overrideUserInterfaceStyle = isDarkAppearance ? .dark : .light
            coordinator.lastIsDark = isDarkAppearance
        }
        if coordinator.lastIsSelectable != isSelectable {
            uiView.isSelectable = isSelectable
            uiView.isUserInteractionEnabled = isSelectable
            coordinator.lastIsSelectable = isSelectable
        }
        if coordinator.lastMaxLines != maxLines {
            uiView.textContainer.maximumNumberOfLines = maxLines
            uiView.textContainer.lineBreakMode = maxLines > 0 ? .byTruncatingTail : .byWordWrapping
            coordinator.lastMaxLines = maxLines
        }
        if coordinator.lastLinkColor != linkColor {
            uiView.tintColor = linkColor
            uiView.linkTextAttributes = [:]
            coordinator.lastLinkColor = linkColor
        }
        let unchanged: Bool
        if let prev = coordinator.lastAttributedText {
            if prev === attributedText {
                unchanged = true
            } else if let cacheKey, !cacheKey.isEmpty, coordinator.lastCacheKey == cacheKey {
                unchanged = true
            } else {
                unchanged = prev.isEqual(to: attributedText)
            }
        } else {
            unchanged = false
        }
        if !unchanged {
            if let pooled = uiView as? OrbitSelectableUITextView {
                pooled.pillLayoutManager.hasInlinePills = orbitContainsInlinePillAttribute(attributedText)
            }
            uiView.textStorage.setAttributedString(attributedText)
            coordinator.lastAttributedText = attributedText
            coordinator.lastCacheKey = cacheKey
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        struct CachedMeasurement {
            let roundedWidth: Int?
            let maxLines: Int
            let stretchesToWidth: Bool
            let contentSizeCategory: UIContentSizeCategory
            let layoutDirection: UIUserInterfaceLayoutDirection
            let size: CGSize
        }

        var parent: OrbitSelectableTextView
        var lastAttributedText: NSAttributedString?
        var lastCacheKey: String?
        var lastMaxLines: Int?
        var lastIsDark: Bool?
        var lastLinkColor: UIColor?
        var lastIsSelectable: Bool?
        var lastMeasuredText: NSAttributedString?
        var lastMeasurement: CachedMeasurement?

        init(parent: OrbitSelectableTextView) {
            self.parent = parent
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard let onQuote = parent.onQuoteSelection,
                  range.length > 0,
                  let attributed = textView.attributedText else {
                return nil
            }
            let selected = OrbitInlineCodeTextLogic.plainTextNormalizingInlinePills(in: attributed, range: range)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return nil }

            let quoteAction = UIAction(
                title: OrbitL10n.tr("Quote"),
                image: UIImage(systemName: "text.quote")
            ) { _ in
                onQuote(selected)
                textView.selectedTextRange = nil
            }
            var actions = suggestedActions
            actions.insert(quoteAction, at: min(1, actions.count))
            return UIMenu(children: actions)
        }

        @available(iOS 17.0, *)
        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            guard case let .link(url) = textItem.content else {
                return defaultAction
            }
            switch OrbitStageLinkLogic.parse(url: url, workspaceCwd: parent.workspaceCwd) {
            case let .openFile(target):
                return UIAction { [weak self] _ in
                    self?.parent.onOpenFileLink?(target)
                }
            case let .openExternalWeb(externalUrl):
                return UIAction { _ in
                    OrbitExternalLinkRouter.open(externalUrl)
                }
            case let .openMailto(mailtoUrl):
                return UIAction { _ in
                    OrbitExternalLinkRouter.open(mailtoUrl)
                }
            case let .openMathLightbox(title, tex, mathMl):
                return UIAction { [weak self] _ in
                    self?.parent.onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                }
            case .blocked, .ignored:
                return nil
            }
        }

        @available(iOS 17.0, *)
        func textView(
            _ textView: UITextView,
            menuConfigurationFor textItem: UITextItem,
            defaultMenu: UIMenu
        ) -> UITextItem.MenuConfiguration? {
            guard case let .link(url) = textItem.content else {
                return UITextItem.MenuConfiguration(menu: defaultMenu)
            }
            // Use `preview: nil` so custom `orbit-link://` / `orbit-math://` URIs are never leaked
            // and private/local links never trigger unsolicited link-preview fetches.
            switch OrbitStageLinkLogic.parse(url: url, workspaceCwd: parent.workspaceCwd) {
            case let .openFile(target):
                let displayPath = target.line.map { "\(target.path):\($0)" } ?? target.path
                let openAction = UIAction(
                    title: OrbitL10n.tr("Open File"),
                    image: UIImage(systemName: "doc.text")
                ) { [weak self] _ in
                    self?.parent.onOpenFileLink?(target)
                }
                let copyAction = UIAction(
                    title: OrbitL10n.tr("Copy Path"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { _ in
                    UIPasteboard.general.string = displayPath
                    OrbitHaptics.trigger(.light)
                }
                return UITextItem.MenuConfiguration(
                    preview: nil,
                    menu: UIMenu(title: displayPath, children: [openAction, copyAction])
                )
            case let .openExternalWeb(externalUrl):
                let title = externalUrl.host ?? externalUrl.absoluteString
                let openAction = UIAction(
                    title: OrbitL10n.tr("Open in Browser"),
                    image: UIImage(systemName: "safari")
                ) { _ in
                    OrbitExternalLinkRouter.open(externalUrl)
                }
                let copyAction = UIAction(
                    title: OrbitL10n.tr("Copy Link"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { _ in
                    UIPasteboard.general.string = externalUrl.absoluteString
                    OrbitHaptics.trigger(.light)
                }
                return UITextItem.MenuConfiguration(
                    preview: nil,
                    menu: UIMenu(title: title, children: [openAction, copyAction])
                )
            case let .openMailto(mailtoUrl):
                let address = mailtoUrl.absoluteString.replacingOccurrences(
                    of: "mailto:",
                    with: "",
                    options: [.caseInsensitive, .anchored]
                )
                let openAction = UIAction(
                    title: OrbitL10n.tr("Open"),
                    image: UIImage(systemName: "envelope")
                ) { _ in
                    OrbitExternalLinkRouter.open(mailtoUrl)
                }
                let copyAction = UIAction(
                    title: OrbitL10n.tr("Copy Link"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { _ in
                    UIPasteboard.general.string = address
                    OrbitHaptics.trigger(.light)
                }
                return UITextItem.MenuConfiguration(
                    preview: nil,
                    menu: UIMenu(title: address, children: [openAction, copyAction])
                )
            case let .openMathLightbox(title, tex, mathMl):
                let expandAction = UIAction(
                    title: OrbitL10n.tr("Expand Math Formula"),
                    image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")
                ) { [weak self] _ in
                    self?.parent.onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                }
                let copyAction = UIAction(
                    title: OrbitL10n.tr("Copy Math Formula"),
                    image: UIImage(systemName: "square.on.square")
                ) { _ in
                    UIPasteboard.general.string = tex
                    OrbitHaptics.trigger(.light)
                }
                return UITextItem.MenuConfiguration(
                    preview: nil,
                    menu: UIMenu(title: title, children: [expandAction, copyAction])
                )
            case .blocked, .ignored:
                return nil
            }
        }

        // iOS 16.4–16.7 fallback delegate; ignore long-press preview/presentActions so text selection doesn't fire navigation.
        @available(iOS, deprecated: 17.0)
        func textView(
            _ textView: UITextView,
            shouldInteractWith URL: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            guard interaction == .invokeDefaultAction else { return false }
            switch OrbitStageLinkLogic.parse(url: URL, workspaceCwd: parent.workspaceCwd) {
            case let .openFile(target):
                parent.onOpenFileLink?(target)
                return false
            case let .openExternalWeb(externalUrl):
                OrbitExternalLinkRouter.open(externalUrl)
                return false
            case let .openMailto(mailtoUrl):
                OrbitExternalLinkRouter.open(mailtoUrl)
                return false
            case let .openMathLightbox(title, tex, mathMl):
                parent.onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                return false
            case .blocked, .ignored:
                return false
            }
        }
    }
}
