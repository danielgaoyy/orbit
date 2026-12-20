import CoreText
import SwiftUI
import UIKit

// MARK: - 2D Virtualized Diff Table View for Large (>250-line) Expanded Files (120Hz CoreText Cache)

struct OrbitVirtualizedDiffTableView: UIViewRepresentable {
    let path: String
    let lines: [FfiDiffLine]
    let contentRevision: UInt64
    let gutterDigits: Int
    let jumpToRow: Int?
    let jumpNonce: UInt64
    let palette: OrbitPalette
    let dynamicTypeSize: DynamicTypeSize
    let onQuoteLine: (FfiDiffLine) -> Void

    static let virtualizationThreshold = 250

    init(
        path: String,
        lines: [FfiDiffLine],
        contentRevision: UInt64 = 0,
        gutterDigits: Int,
        jumpToRow: Int?,
        jumpNonce: UInt64,
        palette: OrbitPalette,
        dynamicTypeSize: DynamicTypeSize,
        onQuoteLine: @escaping (FfiDiffLine) -> Void
    ) {
        self.path = path
        self.lines = lines
        self.contentRevision = contentRevision
        self.gutterDigits = gutterDigits
        self.jumpToRow = jumpToRow
        self.jumpNonce = jumpNonce
        self.palette = palette
        self.dynamicTypeSize = dynamicTypeSize
        self.onQuoteLine = onQuoteLine
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> OrbitHorizontalCodeScrollView {
        let container = OrbitHorizontalCodeScrollView(frame: .zero)
        let table = container.tableView
        let metrics = OrbitCodeTableView.Coordinator.makeFontMetrics(for: dynamicTypeSize)
        table.contentInset = UIEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)
        table.estimatedRowHeight = metrics.lineHeight
        table.rowHeight = metrics.lineHeight
        table.register(DiffRowCell.self, forCellReuseIdentifier: DiffRowCell.reuseId)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        container.onHorizontalOffsetChanged = { [weak coordinator = context.coordinator, weak table] offsetX in
            coordinator?.currentHorizontalOffset = offsetX
            guard let table else { return }
            for cell in table.visibleCells {
                if let diffCell = cell as? DiffRowCell {
                    diffCell.setHorizontalOffset(offsetX)
                }
            }
        }
        context.coordinator.attachedContainer = container
        context.coordinator.syncIfNeeded(container: container, parent: self)
        return container
    }

    func updateUIView(_ uiView: OrbitHorizontalCodeScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncIfNeeded(container: uiView, parent: self)
    }

    static func dismantleUIView(_ uiView: OrbitHorizontalCodeScrollView, coordinator: Coordinator) {
        uiView.onHorizontalOffsetChanged = nil
        uiView.tableView.dataSource = nil
        uiView.tableView.delegate = nil
        coordinator.tearDown()
    }

    final class RenderedDiffRow {
        let backgroundColor: UIColor?
        let stripeColor: UIColor?
        let isHunkHeader: Bool
        let hunkLine: CTLine?
        let oldNumLine: CTLine?
        let oldNumWidth: CGFloat
        let newNumLine: CTLine?
        let newNumWidth: CGFloat
        let prefixLine: CTLine?
        let codeLine: CTLine?
        let baselineOffset: CGFloat
        let gutterWidth: CGFloat
        let accessibilityLabel: String

        init(
            backgroundColor: UIColor?,
            stripeColor: UIColor?,
            isHunkHeader: Bool,
            hunkLine: CTLine?,
            oldNumLine: CTLine?,
            oldNumWidth: CGFloat,
            newNumLine: CTLine?,
            newNumWidth: CGFloat,
            prefixLine: CTLine?,
            codeLine: CTLine?,
            baselineOffset: CGFloat,
            gutterWidth: CGFloat,
            accessibilityLabel: String
        ) {
            self.backgroundColor = backgroundColor
            self.stripeColor = stripeColor
            self.isHunkHeader = isHunkHeader
            self.hunkLine = hunkLine
            self.oldNumLine = oldNumLine
            self.oldNumWidth = oldNumWidth
            self.newNumLine = newNumLine
            self.newNumWidth = newNumWidth
            self.prefixLine = prefixLine
            self.codeLine = codeLine
            self.baselineOffset = baselineOffset
            self.gutterWidth = gutterWidth
            self.accessibilityLabel = accessibilityLabel
        }
    }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        var parent: OrbitVirtualizedDiffTableView
        weak var attachedContainer: OrbitHorizontalCodeScrollView?
        var currentHorizontalOffset: CGFloat = 0

        private var lastPath: String = ""
        private var lastLineCount: Int = -1
        private var lastContentRevision: UInt64 = .max
        private var lastFallbackContentHash: UInt64 = 0
        private var lastGutterDigits: Int = 2
        private var lastPalette: OrbitPalette? = nil
        private var lastMetrics: OrbitCodeTableView.Coordinator.CodeFontMetrics
        private var lastJumpNonce: UInt64 = 0
        private var maxVisualCells: Int = 40
        private var measuredMaxCodeWidth: CGFloat = 0
        private var pendingWidthSyncScheduled = false
        private let rowCache = NSCache<NSNumber, RenderedDiffRow>()

        init(parent: OrbitVirtualizedDiffTableView) {
            self.parent = parent
            self.lastMetrics = OrbitCodeTableView.Coordinator.makeFontMetrics(for: parent.dynamicTypeSize)
            super.init()
            rowCache.countLimit = 512
        }

        func tearDown() {
            rowCache.removeAllObjects()
        }

        private var gutterColumnWidth: CGFloat {
            ceil(CGFloat(max(2, parent.gutterDigits)) * lastMetrics.gutterDigitAdvance) + 4
        }

        private var desiredContentWidth: CGFloat {
            let gutterTotal = 10 + gutterColumnWidth * 2 + 24
            let estimatedCodeW = CGFloat(maxVisualCells) * lastMetrics.codeGlyphAdvance
            let codeW = max(estimatedCodeW, measuredMaxCodeWidth)
            return min(36_000, gutterTotal + codeW + 36)
        }

        private func scheduleWidthSyncIfNeeded() {
            guard !pendingWidthSyncScheduled else { return }
            pendingWidthSyncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingWidthSyncScheduled = false
                self.attachedContainer?.updateDesiredContentWidth(self.desiredContentWidth)
            }
        }

        private static func computeLinesHash(_ lines: [FfiDiffLine]) -> UInt64 {
            var h: UInt64 = 14_695_981_039_346_656_037
            let prime: UInt64 = 1_099_511_628_211
            for line in lines {
                let kindTag: UInt64 = {
                    switch line.kind {
                    case .added: return 1
                    case .removed: return 2
                    case .context: return 3
                    case .hunkHeader: return 4
                    case .meta: return 5
                    }
                }()
                h = (h ^ kindTag) &* prime
                h = (h ^ UInt64(line.oldLine ?? 0)) &* prime
                h = (h ^ UInt64(line.newLine ?? 0)) &* prime
                for byte in line.content.utf8 {
                    h = (h ^ UInt64(byte)) &* prime
                }
                h = (h ^ 0xFF) &* prime
            }
            return h
        }

        func syncIfNeeded(container: OrbitHorizontalCodeScrollView, parent: OrbitVirtualizedDiffTableView) {
            let nextMetrics = OrbitCodeTableView.Coordinator.makeFontMetrics(for: parent.dynamicTypeSize)
            let metricsChanged = nextMetrics != lastMetrics
            let revisionChanged = parent.contentRevision != lastContentRevision
            let fallbackHash = (parent.contentRevision == 0) ? Self.computeLinesHash(parent.lines) : 0
            let fallbackHashChanged = (parent.contentRevision == 0) && (fallbackHash != lastFallbackContentHash)
            let dataChanged = parent.path != lastPath
                || parent.lines.count != lastLineCount
                || parent.gutterDigits != lastGutterDigits
                || revisionChanged
                || fallbackHashChanged
                || lastPalette != parent.palette
                || metricsChanged

            if metricsChanged {
                lastMetrics = nextMetrics
                container.tableView.estimatedRowHeight = nextMetrics.lineHeight
                container.tableView.rowHeight = nextMetrics.lineHeight
            }

            if dataChanged {
                rowCache.removeAllObjects()
                measuredMaxCodeWidth = 0
                lastPath = parent.path
                lastLineCount = parent.lines.count
                lastContentRevision = parent.contentRevision
                lastFallbackContentHash = fallbackHash
                lastGutterDigits = parent.gutterDigits
                lastPalette = parent.palette
                var maxCells = 40
                for line in parent.lines {
                    let c = OrbitVirtualCodeModel.estimatedVisualCells(line.content[...])
                    if c > maxCells { maxCells = c }
                }
                maxVisualCells = maxCells
                container.updateDesiredContentWidth(desiredContentWidth)
                container.tableView.reloadData()
            }

            if parent.jumpNonce != lastJumpNonce {
                lastJumpNonce = parent.jumpNonce
                if let row = parent.jumpToRow, row >= 0, row < parent.lines.count {
                    DispatchQueue.main.async { [weak table = container.tableView] in
                        guard let table,
                              table.numberOfSections > 0,
                              row < table.numberOfRows(inSection: 0) else { return }
                        table.scrollToRow(at: IndexPath(row: row, section: 0), at: .top, animated: true)
                    }
                }
            }
        }

        private func renderedRow(at row: Int) -> RenderedDiffRow {
            let key = NSNumber(value: row)
            if let hit = rowCache.object(forKey: key) {
                return hit
            }
            let line = parent.lines[row]
            let metrics = lastMetrics
            let palette = parent.palette
            let gutterW = gutterColumnWidth

            let bgColor: UIColor? = {
                switch line.kind {
                case .added: return UIColor(palette.added.opacity(palette.isDark ? 0.16 : 0.10))
                case .removed: return UIColor(palette.removed.opacity(palette.isDark ? 0.16 : 0.09))
                case .hunkHeader: return UIColor(palette.accentSky.opacity(palette.isDark ? 0.14 : 0.08))
                case .meta: return UIColor(palette.subtleFill.opacity(0.5))
                case .context: return nil
                }
            }()

            let stripeColor: UIColor? = {
                switch line.kind {
                case .added: return UIColor(palette.added.opacity(palette.isDark ? 0.65 : 0.70))
                case .removed: return UIColor(palette.removed.opacity(palette.isDark ? 0.65 : 0.70))
                case .hunkHeader: return UIColor(palette.accentSky.opacity(palette.isDark ? 0.72 : 0.65))
                case .meta, .context: return nil
                }
            }()

            let num = (line.newLine ?? line.oldLine).map { " \($0)" } ?? ""
            let a11y: String = {
                switch line.kind {
                case .added: return "+\(num): \(line.content)"
                case .removed: return "-\(num): \(line.content)"
                case .context: return "\(num): \(line.content)"
                case .hunkHeader, .meta: return line.content
                }
            }()

            if line.kind == .hunkHeader {
                let rawHunk = (line.content.utf8.count > OrbitVirtualCodeModel.maxDisplayLineChars
                    && line.content.count > OrbitVirtualCodeModel.maxDisplayLineChars)
                    ? String(line.content.prefix(OrbitVirtualCodeModel.maxDisplayLineChars)) + "…"
                    : line.content
                let attr = NSAttributedString(
                    string: rawHunk.isEmpty ? " " : rawHunk,
                    attributes: [
                        .font: metrics.codeBoldFont,
                        .foregroundColor: UIColor(palette.accentSky)
                    ]
                )
                let hunkCT = CTLineCreateWithAttributedString(attr)
                let hunkW = CGFloat(CTLineGetTypographicBounds(hunkCT, nil, nil, nil))
                if hunkW > measuredMaxCodeWidth + 2 {
                    measuredMaxCodeWidth = hunkW
                    scheduleWidthSyncIfNeeded()
                }
                let built = RenderedDiffRow(
                    backgroundColor: bgColor,
                    stripeColor: stripeColor,
                    isHunkHeader: true,
                    hunkLine: hunkCT,
                    oldNumLine: nil,
                    oldNumWidth: 0,
                    newNumLine: nil,
                    newNumWidth: 0,
                    prefixLine: nil,
                    codeLine: nil,
                    baselineOffset: metrics.baselineOffset,
                    gutterWidth: gutterW,
                    accessibilityLabel: a11y
                )
                rowCache.setObject(built, forKey: key)
                return built
            }

            let mutedColor = UIColor(palette.fgMuted)
            let oldNumLine: CTLine?
            let oldNumWidth: CGFloat
            if let oldNum = line.oldLine {
                let attr = NSAttributedString(
                    string: String(oldNum),
                    attributes: [.font: metrics.gutterFont, .foregroundColor: mutedColor]
                )
                let ct = CTLineCreateWithAttributedString(attr)
                oldNumLine = ct
                oldNumWidth = CGFloat(CTLineGetTypographicBounds(ct, nil, nil, nil))
            } else {
                oldNumLine = nil
                oldNumWidth = 0
            }

            let newNumLine: CTLine?
            let newNumWidth: CGFloat
            if let newNum = line.newLine {
                let attr = NSAttributedString(
                    string: String(newNum),
                    attributes: [.font: metrics.gutterFont, .foregroundColor: mutedColor]
                )
                let ct = CTLineCreateWithAttributedString(attr)
                newNumLine = ct
                newNumWidth = CGFloat(CTLineGetTypographicBounds(ct, nil, nil, nil))
            } else {
                newNumLine = nil
                newNumWidth = 0
            }

            let prefix: String
            let prefixColor: UIColor
            switch line.kind {
            case .added:
                prefix = "+"
                prefixColor = UIColor(palette.isDark ? palette.added : Color(hex: "#0B5D40"))
            case .removed:
                prefix = "-"
                prefixColor = UIColor(palette.isDark ? palette.removed : Color(hex: "#9E1F2E"))
            case .context:
                prefix = " "
                prefixColor = mutedColor
            case .hunkHeader, .meta:
                prefix = ""
                prefixColor = mutedColor
            }
            let prefixLine: CTLine? = prefix.isEmpty ? nil : CTLineCreateWithAttributedString(
                NSAttributedString(
                    string: prefix,
                    attributes: [.font: metrics.codeBoldFont, .foregroundColor: prefixColor]
                )
            )

            let rawText = (line.content.utf8.count > OrbitVirtualCodeModel.maxDisplayLineChars
                && line.content.count > OrbitVirtualCodeModel.maxDisplayLineChars)
                ? String(line.content.prefix(OrbitVirtualCodeModel.maxDisplayLineChars)) + "…"
                : line.content
            let textColor = line.kind == .meta ? mutedColor : UIColor(palette.fgPrimary)
            let codeCT = CTLineCreateWithAttributedString(
                NSAttributedString(
                    string: rawText.isEmpty ? " " : rawText,
                    attributes: [.font: metrics.codeRegularFont, .foregroundColor: textColor]
                )
            )
            let codeW = CGFloat(CTLineGetTypographicBounds(codeCT, nil, nil, nil))
            if codeW > measuredMaxCodeWidth + 2 {
                measuredMaxCodeWidth = codeW
                scheduleWidthSyncIfNeeded()
            }

            let built = RenderedDiffRow(
                backgroundColor: bgColor,
                stripeColor: stripeColor,
                isHunkHeader: false,
                hunkLine: nil,
                oldNumLine: oldNumLine,
                oldNumWidth: oldNumWidth,
                newNumLine: newNumLine,
                newNumWidth: newNumWidth,
                prefixLine: prefixLine,
                codeLine: codeCT,
                baselineOffset: metrics.baselineOffset,
                gutterWidth: gutterW,
                accessibilityLabel: a11y
            )
            rowCache.setObject(built, forKey: key)
            return built
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            parent.lines.count
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            guard let cell = tableView.dequeueReusableCell(
                withIdentifier: DiffRowCell.reuseId,
                for: indexPath
            ) as? DiffRowCell else {
                return UITableViewCell()
            }
            let rendered = renderedRow(at: indexPath.row)
            cell.configure(rendered: rendered, horizontalOffset: currentHorizontalOffset)
            return cell
        }

        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            tableView.deselectRow(at: indexPath, animated: false)
            guard indexPath.row >= 0, indexPath.row < parent.lines.count else { return }
            let line = parent.lines[indexPath.row]
            let canQuote = (line.kind == .added || line.kind == .removed || line.kind == .context)
            if canQuote {
                parent.onQuoteLine(line)
            }
        }
    }

    private final class DiffRowCanvas: UIView {
        private var rendered: RenderedDiffRow? = nil
        private var horizontalOffset: CGFloat = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
            isAccessibilityElement = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(rendered: RenderedDiffRow, horizontalOffset: CGFloat) {
            self.rendered = rendered
            self.horizontalOffset = horizontalOffset
            self.accessibilityLabel = rendered.accessibilityLabel
            setNeedsDisplay()
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            guard abs(horizontalOffset - offset) >= 0.25 else { return }
            horizontalOffset = offset
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            guard let rendered, let ctx = UIGraphicsGetCurrentContext() else { return }

            if let bgColor = rendered.backgroundColor {
                bgColor.setFill()
                UIRectFill(bounds)
            }
            if let stripeColor = rendered.stripeColor {
                stripeColor.setFill()
                UIRectFill(CGRect(x: 0, y: 0, width: 2, height: bounds.height))
            }

            let baselineY = rendered.baselineOffset
            if rendered.isHunkHeader {
                if let hunkLine = rendered.hunkLine {
                    ctx.saveGState()
                    ctx.translateBy(x: 12 - horizontalOffset, y: baselineY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.textPosition = .zero
                    CTLineDraw(hunkLine, ctx)
                    ctx.restoreGState()
                }
                return
            }

            let oldRightX = 8 + rendered.gutterWidth - horizontalOffset
            let newRightX = oldRightX + 6 + rendered.gutterWidth
            if let oldLine = rendered.oldNumLine {
                ctx.saveGState()
                ctx.translateBy(x: oldRightX - rendered.oldNumWidth, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(oldLine, ctx)
                ctx.restoreGState()
            }
            if let newLine = rendered.newNumLine {
                ctx.saveGState()
                ctx.translateBy(x: newRightX - rendered.newNumWidth, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(newLine, ctx)
                ctx.restoreGState()
            }

            let prefixX = newRightX + 8
            if let prefixLine = rendered.prefixLine {
                ctx.saveGState()
                ctx.translateBy(x: prefixX, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(prefixLine, ctx)
                ctx.restoreGState()
            }

            if let codeLine = rendered.codeLine {
                ctx.saveGState()
                ctx.translateBy(x: prefixX + 12, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(codeLine, ctx)
                ctx.restoreGState()
            }
        }
    }

    private final class DiffRowCell: UITableViewCell {
        static let reuseId = "OrbitVirtualizedDiffRowCell"
        private let canvas = DiffRowCanvas()

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            backgroundColor = .clear
            contentView.backgroundColor = .clear
            canvas.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(canvas)
            NSLayoutConstraint.activate([
                canvas.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                canvas.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                canvas.topAnchor.constraint(equalTo: contentView.topAnchor),
                canvas.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(rendered: RenderedDiffRow, horizontalOffset: CGFloat) {
            canvas.configure(rendered: rendered, horizontalOffset: horizontalOffset)
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            canvas.setHorizontalOffset(offset)
        }
    }
}
