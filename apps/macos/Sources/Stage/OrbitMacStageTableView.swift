import OrbitAppleDesign
import os
import SwiftUI

// MARK: - Native Markdown Table View (Shared OrbitAppleDesign Column Solver + Single-Pass Grid Layout)

/// Thread-safe synchronous viewport-width bridge populated by `OrbitTableViewportWidthCaptureLayout`
/// before `ScrollView(.horizontal)` measures `OrbitMacTableGridLayout` in the exact same layout pass
/// (eliminating `GeometryReader` + `@State containerWidth` double-pass re-layouts).
final class OrbitTableViewportWidthBox: Sendable {
    private let state = OSAllocatedUnfairLock<CGFloat>(initialState: 0)

    var width: CGFloat {
        state.withLock { $0 }
    }

    func update(_ raw: CGFloat) {
        guard raw.isFinite, raw > 1 else { return }
        let quantized = floor(raw)
        state.withLock { current in
            if abs(current - quantized) > 0.5 {
                current = quantized
            }
        }
    }
}

private struct OrbitTableViewportWidthCaptureLayout: Layout {
    let box: OrbitTableViewportWidthBox

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        if let w = proposal.width, w.isFinite, w > 1 {
            box.update(w)
        }
        return child.sizeThatFits(proposal)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let child = subviews.first else { return }
        if bounds.width.isFinite, bounds.width > 1 {
            box.update(bounds.width)
        }
        child.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct OrbitTableViewportWidthObserverModifier: ViewModifier {
    let onWidthChange: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onGeometryChange(for: CGFloat.self) { proxy in
                floor(proxy.size.width)
            } action: { nextWidth in
                onWidthChange(nextWidth)
            }
        } else {
            content.background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            onWidthChange(floor(proxy.size.width))
                        }
                        .onChange(of: floor(proxy.size.width)) { _, nextWidth in
                            onWidthChange(nextWidth)
                        }
                }
            )
        }
    }
}

/// Forwarding alias around `OrbitAppleDesign.OrbitTableColumnWidthSolver` preserving 100% test & call-site compatibility.
enum OrbitMacTableColumnWidthSolver {
    static let minCellFloor: CGFloat = OrbitTableColumnWidthSolver.minCellFloor
    static let minComfortableColumnWidth: CGFloat = OrbitTableColumnWidthSolver.minComfortableColumnWidth
    static let maxHorizontalScrollColumnWidth: CGFloat = OrbitTableColumnWidthSolver.maxHorizontalScrollColumnWidth

    static func resolveColumnWidths(
        naturalWidths: [CGFloat],
        viewportWidth: CGFloat
    ) -> [CGFloat] {
        OrbitTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: naturalWidths,
            viewportWidth: viewportWidth
        )
    }
}

/// Forwarding SwiftUI `Layout` around `OrbitAppleDesign.OrbitTableGridLayout` bridging `FfiTableAlignment`.
struct OrbitMacTableGridLayout: Layout {
    typealias Cache = OrbitTableGridLayout.Cache

    let columnCount: Int
    let rowCount: Int
    let hasHeader: Bool
    let alignments: [FfiTableAlignment]
    let viewportWidth: CGFloat
    var viewportWidthBox: OrbitTableViewportWidthBox? = nil

    private var underlyingLayout: OrbitTableGridLayout {
        let boxWidth = viewportWidthBox?.width ?? 0
        let resolvedViewport = boxWidth > 1 ? boxWidth : viewportWidth
        return OrbitTableGridLayout(
            columnCount: columnCount,
            rowCount: rowCount,
            hasHeader: hasHeader,
            alignments: alignments.map(Self.mapAlignment),
            viewportWidth: resolvedViewport,
            dividerHeight: 0.5
        )
    }

    private static func mapAlignment(_ ffi: FfiTableAlignment) -> OrbitTableColumnAlignment {
        switch ffi {
        case .center: return .center
        case .right: return .right
        case .left, .none: return .left
        }
    }

    func makeCache(subviews: Subviews) -> Cache {
        underlyingLayout.makeCache(subviews: subviews)
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        underlyingLayout.updateCache(&cache, subviews: subviews)
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        underlyingLayout.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        underlyingLayout.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
    }
}

struct OrbitMacStageTableView: View, Equatable {
    /// Above this cell count (or when `preferLightweightCells` is enabled for virtualized document
    /// previews), table cells render with pure cached SwiftUI `Text(AttributedString)` instead of
    /// spawning `rows * cols` AppKit `NSTextView` + `NSLayoutManager` + `CALayer` instances.
    static let maxInteractiveAppKitCells: Int = 24

    let alignments: [FfiTableAlignment]
    let headers: [FfiTableCell]
    let rows: [FfiTableRow]
    let fontSize: CGFloat
    let codeSize: CGFloat
    let palette: OrbitPalette
    let highlightQuery: String
    let subagentMatcher: OrbitSubagentNameMatcher?
    let subagentKeyTag: Int
    var preferLightweightCells: Bool = false

    @State private var viewportWidthBox = OrbitTableViewportWidthBox()
    /// Observed value-type viewport width feeding `OrbitMacTableGridLayout.viewportWidth`.
    /// Passing a value-type `CGFloat` into the layout inside `ScrollView(.horizontal)` forces
    /// SwiftUI's AttributeGraph to invalidate BOTH the inner grid layout AND the enclosing
    /// horizontal `ScrollView`'s cached outer `sizeThatFits` height whenever Stage width changes
    /// (window resize, Inspector open/close, Overview dock/undock), preventing stale document
    /// heights (`docH < descMaxY`) that clip the bottom of the conversation beneath Composer.
    @State private var measuredViewportWidth: CGFloat = 0

    static func == (lhs: OrbitMacStageTableView, rhs: OrbitMacStageTableView) -> Bool {
        lhs.fontSize == rhs.fontSize
            && lhs.codeSize == rhs.codeSize
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.subagentKeyTag == rhs.subagentKeyTag
            && lhs.preferLightweightCells == rhs.preferLightweightCells
            && lhs.alignments == rhs.alignments
            && lhs.headers == rhs.headers
            && lhs.rows == rhs.rows
    }

    private var columnCount: Int {
        max(headers.count, rows.map(\.cells.count).max() ?? 0)
    }

    private var hasHeader: Bool { !headers.isEmpty }
    private var totalRowCount: Int { (hasHeader ? 1 : 0) + rows.count }

    private var shouldUseLightweightCells: Bool {
        preferLightweightCells || (totalRowCount * columnCount > Self.maxInteractiveAppKitCells)
    }

    private func syncMeasuredViewportWidth(_ rawWidth: CGFloat) {
        guard rawWidth.isFinite, rawWidth > 1 else { return }
        let quantized = floor(rawWidth)
        viewportWidthBox.update(quantized)
        if abs(measuredViewportWidth - quantized) > 0.5 {
            measuredViewportWidth = quantized
        }
    }

    var body: some View {
        let cols = columnCount
        let totalRows = totalRowCount
        let useLightweight = shouldUseLightweightCells
        let selectionKey = useLightweight ? "" : tableSelectionKey
        if cols > 0 && totalRows > 0 {
            let dividerCount = max(0, totalRows - 1)
            OrbitTableViewportWidthCaptureLayout(box: viewportWidthBox) {
                ScrollView(.horizontal, showsIndicators: true) {
                    OrbitMacTableGridLayout(
                        columnCount: cols,
                        rowCount: totalRows,
                        hasHeader: hasHeader,
                        alignments: alignments,
                        viewportWidth: measuredViewportWidth,
                        viewportWidthBox: measuredViewportWidth > 1 ? nil : viewportWidthBox
                    ) {
                        if hasHeader {
                            Rectangle()
                                .fill(palette.code.opacity(palette.isDark ? 0.90 : 0.85))
                        }

                        ForEach(0..<dividerCount, id: \.self) { divIdx in
                            Rectangle()
                                .fill(hasHeader && divIdx == 0 ? palette.borderDefault : palette.hairline)
                        }

                        if hasHeader {
                            ForEach(0..<cols, id: \.self) { col in
                                let cell = col < headers.count ? headers[col] : FfiTableCell(spans: [])
                                cellView(
                                    cell: cell,
                                    rowIndex: 0,
                                    column: col,
                                    isHeader: true,
                                    useLightweight: useLightweight,
                                    selectionKey: selectionKey
                                )
                            }
                        }

                        ForEach(0..<(rows.count * cols), id: \.self) { flatIdx in
                            let rowIdx = flatIdx / cols
                            let col = flatIdx % cols
                            let row = rows[rowIdx]
                            let cell = col < row.cells.count ? row.cells[col] : FfiTableCell(spans: [])
                            cellView(
                                cell: cell,
                                rowIndex: (hasHeader ? 1 : 0) + rowIdx,
                                column: col,
                                isHeader: false,
                                useLightweight: useLightweight,
                                selectionKey: selectionKey
                            )
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(
                OrbitTableViewportWidthObserverModifier { nextWidth in
                    syncMeasuredViewportWidth(nextWidth)
                }
            )
            .background(palette.isDark ? palette.elevated.opacity(0.55) : palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }

    private var tableSelectionKey: String {
        var h = Hasher()
        h.combine(headers)
        h.combine(rows.count)
        if let firstRow = rows.first {
            h.combine(firstRow)
        }
        return "tbl:\(h.finalize())"
    }

    private static func cellRequiresAsyncWebKitMath(_ spans: [FfiInlineSpan]) -> Bool {
        for span in spans {
            if let mml = span.mathMl, !mml.isEmpty,
               !OrbitMathLatexRenderer.canRenderNativelyAsAttributedString(span.text) {
                return true
            }
        }
        return false
    }

    private func cellView(
        cell: FfiTableCell,
        rowIndex: Int,
        column: Int,
        isHeader: Bool,
        useLightweight: Bool,
        selectionKey: String
    ) -> some View {
        let alignment = column < alignments.count ? alignments[column] : .none
        let textAlignment: TextAlignment = switch alignment {
        case .center: .center
        case .right: .trailing
        case .left, .none: .leading
        }
        let topAlignment: Alignment = switch alignment {
        case .center: .top
        case .right: .topTrailing
        case .left, .none: .topLeading
        }
        let cellSize: CGFloat = isHeader ? max(12, fontSize - 1) : fontSize
        let weight: Font.Weight = isHeader ? .medium : .regular
        let ink = isHeader
            ? palette.fgSecondary
            : palette.fgPrimary.opacity(palette.isDark ? 0.90 : 0.92)
        let hasVisibleText = cell.spans.contains { !$0.text.isEmpty }
        // Wrap inside a single ZStack so empty cells ALWAYS yield exactly one Layout subview,
        // preserving row-major index alignment in `OrbitMacTableGridLayout`.
        return ZStack(alignment: topAlignment) {
            if hasVisibleText {
                if useLightweight && !Self.cellRequiresAsyncWebKitMath(cell.spans) {
                    let attr = OrbitMacStageMarkdownView.buildAttributedString(
                        from: cell.spans,
                        baseSize: cellSize,
                        baseWeight: weight,
                        codeSize: codeSize,
                        isDark: palette.isDark,
                        highlightQuery: highlightQuery,
                        subagentMatcher: subagentMatcher,
                        subagentKeyTag: subagentKeyTag
                    )
                    Text(attr)
                        .lineSpacing(4.0)
                        .foregroundStyle(ink)
                        .multilineTextAlignment(textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } else {
                    OrbitMacRichInlineTextView(
                        spans: cell.spans,
                        baseSize: cellSize,
                        baseWeight: weight,
                        codeSize: codeSize,
                        lineSpacing: 4.0,
                        foregroundColor: ink,
                        palette: palette,
                        highlightQuery: highlightQuery,
                        subagentMatcher: subagentMatcher,
                        subagentKeyTag: subagentKeyTag,
                        prefersAppKitInlineCodePills: true,
                        participatesInCrossBlockSelection: true,
                        selectionRole: .tableCell(tableKey: selectionKey, row: rowIndex, col: column),
                        textAlignment: textAlignment
                    )
                    .equatable()
                    .multilineTextAlignment(textAlignment)
                }
            } else {
                Text(" ")
                    .font(.system(size: cellSize, weight: weight))
                    .hidden()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}
