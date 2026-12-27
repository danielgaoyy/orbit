import AppKit
import Foundation
import QuartzCore
import SwiftUI

// MARK: - Genuine AppKit NSTableView Unified Diff Viewport (120Hz Cell Reuse, Sticky Gutter & Viewport-Pinned Chrome)

/// Deferred styling parameters so `nativeUnifiedDiffTableBody` builds 5,000+ diff rows in O(N)
/// without formatting off-screen `NSAttributedString`s; `NSTableView` materializes only visible cells.
struct OrbitNativeDiffLazyStyleSpec {
    let renderCache: OrbitReviewDiffRenderCache
    let fileCacheKey: String
    let cacheLineIndex: Int
    let fileExtension: String
    let stylePrefix: String
    let intralineSpans: [OrbitDiffIntralineSpan]
    let findMatches: [OrbitDiffFindMatch]
    let activeFindMatchId: String?
    let codeFontSize: CGFloat
    let palette: OrbitPalette

    @MainActor
    func resolve(for line: FfiDiffLine) -> NSAttributedString {
        renderCache.styledNSAttributedLine(
            fileCacheKey: fileCacheKey,
            lineIndex: cacheLineIndex,
            line: line,
            fileExtension: fileExtension,
            prefix: stylePrefix,
            intralineSpans: intralineSpans,
            findMatches: findMatches,
            activeFindMatchId: activeFindMatchId,
            codeFontSize: codeFontSize,
            palette: palette
        )
    }
}

enum OrbitNativeDiffTableRow {
    case contextGap(
        id: String,
        gap: OrbitDiffContextGap,
        gapId: String,
        remainingHidden: Int,
        isLoading: Bool
    )
    case hunkHeader(
        id: String,
        anchorId: String,
        hunk: OrbitDiffHunk?,
        headerText: String,
        canMutate: Bool,
        isStaged: Bool,
        isMutating: Bool
    )
    case codeLine(
        id: String,
        anchorId: String,
        lineIndex: Int,
        line: FfiDiffLine,
        prefix: String,
        attributed: NSAttributedString?,
        lazyStyle: OrbitNativeDiffLazyStyleSpec? = nil,
        isSelectedForComment: Bool,
        isActiveFindMatch: Bool,
        isExpandedContext: Bool
    )
    case hostedCard(
        id: String,
        view: AnyView,
        estimatedHeight: CGFloat
    )

    var rowIdentityKey: String {
        switch self {
        case let .contextGap(id, _, _, _, _):
            return "gap::\(id)"
        case let .hunkHeader(id, _, _, headerText, _, _, _):
            return "hunk::\(id)::\(headerText)"
        case let .codeLine(id, _, _, line, _, prestyled, lazyStyle, _, _, _):
            let len = prestyled?.length ?? line.content.utf16.count
            return "code::\(id)::\(lazyStyle?.fileCacheKey ?? ""):\(line.kind):\(line.oldLine ?? 0):\(line.newLine ?? 0):\(len)"
        case let .hostedCard(id, _, _):
            return "card::\(id)"
        }
    }

    var anchorId: String? {
        switch self {
        case .contextGap: return nil
        case let .hunkHeader(_, anchorId, _, _, _, _, _): return anchorId
        case let .codeLine(_, anchorId, _, _, _, _, _, _, _, _): return anchorId
        case .hostedCard: return nil
        }
    }

    var copyableCodeText: String? {
        switch self {
        case let .codeLine(_, _, _, line, _, _, _, _, _, _):
            return line.content
        default:
            return nil
        }
    }

    @MainActor
    static func resolveCodeAttributed(
        line: FfiDiffLine,
        prestyled: NSAttributedString?,
        lazyStyle: OrbitNativeDiffLazyStyleSpec?
    ) -> NSAttributedString {
        if let prestyled {
            return prestyled
        }
        if let lazyStyle {
            return lazyStyle.resolve(for: line)
        }
        return NSAttributedString(string: line.content)
    }
}

struct OrbitNativeDiffScrollTarget: Equatable {
    let anchorId: String
    let nonce: UInt64
}

/// Compact dynamic gutter geometry that adapts to the file's largest line number so 2–3 digit
/// diffs reclaim ~25–35pt of horizontal code space while keeping `old | new | ±` crisply aligned.
struct OrbitNativeDiffGutterMetrics: Equatable {
    let lineColWidth: CGFloat
    let oldLineX: CGFloat
    let newLineX: CGFloat
    let dividerX: CGFloat
    let signX: CGFloat
    let signWidth: CGFloat
    let stickyGutterWidth: CGFloat
    let codeX: CGFloat

    static func compute(maxLineNumber: Int) -> OrbitNativeDiffGutterMetrics {
        let colW: CGFloat = {
            if maxLineNumber >= 10_000 { return 42 }
            if maxLineNumber >= 1_000 { return 36 }
            if maxLineNumber >= 100 { return 30 }
            return 24
        }()
        let oldX: CGFloat = 6
        let newX = oldX + colW + 4
        let divX = newX + colW + 6
        let sX = divX + 2
        let sW: CGFloat = 14
        let stickyW = sX + sW + 2
        return OrbitNativeDiffGutterMetrics(
            lineColWidth: colW,
            oldLineX: oldX,
            newLineX: newX,
            dividerX: divX,
            signX: sX,
            signWidth: sW,
            stickyGutterWidth: stickyW,
            codeX: stickyW + 4
        )
    }
}

@MainActor
enum OrbitNativeDiffCopyLogic {
    static func assembleSelectedLines(rows: [OrbitNativeDiffTableRow], selectedIndices: IndexSet) -> String? {
        guard !selectedIndices.isEmpty else { return nil }
        var lines: [String] = []
        lines.reserveCapacity(selectedIndices.count)
        for idx in selectedIndices.sorted() where rows.indices.contains(idx) {
            if let text = rows[idx].copyableCodeText {
                lines.append(text)
            }
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }
}

@MainActor
private protocol OrbitNativeDiffViewportPinnable: AnyObject {
    func applyViewportPin(scrollX: CGFloat, viewportWidth: CGFloat)
}

private func orbitOpaqueBlendedColor(base: NSColor, overlay: NSColor?, alpha: CGFloat) -> NSColor {
    guard let baseRGB = base.usingColorSpace(.sRGB) else { return base }
    guard let overlay, alpha > 0.001, let overRGB = overlay.usingColorSpace(.sRGB) else {
        return NSColor(
            srgbRed: baseRGB.redComponent,
            green: baseRGB.greenComponent,
            blue: baseRGB.blueComponent,
            alpha: 1.0
        )
    }
    let a = min(1.0, max(0.0, alpha))
    let inv = 1.0 - a
    return NSColor(
        srgbRed: baseRGB.redComponent * inv + overRGB.redComponent * a,
        green: baseRGB.greenComponent * inv + overRGB.greenComponent * a,
        blue: baseRGB.blueComponent * inv + overRGB.blueComponent * a,
        alpha: 1.0
    )
}

struct OrbitMacNativeUnifiedDiffTableView: NSViewRepresentable {
    let filePath: String
    let rows: [OrbitNativeDiffTableRow]
    let reloadToken: Int
    let codeFontSize: CGFloat
    let wrapLines: Bool
    let maxLineChars: Int
    let palette: OrbitPalette
    let scrollTarget: OrbitNativeDiffScrollTarget?
    let onRowAction: (OrbitDiffRowAction) -> Void
    let onExpandGap: (OrbitDiffContextGap, String, Bool) -> Void
    let onHunkAction: (OrbitDiffHunk, OrbitNativeDiffHunkAction) -> Void
    var onStepHunk: ((Int) -> Void)? = nil

    enum OrbitNativeDiffHunkAction {
        case stage
        case unstage
        case discard
        case askBtw
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        let syncClipView = OrbitNativeDiffSyncClipView()
        syncClipView.drawsBackground = true
        syncClipView.backgroundColor = NSColor(palette.canvas)
        scrollView.contentView = syncClipView

        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(palette.canvas)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wrapLines
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.verticalLineScroll = OrbitMacScrollPhysicsDecision.targetLineScroll
        scrollView.horizontalLineScroll = OrbitMacScrollPhysicsDecision.targetLineScroll

        let tableView = OrbitNativeDiffNSTableView(frame: .zero)
        tableView.headerView = nil
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = NSColor(palette.canvas)
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnSelection = false
        tableView.allowsColumnResizing = false
        tableView.allowsColumnReordering = false
        tableView.allowsTypeSelect = false
        tableView.focusRingType = .none
        tableView.style = .plain
        tableView.rowSizeStyle = .custom
        tableView.gridStyleMask = []

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("OrbitDiffMainColumn"))
        column.isEditable = false
        column.minWidth = 240
        column.maxWidth = 100_000
        column.resizingMask = wrapLines ? .autoresizingMask : []
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = wrapLines ? .uniformColumnAutoresizingStyle : .noColumnAutoresizing

        let coordinator = context.coordinator
        coordinator.tableView = tableView
        coordinator.scrollView = scrollView
        coordinator.syncClipView = syncClipView
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        tableView.copyProvider = { [weak coordinator] selected in
            guard let coordinator else { return nil }
            return OrbitNativeDiffCopyLogic.assembleSelectedLines(
                rows: coordinator.rows,
                selectedIndices: selected
            )
        }
        tableView.onStepHunk = { [weak coordinator] delta in
            coordinator?.parent.onStepHunk?(delta)
        }

        scrollView.documentView = tableView
        coordinator.installViewportSync(on: syncClipView)
        coordinator.applyUpdate(from: self, forceReload: true)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        scrollView.backgroundColor = NSColor(palette.canvas)
        scrollView.contentView.backgroundColor = NSColor(palette.canvas)
        scrollView.hasHorizontalScroller = !wrapLines
        coordinator.tableView?.backgroundColor = NSColor(palette.canvas)
        coordinator.applyUpdate(from: self, forceReload: false)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.teardownViewportSync()
    }

    // MARK: - NSTableView DataSource & Delegate Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private static let codeCellID = NSUserInterfaceItemIdentifier("OrbitDiffCodeCell")
        private static let hunkCellID = NSUserInterfaceItemIdentifier("OrbitDiffHunkCell")
        private static let gapCellID = NSUserInterfaceItemIdentifier("OrbitDiffGapCell")
        private static let hostedCardCellID = NSUserInterfaceItemIdentifier("OrbitDiffHostedCardCell")

        var parent: OrbitMacNativeUnifiedDiffTableView
        weak var tableView: OrbitNativeDiffNSTableView?
        weak var scrollView: NSScrollView?
        weak var syncClipView: OrbitNativeDiffSyncClipView?

        var rows: [OrbitNativeDiffTableRow] = []
        private(set) var gutterMetrics: OrbitNativeDiffGutterMetrics = .compute(maxLineNumber: 999)
        private var measuredMaxCodeWidth: CGFloat = 0
        private var currentScrollX: CGFloat = 0
        private var currentViewportWidth: CGFloat = 0

        private var lastFilePath: String = ""
        private var lastReloadToken: Int = 0
        private var lastWrapLines: Bool = false
        private var lastCodeFontSize: CGFloat = 0
        private var lastPalette: OrbitPalette? = nil
        private var lastMaxLineChars: Int = 0
        private var lastScrollTarget: OrbitNativeDiffScrollTarget? = nil
        private var wrappedHeightCache: [String: CGFloat] = [:]
        private var hostedCardHeightCache: [String: CGFloat] = [:]
        private var lastWrappedWidthBucket: Int = 0
        private var isSyncingViewport: Bool = false

        init(parent: OrbitMacNativeUnifiedDiffTableView) {
            self.parent = parent
        }

        private var fixedSingleLineHeight: CGFloat {
            max(20, ceil(parent.codeFontSize * 1.6))
        }

        func installViewportSync(on clipView: OrbitNativeDiffSyncClipView) {
            clipView.onViewportChanged = { [weak self] bounds, sizeChanged in
                self?.handleClipViewportChanged(bounds: bounds, sizeChanged: sizeChanged)
            }
        }

        func teardownViewportSync() {
            syncClipView?.onViewportChanged = nil
        }

        private func handleClipViewportChanged(bounds: NSRect, sizeChanged: Bool) {
            guard !isSyncingViewport else { return }
            isSyncingViewport = true
            defer { isSyncingViewport = false }

            let nextScrollX = max(0, bounds.origin.x)
            let nextViewportW = bounds.width > 1 ? bounds.width : currentViewportWidth
            let widthChanged = nextViewportW > 1 && abs(nextViewportW - currentViewportWidth) > 0.25
            let scrollChanged = abs(nextScrollX - currentScrollX) > 0.001

            currentScrollX = nextScrollX
            if nextViewportW > 1 {
                currentViewportWidth = nextViewportW
            }

            if sizeChanged && widthChanged {
                syncColumnWidth()
                if parent.wrapLines, let tableView, !rows.isEmpty {
                    let colWidth = max(120, nextViewportW - gutterMetrics.codeX - 12)
                    let bucket = Int(floor(colWidth / 4.0))
                    if bucket != lastWrappedWidthBucket {
                        lastWrappedWidthBucket = bucket
                        wrappedHeightCache.removeAll(keepingCapacity: true)
                        NSAnimationContext.beginGrouping()
                        NSAnimationContext.current.duration = 0
                        tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
                        NSAnimationContext.endGrouping()
                    }
                }
            }

            if scrollChanged || widthChanged {
                applyViewportPinToVisibleRows()
            }
        }

        private func applyViewportPinToVisibleRows() {
            guard let tableView else { return }
            let sx = currentScrollX
            let vw = currentViewportWidth
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tableView.enumerateAvailableRowViews { rowView, _ in
                guard rowView.numberOfColumns > 0,
                      let pinnable = rowView.view(atColumn: 0) as? OrbitNativeDiffViewportPinnable else {
                    return
                }
                pinnable.applyViewportPin(scrollX: sx, viewportWidth: vw)
            }
            CATransaction.commit()
        }

        private static func computeGutterAndCodeWidth(
            rows: [OrbitNativeDiffTableRow],
            fallbackMaxChars: Int,
            codeFontSize: CGFloat
        ) -> (OrbitNativeDiffGutterMetrics, CGFloat) {
            var maxLineNum = 0
            // Track the top 8 longest code lines by raw UTF-16 length (O(N) with zero off-screen
            // NSAttributedString formatting) and measure exact rendered width only on those 8 candidates!
            var longestCandidates: [(utf16Len: Int, line: FfiDiffLine, prestyled: NSAttributedString?, lazyStyle: OrbitNativeDiffLazyStyleSpec?)] = []
            longestCandidates.reserveCapacity(9)
            var minCandidateLen = 0

            for row in rows {
                guard case let .codeLine(_, _, _, line, _, prestyled, lazyStyle, _, _, _) = row else { continue }
                if let old = line.oldLine { maxLineNum = max(maxLineNum, Int(old)) }
                if let new = line.newLine { maxLineNum = max(maxLineNum, Int(new)) }
                let len = prestyled?.length ?? line.content.utf16.count
                if longestCandidates.count < 8 || len > minCandidateLen {
                    longestCandidates.append((len, line, prestyled, lazyStyle))
                    if longestCandidates.count > 8 {
                        longestCandidates.sort { $0.utf16Len > $1.utf16Len }
                        longestCandidates.removeLast()
                        minCandidateLen = longestCandidates.last?.utf16Len ?? 0
                    } else if longestCandidates.count == 8 {
                        longestCandidates.sort { $0.utf16Len > $1.utf16Len }
                        minCandidateLen = longestCandidates.last?.utf16Len ?? 0
                    }
                }
            }

            let metrics = OrbitNativeDiffGutterMetrics.compute(maxLineNumber: maxLineNum)
            var widest: CGFloat = 0
            for entry in longestCandidates {
                let resolved = OrbitNativeDiffTableRow.resolveCodeAttributed(
                    line: entry.line,
                    prestyled: entry.prestyled,
                    lazyStyle: entry.lazyStyle
                )
                let measured = ceil(resolved.size().width)
                if measured > widest { widest = measured }
            }
            if widest <= 0 && fallbackMaxChars > 0 {
                widest = CGFloat(fallbackMaxChars) * max(7.0, codeFontSize * 0.64)
            }
            return (metrics, widest)
        }

        private static func canUpdateVisibleCellsInPlace(
            previous: [OrbitNativeDiffTableRow],
            next: [OrbitNativeDiffTableRow]
        ) -> Bool {
            guard !previous.isEmpty, previous.count == next.count else { return false }
            for i in previous.indices where previous[i].rowIdentityKey != next[i].rowIdentityKey {
                return false
            }
            return true
        }

        func applyUpdate(from next: OrbitMacNativeUnifiedDiffTableView, forceReload: Bool) {
            let fileChanged = lastFilePath != next.filePath
            let wrapChanged = lastWrapLines != next.wrapLines
            let geometryOrThemeChanged = forceReload
                || fileChanged
                || wrapChanged
                || abs(lastCodeFontSize - next.codeFontSize) > 0.25
                || lastPalette != next.palette
                || lastMaxLineChars != next.maxLineChars
            let tokenChanged = lastReloadToken != next.reloadToken
            let canPatchInPlace = !geometryOrThemeChanged
                && tokenChanged
                && Self.canUpdateVisibleCellsInPlace(previous: rows, next: next.rows)
            let needsReload = geometryOrThemeChanged
                || rows.count != next.rows.count
                || (tokenChanged && !canPatchInPlace)

            rows = next.rows
            lastFilePath = next.filePath
            lastReloadToken = next.reloadToken
            lastWrapLines = next.wrapLines
            lastCodeFontSize = next.codeFontSize
            lastPalette = next.palette
            lastMaxLineChars = next.maxLineChars

            if needsReload {
                let (metrics, widest) = Self.computeGutterAndCodeWidth(
                    rows: rows,
                    fallbackMaxChars: next.maxLineChars,
                    codeFontSize: next.codeFontSize
                )
                gutterMetrics = metrics
                measuredMaxCodeWidth = widest
            }

            if let scrollView {
                let vis = scrollView.documentVisibleRect
                if vis.width > 1 {
                    currentViewportWidth = vis.width
                }
                currentScrollX = next.wrapLines ? 0 : max(0, vis.origin.x)
            }

            syncColumnWidth()

            if needsReload {
                wrappedHeightCache.removeAll(keepingCapacity: true)
                hostedCardHeightCache.removeAll(keepingCapacity: true)
                let preservedOrigin = (fileChanged || forceReload)
                    ? NSPoint.zero
                    : (scrollView?.contentView.bounds.origin ?? .zero)
                tableView?.reloadData()
                // Re-sync table width after reloadData so `tableView.frame.size` holds exact
                // `(desiredWidth, totalRowsHeight)` for native horizontal scrolling.
                syncColumnWidth()
                if let clip = scrollView?.contentView,
                   let doc = scrollView?.documentView {
                    let maxY = max(0, doc.frame.height - clip.bounds.height)
                    let maxX = next.wrapLines ? 0 : max(0, doc.frame.width - clip.bounds.width)
                    let clamped = NSPoint(
                        x: next.wrapLines ? 0 : min(max(0, preservedOrigin.x), maxX),
                        y: min(max(0, preservedOrigin.y), maxY)
                    )
                    clip.setBoundsOrigin(clamped)
                    scrollView?.reflectScrolledClipView(clip)
                    currentScrollX = clamped.x
                    if clip.bounds.width > 1 {
                        currentViewportWidth = clip.bounds.width
                    }
                }
                applyViewportPinToVisibleRows()
            } else if canPatchInPlace {
                refreshVisibleRowsInPlace(palette: next.palette)
            } else {
                refreshVisibleHostedCardsInPlace(palette: next.palette)
            }

            if let target = next.scrollTarget, target != lastScrollTarget {
                lastScrollTarget = target
                scrollToAnchor(target.anchorId)
            }
        }

        private func refreshVisibleRowsInPlace(palette: OrbitPalette) {
            guard let tableView else { return }
            let cardWidth = max(220, currentViewportWidth > 1 ? currentViewportWidth : tableView.bounds.width)
            var changedHeights = IndexSet()
            tableView.enumerateAvailableRowViews { rowView, rowIndex in
                guard rows.indices.contains(rowIndex), rowView.numberOfColumns > 0 else { return }
                let cellView = rowView.view(atColumn: 0)
                switch rows[rowIndex] {
                case let .codeLine(_, _, lineIndex, line, prefix, prestyled, lazyStyle, isSelectedForComment, isActiveFindMatch, isExpandedContext):
                    guard let cell = cellView as? OrbitNativeDiffCodeCellView else { return }
                    let attributed = OrbitNativeDiffTableRow.resolveCodeAttributed(
                        line: line,
                        prestyled: prestyled,
                        lazyStyle: lazyStyle
                    )
                    cell.configure(
                        filePath: parent.filePath,
                        lineIndex: lineIndex,
                        line: line,
                        prefix: prefix,
                        attributed: attributed,
                        gutterMetrics: gutterMetrics,
                        wrapLines: parent.wrapLines,
                        isSelectedForComment: isSelectedForComment,
                        isActiveFindMatch: isActiveFindMatch,
                        isExpandedContext: isExpandedContext,
                        palette: palette,
                        onAction: parent.onRowAction
                    )
                    cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)

                case let .hunkHeader(_, _, hunk, headerText, canMutate, isStaged, isMutating):
                    guard let cell = cellView as? OrbitNativeDiffHunkHeaderCellView else { return }
                    cell.configure(
                        headerText: headerText,
                        hunk: hunk,
                        canMutate: canMutate,
                        isStaged: isStaged,
                        isMutating: isMutating,
                        palette: palette,
                        onAction: parent.onHunkAction
                    )
                    cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)

                case let .contextGap(_, gap, gapId, remainingHidden, isLoading):
                    guard let cell = cellView as? OrbitNativeDiffGapCellView else { return }
                    cell.configure(
                        gap: gap,
                        gapId: gapId,
                        remainingHidden: remainingHidden,
                        isLoading: isLoading,
                        palette: palette,
                        onExpand: parent.onExpandGap
                    )
                    cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)

                case let .hostedCard(cardId, view, estimatedHeight):
                    guard let cell = cellView as? OrbitNativeDiffHostedCardCellView else { return }
                    cell.configure(view: view, palette: palette)
                    cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)
                    let measured = cell.measureIdealHeight(forWidth: cardWidth, fallback: estimatedHeight)
                    let previous = hostedCardHeightCache[cardId] ?? max(44, estimatedHeight)
                    if abs(measured - previous) > 1.0 {
                        hostedCardHeightCache[cardId] = measured
                        changedHeights.insert(rowIndex)
                    }
                }
            }
            if !changedHeights.isEmpty {
                NSAnimationContext.beginGrouping()
                NSAnimationContext.current.duration = 0
                tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                NSAnimationContext.endGrouping()
            }
        }

        private func refreshVisibleHostedCardsInPlace(palette: OrbitPalette) {
            guard let tableView else { return }
            let cardWidth = max(220, currentViewportWidth > 1 ? currentViewportWidth : tableView.bounds.width)
            var changedHeights = IndexSet()
            tableView.enumerateAvailableRowViews { rowView, rowIndex in
                guard rows.indices.contains(rowIndex),
                      case let .hostedCard(cardId, view, estimatedHeight) = rows[rowIndex],
                      rowView.numberOfColumns > 0,
                      let cell = rowView.view(atColumn: 0) as? OrbitNativeDiffHostedCardCellView else {
                    return
                }
                cell.configure(view: view, palette: palette)
                cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)
                let measured = cell.measureIdealHeight(forWidth: cardWidth, fallback: estimatedHeight)
                let previous = hostedCardHeightCache[cardId] ?? max(44, estimatedHeight)
                if abs(measured - previous) > 1.0 {
                    hostedCardHeightCache[cardId] = measured
                    changedHeights.insert(rowIndex)
                }
            }
            if !changedHeights.isEmpty {
                NSAnimationContext.beginGrouping()
                NSAnimationContext.current.duration = 0
                tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                NSAnimationContext.endGrouping()
            }
        }

        private func syncColumnWidth() {
            guard let tableView, let scrollView, let column = tableView.tableColumns.first else { return }
            let viewportWidth = max(240, scrollView.contentSize.width)
            if viewportWidth > 1 {
                currentViewportWidth = viewportWidth
            }
            if parent.wrapLines {
                tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
                column.resizingMask = .autoresizingMask
                column.minWidth = 120
                column.maxWidth = 100_000
                scrollView.horizontalScrollElasticity = .none
                if abs(column.width - viewportWidth) > 0.5 {
                    column.width = viewportWidth
                }
                if abs(tableView.frame.width - viewportWidth) > 0.5 {
                    tableView.setFrameSize(NSSize(width: viewportWidth, height: tableView.frame.height))
                }
            } else {
                tableView.columnAutoresizingStyle = .noColumnAutoresizing
                column.resizingMask = []
                let trailingPad: CGFloat = 36
                let desired = ceil(max(viewportWidth, gutterMetrics.codeX + measuredMaxCodeWidth + trailingPad))
                scrollView.horizontalScrollElasticity = desired > viewportWidth + 0.5 ? .automatic : .none
                let widthChanged = abs(column.width - desired) > 0.5
                    || abs(tableView.frame.width - desired) > 0.5
                if widthChanged {
                    column.minWidth = desired
                    column.maxWidth = max(desired, 100_000)
                    column.width = desired
                    tableView.setFrameSize(NSSize(width: desired, height: tableView.frame.height))
                    tableView.tile()
                }
            }
        }

        func scrollToAnchor(_ anchorId: String) {
            guard let tableView,
                  let idx = rows.firstIndex(where: { $0.anchorId == anchorId }) else {
                return
            }
            tableView.scrollRowToVisible(idx)
            let rowRect = tableView.rect(ofRow: idx)
            if let clip = scrollView?.contentView {
                let targetY = max(0, rowRect.midY - clip.bounds.height * 0.35)
                let maxY = max(0, tableView.bounds.height - clip.bounds.height)
                clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: min(targetY, maxY)))
                scrollView?.reflectScrolledClipView(clip)
                currentScrollX = max(0, clip.bounds.origin.x)
                applyViewportPinToVisibleRows()
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.count
        }

        func tableView(_ tableView: NSTableView, heightOfRow rowIndex: Int) -> CGFloat {
            guard rows.indices.contains(rowIndex) else { return fixedSingleLineHeight }
            switch rows[rowIndex] {
            case .contextGap:
                return 26
            case .hunkHeader:
                return 28
            case let .hostedCard(cardId, _, estimatedHeight):
                return max(44, hostedCardHeightCache[cardId] ?? estimatedHeight)
            case let .codeLine(id, _, _, line, _, prestyled, lazyStyle, _, _, _):
                guard parent.wrapLines else {
                    return fixedSingleLineHeight
                }
                let colWidth = max(120, currentViewportWidth - gutterMetrics.codeX - 12)
                let widthBucket = Int(floor(colWidth / 4.0))
                if widthBucket != lastWrappedWidthBucket {
                    lastWrappedWidthBucket = widthBucket
                    wrappedHeightCache.removeAll(keepingCapacity: true)
                }
                if let cached = wrappedHeightCache[id] {
                    return cached
                }
                let attributed = OrbitNativeDiffTableRow.resolveCodeAttributed(
                    line: line,
                    prestyled: prestyled,
                    lazyStyle: lazyStyle
                )
                let rect = attributed.boundingRect(
                    with: NSSize(width: colWidth, height: 10_000),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
                let h = max(fixedSingleLineHeight, ceil(rect.height) + 6)
                wrappedHeightCache[id] = h
                return h
            }
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow rowIndex: Int) -> Bool {
            guard rows.indices.contains(rowIndex) else { return false }
            if case .codeLine = rows[rowIndex] {
                return true
            }
            return false
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row rowIndex: Int) -> NSView? {
            guard rows.indices.contains(rowIndex) else { return nil }
            let palette = parent.palette

            switch rows[rowIndex] {
            case let .codeLine(_, _, lineIndex, line, prefix, prestyled, lazyStyle, isSelectedForComment, isActiveFindMatch, isExpandedContext):
                let attributed = OrbitNativeDiffTableRow.resolveCodeAttributed(
                    line: line,
                    prestyled: prestyled,
                    lazyStyle: lazyStyle
                )
                let cell = (tableView.makeView(withIdentifier: Self.codeCellID, owner: nil) as? OrbitNativeDiffCodeCellView)
                    ?? OrbitNativeDiffCodeCellView(identifier: Self.codeCellID)
                cell.configure(
                    filePath: parent.filePath,
                    lineIndex: lineIndex,
                    line: line,
                    prefix: prefix,
                    attributed: attributed,
                    gutterMetrics: gutterMetrics,
                    wrapLines: parent.wrapLines,
                    isSelectedForComment: isSelectedForComment,
                    isActiveFindMatch: isActiveFindMatch,
                    isExpandedContext: isExpandedContext,
                    palette: palette,
                    onAction: parent.onRowAction
                )
                cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)
                return cell

            case let .hunkHeader(_, _, hunk, headerText, canMutate, isStaged, isMutating):
                let cell = (tableView.makeView(withIdentifier: Self.hunkCellID, owner: nil) as? OrbitNativeDiffHunkHeaderCellView)
                    ?? OrbitNativeDiffHunkHeaderCellView(identifier: Self.hunkCellID)
                cell.configure(
                    headerText: headerText,
                    hunk: hunk,
                    canMutate: canMutate,
                    isStaged: isStaged,
                    isMutating: isMutating,
                    palette: palette,
                    onAction: parent.onHunkAction
                )
                cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)
                return cell

            case let .contextGap(_, gap, gapId, remainingHidden, isLoading):
                let cell = (tableView.makeView(withIdentifier: Self.gapCellID, owner: nil) as? OrbitNativeDiffGapCellView)
                    ?? OrbitNativeDiffGapCellView(identifier: Self.gapCellID)
                cell.configure(
                    gap: gap,
                    gapId: gapId,
                    remainingHidden: remainingHidden,
                    isLoading: isLoading,
                    palette: palette,
                    onExpand: parent.onExpandGap
                )
                cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)
                return cell

            case let .hostedCard(cardId, view, estimatedHeight):
                let cell = (tableView.makeView(withIdentifier: Self.hostedCardCellID, owner: nil) as? OrbitNativeDiffHostedCardCellView)
                    ?? OrbitNativeDiffHostedCardCellView(identifier: Self.hostedCardCellID)
                cell.configure(view: view, palette: palette)
                cell.applyViewportPin(scrollX: currentScrollX, viewportWidth: currentViewportWidth)
                let cardWidth = max(220, currentViewportWidth > 1 ? currentViewportWidth : tableView.bounds.width)
                let measured = cell.measureIdealHeight(forWidth: cardWidth, fallback: estimatedHeight)
                let previous = hostedCardHeightCache[cardId] ?? max(44, estimatedHeight)
                if abs(measured - previous) > 1.0 {
                    hostedCardHeightCache[cardId] = measured
                    DispatchQueue.main.async { [weak self, weak tableView] in
                        guard let self, let tableView, self.rows.indices.contains(rowIndex) else { return }
                        NSAnimationContext.beginGrouping()
                        NSAnimationContext.current.duration = 0
                        tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: rowIndex))
                        NSAnimationContext.endGrouping()
                    }
                }
                return cell
            }
        }
    }
}

// MARK: - Synchronous Zero-Lag NSClipView (Same-Transaction Sticky Pinning Without Responsive-Scroll Drift)

@MainActor
final class OrbitNativeDiffSyncClipView: NSClipView {
    var onViewportChanged: ((_ bounds: NSRect, _ sizeChanged: Bool) -> Void)?

    /// Disabling background responsive scrolling guarantees AppKit never speculatively shifts
    /// `clipView.layer.bounds.origin.x` ahead of our synchronous sticky gutter/hunk-bar commit.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }

    override var bounds: NSRect {
        didSet {
            let sizeChanged = abs(oldValue.width - bounds.width) > 0.001
                || abs(oldValue.height - bounds.height) > 0.001
            onViewportChanged?(bounds, sizeChanged)
        }
    }

    override func scroll(to newOrigin: NSPoint) {
        super.scroll(to: newOrigin)
        onViewportChanged?(bounds, false)
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(newOrigin)
        onViewportChanged?(bounds, false)
    }

    override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        onViewportChanged?(bounds, true)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onViewportChanged?(bounds, true)
    }
}

// MARK: - NSTableView Subclass with Clean Multi-Line ⌘C Copy

@MainActor
final class OrbitNativeDiffNSTableView: NSTableView {
    override class var isCompatibleWithResponsiveScrolling: Bool { false }

    var copyProvider: ((IndexSet) -> String?)?
    var onStepHunk: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods.isEmpty,
           !(window?.firstResponder is NSTextView),
           let chars = event.charactersIgnoringModifiers {
            if chars == "[" {
                onStepHunk?(-1)
                return
            }
            if chars == "]" {
                onStepHunk?(1)
                return
            }
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) {
        let selected = selectedRowIndexes
        guard !selected.isEmpty,
              let text = copyProvider?(selected),
              !text.isEmpty else {
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return !selectedRowIndexes.isEmpty
        }
        return super.validateUserInterfaceItem(item)
    }
}

// MARK: - Quiet Hover-Tinted Pill Action Button for Native Diff Cells

@MainActor
private final class OrbitNativeDiffPillButton: NSButton {
    private var tracking: NSTrackingArea?
    private var isHovered: Bool = false
    private var isDestructive: Bool = false
    private var palette: OrbitPalette = .light

    init(destructive: Bool = false) {
        self.isDestructive = destructive
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 0.5
        font = NSFont.systemFont(ofSize: 11, weight: .medium)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyStyle(title: String, palette: OrbitPalette, destructive: Bool? = nil) {
        if let destructive { isDestructive = destructive }
        self.palette = palette
        self.title = title
        refreshAppearance()
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 14, height: 20)
    }

    override var fittingSize: NSSize {
        intrinsicContentSize
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !OrbitMacScrollPhysicsController.shared.isActivelyScrolling else { return }
        if !isHovered {
            isHovered = true
            refreshAppearance()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if isHovered {
            isHovered = false
            refreshAppearance()
        }
    }

    private func refreshAppearance() {
        let fg: NSColor = {
            if !isEnabled { return NSColor(palette.fgFaint) }
            if isDestructive { return NSColor(isHovered ? palette.danger : palette.fgMuted) }
            return NSColor(isHovered ? palette.fgPrimary : palette.fgSecondary)
        }()
        let bg: NSColor = {
            if !isEnabled { return .clear }
            if isDestructive && isHovered { return NSColor(palette.danger.opacity(0.11)) }
            return NSColor(isHovered ? palette.activeRowFill : palette.elevated.opacity(0.85))
        }()
        let border: NSColor = {
            if isDestructive && isHovered { return NSColor(palette.danger.opacity(0.32)) }
            return NSColor(palette.hairline)
        }()
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: fg,
            ]
        )
        layer?.backgroundColor = bg.cgColor
        layer?.borderColor = border.cgColor
    }
}

// MARK: - Recycled Pure AppKit Diff Code Line Cell (Sticky Gutter + Dedicated ± Column + Pinned Hover Bar)

@MainActor
final class OrbitNativeDiffCodeCellView: NSTableCellView, OrbitNativeDiffViewportPinnable {
    private let codeLabel = NSTextField(labelWithString: "")

    // Sticky left gutter sits ABOVE `codeLabel` so horizontally scrolled code slides underneath.
    private let gutterContainer = NSView()
    private let stripeView = NSView()
    private let oldLineButton = NSButton()
    private let newLineButton = NSButton()
    private let plusButton = NSButton()
    private let gutterDivider = NSView()
    private let signLabel = NSTextField(labelWithString: "")
    private let gutterScrollShadow = CAGradientLayer()
    private let gutterShadowHost = NSView()

    // Sticky right hover actions pin to the visible right edge of the scroll viewport.
    private let hoverBar = NSView()
    private let quoteButton = NSButton()
    private let btwButton = NSButton()

    private var hoverTrackingArea: NSTrackingArea?
    private var isHovered: Bool = false
    private var isSelectedForComment: Bool = false
    private var allowsComment: Bool = true
    private var allowsHoverActions: Bool = true

    private var currentFilePath: String = ""
    private var currentLineIndex: Int = 0
    private var currentLine: FfiDiffLine?
    private var currentPrefix: String = ""
    private var currentPalette: OrbitPalette = .light
    private var currentGutterMetrics: OrbitNativeDiffGutterMetrics = .compute(maxLineNumber: 999)
    private var pinnedScrollX: CGFloat = 0
    private var pinnedViewportWidth: CGFloat = 0
    private var onAction: ((OrbitDiffRowAction) -> Void)?

    // Exposed for deterministic layout regression tests.
    var stickyGutterOriginXForTest: CGFloat { gutterContainer.frame.origin.x }
    var hoverBarFrameForTest: NSRect { hoverBar.frame }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true
        setupSubviews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSubviews() {
        codeLabel.isEditable = false
        codeLabel.isSelectable = true
        codeLabel.isBordered = false
        codeLabel.drawsBackground = false
        codeLabel.allowsEditingTextAttributes = false
        codeLabel.lineBreakMode = .byClipping
        codeLabel.maximumNumberOfLines = 1
        codeLabel.cell?.truncatesLastVisibleLine = false
        addSubview(codeLabel)

        gutterContainer.wantsLayer = true
        addSubview(gutterContainer)

        stripeView.wantsLayer = true
        gutterContainer.addSubview(stripeView)

        for btn in [oldLineButton, newLineButton] {
            btn.isBordered = false
            btn.alignment = .right
            btn.target = self
            btn.action = #selector(handleCommentClick(_:))
            btn.toolTip = OrbitL10n.tr("Click line to comment, ⇧Click to extend range")
            gutterContainer.addSubview(btn)
        }

        plusButton.isBordered = false
        plusButton.bezelStyle = .inline
        plusButton.wantsLayer = true
        plusButton.layer?.cornerRadius = 4
        plusButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: OrbitL10n.tr("Add Inline Review Comment"))
        plusButton.imagePosition = .imageOnly
        plusButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
        plusButton.target = self
        plusButton.action = #selector(handleCommentClick(_:))
        plusButton.toolTip = OrbitL10n.tr("Add Inline Review Comment (⇧Click for multi-line range)")
        plusButton.isHidden = true
        gutterContainer.addSubview(plusButton)

        gutterDivider.wantsLayer = true
        gutterContainer.addSubview(gutterDivider)

        signLabel.isEditable = false
        signLabel.isSelectable = false
        signLabel.isBordered = false
        signLabel.drawsBackground = false
        signLabel.alignment = .center
        gutterContainer.addSubview(signLabel)

        gutterShadowHost.wantsLayer = true
        gutterShadowHost.isHidden = true
        gutterScrollShadow.startPoint = CGPoint(x: 0, y: 0.5)
        gutterScrollShadow.endPoint = CGPoint(x: 1, y: 0.5)
        gutterShadowHost.layer?.addSublayer(gutterScrollShadow)
        addSubview(gutterShadowHost)

        hoverBar.wantsLayer = true
        hoverBar.layer?.cornerRadius = 6
        hoverBar.layer?.borderWidth = 0.5
        hoverBar.isHidden = true

        quoteButton.isBordered = false
        quoteButton.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: OrbitL10n.tr("Quote to Composer"))
        quoteButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        quoteButton.target = self
        quoteButton.action = #selector(handleQuoteClick(_:))
        quoteButton.toolTip = OrbitL10n.tr("Quote to Composer")
        hoverBar.addSubview(quoteButton)

        btwButton.isBordered = false
        btwButton.image = NSImage(systemSymbolName: "bubble.left.and.text.bubble.right", accessibilityDescription: OrbitL10n.tr("Ask /btw about this line"))
        btwButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        btwButton.target = self
        btwButton.action = #selector(handleBtwClick(_:))
        btwButton.toolTip = OrbitL10n.tr("Ask /btw about this line")
        hoverBar.addSubview(btwButton)

        addSubview(hoverBar)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        if OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
            return
        }
        if !isHovered {
            isHovered = true
            syncHoverChrome()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if isHovered {
            isHovered = false
            syncHoverChrome()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
        hoverBar.isHidden = true
        plusButton.isHidden = true
    }

    func configure(
        filePath: String,
        lineIndex: Int,
        line: FfiDiffLine,
        prefix: String,
        attributed: NSAttributedString,
        gutterMetrics: OrbitNativeDiffGutterMetrics,
        wrapLines: Bool,
        isSelectedForComment: Bool,
        isActiveFindMatch: Bool,
        isExpandedContext: Bool,
        palette: OrbitPalette,
        onAction: @escaping (OrbitDiffRowAction) -> Void
    ) {
        self.currentFilePath = filePath
        self.currentLineIndex = lineIndex
        self.currentLine = line
        self.currentPrefix = prefix
        self.currentPalette = palette
        self.currentGutterMetrics = gutterMetrics
        self.isSelectedForComment = isSelectedForComment
        self.allowsComment = (line.kind != .meta && !isExpandedContext)
        self.allowsHoverActions = (line.kind != .meta)
        self.onAction = onAction

        let canvasNS = NSColor(palette.canvas)
        let rowBgColor: NSColor
        let gutterBgColor: NSColor
        if isSelectedForComment {
            let tint = NSColor(palette.accentSky)
            let a: CGFloat = palette.isDark ? 0.16 : 0.12
            rowBgColor = tint.withAlphaComponent(a)
            gutterBgColor = orbitOpaqueBlendedColor(base: canvasNS, overlay: tint, alpha: a + 0.04)
        } else if isActiveFindMatch {
            let tint = NSColor(palette.warning)
            let a: CGFloat = palette.isDark ? 0.14 : 0.12
            rowBgColor = tint.withAlphaComponent(a)
            gutterBgColor = orbitOpaqueBlendedColor(base: canvasNS, overlay: tint, alpha: a)
        } else if isExpandedContext {
            let tint = NSColor(palette.drawer)
            rowBgColor = tint.withAlphaComponent(0.45)
            gutterBgColor = orbitOpaqueBlendedColor(base: canvasNS, overlay: tint, alpha: 0.65)
        } else {
            switch line.kind {
            case .added:
                let tint = NSColor(palette.added)
                let bodyA: CGFloat = palette.isDark ? 0.11 : 0.09
                let gutterA: CGFloat = palette.isDark ? 0.17 : 0.14
                rowBgColor = tint.withAlphaComponent(bodyA)
                gutterBgColor = orbitOpaqueBlendedColor(base: canvasNS, overlay: tint, alpha: gutterA)
            case .removed:
                let tint = NSColor(palette.removed)
                let bodyA: CGFloat = palette.isDark ? 0.11 : 0.09
                let gutterA: CGFloat = palette.isDark ? 0.17 : 0.14
                rowBgColor = tint.withAlphaComponent(bodyA)
                gutterBgColor = orbitOpaqueBlendedColor(base: canvasNS, overlay: tint, alpha: gutterA)
            case .hunkHeader:
                let tint = NSColor(palette.subtleFill)
                rowBgColor = tint.withAlphaComponent(0.55)
                gutterBgColor = orbitOpaqueBlendedColor(base: canvasNS, overlay: tint, alpha: 0.7)
            case .meta, .context:
                rowBgColor = .clear
                gutterBgColor = orbitOpaqueBlendedColor(base: canvasNS, overlay: nil, alpha: 0)
            }
        }
        layer?.backgroundColor = rowBgColor.cgColor
        gutterContainer.layer?.backgroundColor = gutterBgColor.cgColor
        gutterDivider.layer?.backgroundColor = NSColor(palette.hairline.opacity(0.65)).cgColor

        let shadowAlpha: CGFloat = palette.isDark ? 0.28 : 0.08
        gutterScrollShadow.colors = [
            NSColor.black.withAlphaComponent(shadowAlpha).cgColor,
            NSColor.black.withAlphaComponent(0.0).cgColor,
        ]

        stripeView.layer?.backgroundColor = isSelectedForComment
            ? NSColor(palette.accentSky).cgColor
            : NSColor.clear.cgColor

        let numFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: isSelectedForComment ? .semibold : .regular)
        let numColor: NSColor = {
            if isSelectedForComment { return NSColor(palette.fgPrimary) }
            switch line.kind {
            case .added: return NSColor(palette.added.opacity(palette.isDark ? 0.78 : 0.72))
            case .removed: return NSColor(palette.removed.opacity(palette.isDark ? 0.78 : 0.72))
            default: return NSColor(palette.fgFaint)
            }
        }()
        let numStyle = NSMutableParagraphStyle()
        numStyle.alignment = .right
        let numAttrs: [NSAttributedString.Key: Any] = [
            .font: numFont,
            .foregroundColor: numColor,
            .paragraphStyle: numStyle,
        ]
        oldLineButton.attributedTitle = NSAttributedString(
            string: line.oldLine.map(String.init) ?? "",
            attributes: numAttrs
        )
        newLineButton.attributedTitle = NSAttributedString(
            string: line.newLine.map(String.init) ?? "",
            attributes: numAttrs
        )
        oldLineButton.isEnabled = allowsComment
        newLineButton.isEnabled = allowsComment

        let signGlyph: String = {
            switch line.kind {
            case .added: return "+"
            case .removed: return "−"
            default: return ""
            }
        }()
        let signColor: NSColor = {
            switch line.kind {
            case .added: return NSColor(palette.added)
            case .removed: return NSColor(palette.removed)
            default: return NSColor(palette.fgFaint)
            }
        }()
        signLabel.stringValue = signGlyph
        signLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
        signLabel.textColor = signColor

        codeLabel.lineBreakMode = wrapLines ? .byCharWrapping : .byClipping
        codeLabel.maximumNumberOfLines = wrapLines ? 0 : 1
        codeLabel.attributedStringValue = attributed

        hoverBar.layer?.backgroundColor = NSColor(palette.elevated.opacity(0.96)).cgColor
        hoverBar.layer?.borderColor = NSColor(palette.hairline).cgColor
        quoteButton.contentTintColor = NSColor(palette.fgMuted)
        btwButton.contentTintColor = NSColor(palette.fgMuted)

        syncHoverChrome()
        needsLayout = true
    }

    func applyViewportPin(scrollX: CGFloat, viewportWidth: CGFloat) {
        pinnedScrollX = max(0, scrollX)
        pinnedViewportWidth = max(0, viewportWidth)
        guard bounds.width > 0, bounds.height > 0 else { return }
        layoutPinnedChrome(forceFullLayout: false)
    }

    private func syncHoverChrome() {
        let showPlus = allowsComment && (isHovered || isSelectedForComment)
        plusButton.isHidden = !showPlus
        plusButton.contentTintColor = NSColor(isSelectedForComment ? currentPalette.onPrimary : currentPalette.fgPrimary)
        plusButton.layer?.backgroundColor = isSelectedForComment
            ? NSColor(currentPalette.accentSky).cgColor
            : NSColor(currentPalette.elevated).cgColor
        plusButton.layer?.borderWidth = isSelectedForComment ? 0 : 0.5
        plusButton.layer?.borderColor = NSColor(currentPalette.borderStrong).cgColor
        hoverBar.isHidden = !(isHovered && allowsHoverActions)
    }

    private func layoutPinnedChrome(forceFullLayout: Bool) {
        let h = bounds.height
        let w = bounds.width
        guard w > 0, h > 0 else { return }
        let m = currentGutterMetrics
        let effectiveViewportW = pinnedViewportWidth > 1 ? pinnedViewportWidth : w
        let maxPinX = max(0, w - min(w, effectiveViewportW))
        let sx = min(max(0, pinnedScrollX), maxPinX)

        let needsChildLayout = forceFullLayout
            || abs(gutterContainer.frame.width - m.stickyGutterWidth) > 0.25
            || abs(gutterContainer.frame.height - h) > 0.25

        if needsChildLayout {
            gutterContainer.frame = NSRect(x: sx, y: 0, width: m.stickyGutterWidth, height: h)
            stripeView.frame = NSRect(x: 0, y: 0, width: 2.5, height: h)

            let numH: CGFloat = min(16, max(14, h - 4))
            // Keep single-line rows centered; align multi-line wrapped rows with the first line of code.
            let numY: CGFloat = h > 28 ? max(2, h - numH - 3) : floor((h - numH) * 0.5)
            let plusY: CGFloat = h > 28 ? max(2, h - 16 - 3) : floor((h - 16) * 0.5)
            let signY: CGFloat = h > 28 ? max(2, h - 15 - 3) : floor((h - 15) * 0.5)
            oldLineButton.frame = NSRect(x: m.oldLineX, y: numY, width: m.lineColWidth, height: numH)
            newLineButton.frame = NSRect(x: m.newLineX, y: numY, width: m.lineColWidth, height: numH)
            plusButton.frame = NSRect(x: 3, y: plusY, width: 16, height: 16)
            gutterDivider.frame = NSRect(x: m.dividerX, y: 0, width: 0.5, height: h)
            signLabel.frame = NSRect(x: m.signX, y: signY, width: m.signWidth, height: 15)
        } else if abs(gutterContainer.frame.origin.x - sx) > 0.001 {
            gutterContainer.setFrameOrigin(NSPoint(x: sx, y: 0))
        }

        let showShadow = sx > 0.5
        if gutterShadowHost.isHidden == showShadow {
            gutterShadowHost.isHidden = !showShadow
        }
        if showShadow {
            let shadowX = sx + m.stickyGutterWidth
            if abs(gutterShadowHost.frame.height - h) > 0.25 || abs(gutterShadowHost.frame.width - 8) > 0.25 {
                gutterShadowHost.frame = NSRect(x: shadowX, y: 0, width: 8, height: h)
                gutterScrollShadow.frame = gutterShadowHost.bounds
            } else if abs(gutterShadowHost.frame.origin.x - shadowX) > 0.001 {
                gutterShadowHost.setFrameOrigin(NSPoint(x: shadowX, y: 0))
            }
        }

        let barW: CGFloat = 50
        let barH: CGFloat = 20
        let visibleRight = min(w, sx + effectiveViewportW)
        let barX = max(sx + m.stickyGutterWidth + 4, visibleRight - barW - 8)
        let barY: CGFloat = h > 28 ? max(2, h - barH - 2) : floor((h - barH) * 0.5)
        if needsChildLayout || abs(hoverBar.frame.width - barW) > 0.25 || abs(hoverBar.frame.height - barH) > 0.25 {
            hoverBar.frame = NSRect(x: barX, y: barY, width: barW, height: barH)
            quoteButton.frame = NSRect(x: 4, y: 1, width: 20, height: 18)
            btwButton.frame = NSRect(x: 26, y: 1, width: 20, height: 18)
        } else if abs(hoverBar.frame.origin.x - barX) > 0.001 || abs(hoverBar.frame.origin.y - barY) > 0.001 {
            hoverBar.setFrameOrigin(NSPoint(x: barX, y: barY))
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let w = bounds.width
        let m = currentGutterMetrics
        let codeH = max(15, h - 4)
        codeLabel.frame = NSRect(
            x: m.codeX,
            y: floor((h - codeH) * 0.5),
            width: max(20, w - m.codeX - 8),
            height: codeH
        )
        layoutPinnedChrome(forceFullLayout: true)
    }

    @objc private func handleCommentClick(_ sender: Any?) {
        guard allowsComment, let line = currentLine else { return }
        let side: OrbitDiffSide = line.kind == .removed ? .old : .new
        let lineNum = (side == .old ? line.oldLine : line.newLine).map(Int.init)
        let isShift = NSEvent.modifierFlags.contains(.shift)
        onAction?(
            .comment(
                filePath: currentFilePath,
                lineIndex: currentLineIndex,
                side: side,
                lineNumber: lineNum,
                isShift: isShift
            )
        )
    }

    @objc private func handleQuoteClick(_ sender: Any?) {
        guard let line = currentLine else { return }
        let side: OrbitDiffSide = line.kind == .removed ? .old : .new
        let lineNum = (side == .old ? line.oldLine : line.newLine).map(Int.init)
        onAction?(
            .quote(
                filePath: currentFilePath,
                lineNumber: lineNum,
                prefix: currentPrefix,
                content: line.content
            )
        )
    }

    @objc private func handleBtwClick(_ sender: Any?) {
        guard let line = currentLine else { return }
        let side: OrbitDiffSide = line.kind == .removed ? .old : .new
        let lineNum = (side == .old ? line.oldLine : line.newLine).map(Int.init)
        onAction?(
            .askBtw(
                filePath: currentFilePath,
                lineNumber: lineNum,
                prefix: currentPrefix,
                content: line.content
            )
        )
    }
}

// MARK: - Recycled Pure AppKit Hunk Header Cell (Viewport-Pinned Actions & Two-Tone Range/Context)

@MainActor
final class OrbitNativeDiffHunkHeaderCellView: NSTableCellView, OrbitNativeDiffViewportPinnable {
    private let topHairline = NSView()
    private let bottomHairline = NSView()
    private let viewportBar = NSView()
    private let headerLabel = NSTextField(labelWithString: "")
    private let primaryActionButton = OrbitNativeDiffPillButton(destructive: false)
    private let discardButton = OrbitNativeDiffPillButton(destructive: true)
    private let btwButton = NSButton()

    private var currentHunk: OrbitDiffHunk?
    private var isStaged: Bool = false
    private var pinnedScrollX: CGFloat = 0
    private var pinnedViewportWidth: CGFloat = 0
    private var onAction: ((OrbitDiffHunk, OrbitMacNativeUnifiedDiffTableView.OrbitNativeDiffHunkAction) -> Void)?

    // Exposed for deterministic viewport-pinning regression tests.
    var viewportBarFrameForTest: NSRect { viewportBar.frame }
    var primaryActionButtonFrameInCellForTest: NSRect {
        NSRect(
            x: viewportBar.frame.origin.x + primaryActionButton.frame.origin.x,
            y: primaryActionButton.frame.origin.y,
            width: primaryActionButton.frame.width,
            height: primaryActionButton.frame.height
        )
    }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true

        topHairline.wantsLayer = true
        bottomHairline.wantsLayer = true
        addSubview(topHairline)
        addSubview(bottomHairline)

        addSubview(viewportBar)

        headerLabel.lineBreakMode = .byTruncatingTail
        viewportBar.addSubview(headerLabel)

        primaryActionButton.target = self
        primaryActionButton.action = #selector(handlePrimaryAction(_:))
        viewportBar.addSubview(primaryActionButton)

        discardButton.target = self
        discardButton.action = #selector(handleDiscard(_:))
        viewportBar.addSubview(discardButton)

        btwButton.isBordered = false
        btwButton.image = NSImage(systemSymbolName: "bubble.left.and.text.bubble.right", accessibilityDescription: OrbitL10n.tr("Ask /btw about this hunk"))
        btwButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        btwButton.target = self
        btwButton.action = #selector(handleBtw(_:))
        btwButton.toolTip = OrbitL10n.tr("Ask /btw about this hunk")
        viewportBar.addSubview(btwButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        headerText: String,
        hunk: OrbitDiffHunk?,
        canMutate: Bool,
        isStaged: Bool,
        isMutating: Bool,
        palette: OrbitPalette,
        onAction: @escaping (OrbitDiffHunk, OrbitMacNativeUnifiedDiffTableView.OrbitNativeDiffHunkAction) -> Void
    ) {
        self.currentHunk = hunk
        self.isStaged = isStaged
        self.onAction = onAction

        layer?.backgroundColor = NSColor(palette.subtleFill.opacity(palette.isDark ? 0.55 : 0.65)).cgColor
        topHairline.layer?.backgroundColor = NSColor(palette.hairline.opacity(0.65)).cgColor
        bottomHairline.layer?.backgroundColor = NSColor(palette.hairline.opacity(0.65)).cgColor

        headerLabel.attributedStringValue = OrbitDiffHunkHeaderFormatter.attributedNSHeader(headerText, palette: palette)
        btwButton.contentTintColor = NSColor(palette.fgMuted)

        let showMutate = canMutate && hunk != nil
        primaryActionButton.isHidden = !showMutate
        primaryActionButton.isEnabled = !isMutating
        primaryActionButton.applyStyle(
            title: isStaged ? OrbitL10n.tr("Unstage") : OrbitL10n.tr("Stage"),
            palette: palette,
            destructive: false
        )
        discardButton.isHidden = !(showMutate && !isStaged)
        discardButton.isEnabled = !isMutating
        discardButton.applyStyle(
            title: OrbitL10n.tr("Discard"),
            palette: palette,
            destructive: true
        )
        btwButton.isHidden = (hunk == nil)
        needsLayout = true
    }

    func applyViewportPin(scrollX: CGFloat, viewportWidth: CGFloat) {
        pinnedScrollX = max(0, scrollX)
        pinnedViewportWidth = max(0, viewportWidth)
        guard bounds.width > 0, bounds.height > 0 else { return }
        layoutViewportBar(forceFullLayout: false)
    }

    private func layoutViewportBar(forceFullLayout: Bool) {
        let h = bounds.height
        let w = bounds.width
        guard w > 0, h > 0 else { return }
        let effectiveViewportW = pinnedViewportWidth > 1 ? pinnedViewportWidth : w
        let barW = min(w, effectiveViewportW)
        let barX = min(pinnedScrollX, max(0, w - barW))

        let needsChildLayout = forceFullLayout
            || abs(viewportBar.frame.width - barW) > 0.25
            || abs(viewportBar.frame.height - h) > 0.25

        if !needsChildLayout {
            if abs(viewportBar.frame.origin.x - barX) > 0.001 {
                viewportBar.setFrameOrigin(NSPoint(x: barX, y: 0))
            }
            return
        }

        viewportBar.frame = NSRect(x: barX, y: 0, width: barW, height: h)

        var rightCursor = barW - 10
        if !btwButton.isHidden {
            btwButton.frame = NSRect(x: rightCursor - 22, y: floor((h - 20) * 0.5), width: 22, height: 20)
            rightCursor -= 26
        }
        if !discardButton.isHidden {
            let sz = discardButton.fittingSize
            discardButton.frame = NSRect(x: rightCursor - sz.width, y: floor((h - sz.height) * 0.5), width: sz.width, height: sz.height)
            rightCursor -= (sz.width + 5)
        }
        if !primaryActionButton.isHidden {
            let sz = primaryActionButton.fittingSize
            primaryActionButton.frame = NSRect(x: rightCursor - sz.width, y: floor((h - sz.height) * 0.5), width: sz.width, height: sz.height)
            rightCursor -= (sz.width + 8)
        }
        headerLabel.frame = NSRect(x: 10, y: floor((h - 15) * 0.5), width: max(40, rightCursor - 10), height: 15)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        topHairline.frame = NSRect(x: 0, y: h - 0.5, width: w, height: 0.5)
        bottomHairline.frame = NSRect(x: 0, y: 0, width: w, height: 0.5)
        layoutViewportBar(forceFullLayout: true)
    }

    @objc private func handlePrimaryAction(_ sender: Any?) {
        guard let hunk = currentHunk else { return }
        onAction?(hunk, isStaged ? .unstage : .stage)
    }

    @objc private func handleDiscard(_ sender: Any?) {
        guard let hunk = currentHunk else { return }
        onAction?(hunk, .discard)
    }

    @objc private func handleBtw(_ sender: Any?) {
        guard let hunk = currentHunk else { return }
        onAction?(hunk, .askBtw)
    }
}

// MARK: - Recycled Pure AppKit Context Gap Expansion Cell (Viewport-Pinned + Hover Highlight)

@MainActor
private final class OrbitNativeDiffGapCellView: NSTableCellView, OrbitNativeDiffViewportPinnable {
    private let viewportBar = NSView()
    private let iconView = NSImageView()
    private let expand20Button = NSButton()
    private let dotLabel = NSTextField(labelWithString: "·")
    private let expandAllButton = NSButton()

    private var currentGap: OrbitDiffContextGap?
    private var currentGapId: String = ""
    private var currentPalette: OrbitPalette = .light
    private var isHovered: Bool = false
    private var tracking: NSTrackingArea?
    private var pinnedScrollX: CGFloat = 0
    private var pinnedViewportWidth: CGFloat = 0
    private var onExpand: ((OrbitDiffContextGap, String, Bool) -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true

        addSubview(viewportBar)

        iconView.image = NSImage(systemSymbolName: "arrow.up.and.down", accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        viewportBar.addSubview(iconView)

        for btn in [expand20Button, expandAllButton] {
            btn.isBordered = false
            btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            btn.target = self
            viewportBar.addSubview(btn)
        }
        dotLabel.font = NSFont.systemFont(ofSize: 11)
        dotLabel.isEditable = false
        dotLabel.isSelectable = false
        dotLabel.isBordered = false
        dotLabel.drawsBackground = false
        viewportBar.addSubview(dotLabel)

        expand20Button.action = #selector(handleExpand20(_:))
        expandAllButton.action = #selector(handleExpandAll(_:))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !OrbitMacScrollPhysicsController.shared.isActivelyScrolling else { return }
        if !isHovered {
            isHovered = true
            layer?.backgroundColor = NSColor(currentPalette.subtleFill.opacity(0.9)).cgColor
        }
    }

    override func mouseExited(with event: NSEvent) {
        if isHovered {
            isHovered = false
            layer?.backgroundColor = NSColor(currentPalette.drawer.opacity(0.6)).cgColor
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
    }

    func configure(
        gap: OrbitDiffContextGap,
        gapId: String,
        remainingHidden: Int,
        isLoading: Bool,
        palette: OrbitPalette,
        onExpand: @escaping (OrbitDiffContextGap, String, Bool) -> Void
    ) {
        self.currentGap = gap
        self.currentGapId = gapId
        self.currentPalette = palette
        self.onExpand = onExpand

        layer?.backgroundColor = NSColor(isHovered ? palette.subtleFill.opacity(0.9) : palette.drawer.opacity(0.6)).cgColor
        iconView.contentTintColor = NSColor(palette.fgMuted)
        dotLabel.textColor = NSColor(palette.fgFaint)

        let showExpand20 = remainingHidden > 20
        expand20Button.isHidden = !showExpand20
        dotLabel.isHidden = !showExpand20
        expand20Button.isEnabled = !isLoading
        expand20Button.attributedTitle = NSAttributedString(
            string: OrbitL10n.tr("Expand 20 lines"),
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor(palette.fgSecondary),
            ]
        )

        expandAllButton.isEnabled = !isLoading
        expandAllButton.attributedTitle = NSAttributedString(
            string: OrbitL10n.fmt("Show all %d hidden lines", remainingHidden),
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor(palette.fgMuted),
            ]
        )
        needsLayout = true
    }

    func applyViewportPin(scrollX: CGFloat, viewportWidth: CGFloat) {
        pinnedScrollX = max(0, scrollX)
        pinnedViewportWidth = max(0, viewportWidth)
        guard bounds.width > 0, bounds.height > 0 else { return }
        layoutViewportBar(forceFullLayout: false)
    }

    private func layoutViewportBar(forceFullLayout: Bool) {
        let h = bounds.height
        let w = bounds.width
        guard w > 0, h > 0 else { return }
        let effectiveViewportW = pinnedViewportWidth > 1 ? pinnedViewportWidth : w
        let barW = min(w, effectiveViewportW)
        let barX = min(pinnedScrollX, max(0, w - barW))

        let needsChildLayout = forceFullLayout
            || abs(viewportBar.frame.width - barW) > 0.25
            || abs(viewportBar.frame.height - h) > 0.25

        if !needsChildLayout {
            if abs(viewportBar.frame.origin.x - barX) > 0.001 {
                viewportBar.setFrameOrigin(NSPoint(x: barX, y: 0))
            }
            return
        }

        viewportBar.frame = NSRect(x: barX, y: 0, width: barW, height: h)

        var x: CGFloat = 10
        iconView.frame = NSRect(x: x, y: floor((h - 14) * 0.5), width: 14, height: 14)
        x += 22
        if !expand20Button.isHidden {
            let sz = expand20Button.fittingSize
            expand20Button.frame = NSRect(x: x, y: floor((h - sz.height) * 0.5), width: sz.width, height: sz.height)
            x += sz.width + 6
            let dotSz = dotLabel.fittingSize
            dotLabel.frame = NSRect(x: x, y: floor((h - dotSz.height) * 0.5), width: dotSz.width, height: dotSz.height)
            x += dotSz.width + 6
        }
        let allSz = expandAllButton.fittingSize
        expandAllButton.frame = NSRect(x: x, y: floor((h - allSz.height) * 0.5), width: allSz.width, height: allSz.height)
    }

    override func layout() {
        super.layout()
        layoutViewportBar(forceFullLayout: true)
    }

    @objc private func handleExpand20(_ sender: Any?) {
        guard let gap = currentGap else { return }
        onExpand?(gap, currentGapId, false)
    }

    @objc private func handleExpandAll(_ sender: Any?) {
        guard let gap = currentGap else { return }
        onExpand?(gap, currentGapId, true)
    }
}

// MARK: - Recycled SwiftUI Supplement Cell (Viewport-Pinned Inline Comments & Patrol Cards)

@MainActor
private final class OrbitNativeDiffHostedCardCellView: NSTableCellView, OrbitNativeDiffViewportPinnable {
    private var hostingController: NSHostingController<AnyView>?
    private var pinnedScrollX: CGFloat = 0
    private var pinnedViewportWidth: CGFloat = 0

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(view: AnyView, palette: OrbitPalette) {
        layer?.backgroundColor = NSColor(palette.canvas).cgColor
        if let existing = hostingController {
            existing.rootView = view
        } else {
            let controller = NSHostingController(rootView: view)
            controller.sizingOptions = []
            addSubview(controller.view)
            hostingController = controller
        }
        layoutHostedCard()
    }

    func applyViewportPin(scrollX: CGFloat, viewportWidth: CGFloat) {
        pinnedScrollX = max(0, scrollX)
        pinnedViewportWidth = max(0, viewportWidth)
        layoutHostedCard()
    }

    func measureIdealHeight(forWidth width: CGFloat, fallback: CGFloat) -> CGFloat {
        guard let controller = hostingController, width > 1 else { return max(44, fallback) }
        let clampedW = max(220, width)
        let measured = controller.sizeThatFits(in: NSSize(width: clampedW, height: 4_000)).height
        guard measured.isFinite, measured > 1 else { return max(44, fallback) }
        return max(44, ceil(measured))
    }

    private func layoutHostedCard() {
        guard let host = hostingController?.view, bounds.width > 0, bounds.height > 0 else { return }
        let effectiveViewportW = pinnedViewportWidth > 1 ? pinnedViewportWidth : bounds.width
        let cardW = min(bounds.width, effectiveViewportW)
        let cardX = min(pinnedScrollX, max(0, bounds.width - cardW))
        if abs(host.frame.width - cardW) > 0.25 || abs(host.frame.height - bounds.height) > 0.25 {
            host.frame = NSRect(x: cardX, y: 0, width: cardW, height: bounds.height)
        } else if abs(host.frame.origin.x - cardX) > 0.001 {
            host.setFrameOrigin(NSPoint(x: cardX, y: 0))
        }
    }

    override func layout() {
        super.layout()
        layoutHostedCard()
    }
}
