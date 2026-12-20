import OrbitAppleDesign
import SwiftUI

// MARK: - Native Markdown Table View (Shared OrbitAppleDesign Column Solver + Custom Grid Layout)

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

    private var underlyingLayout: OrbitTableGridLayout {
        OrbitTableGridLayout(
            columnCount: columnCount,
            rowCount: rowCount,
            hasHeader: hasHeader,
            alignments: alignments.map(Self.mapAlignment),
            viewportWidth: viewportWidth,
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
    let alignments: [FfiTableAlignment]
    let headers: [FfiTableCell]
    let rows: [FfiTableRow]
    let fontSize: CGFloat
    let codeSize: CGFloat
    let palette: OrbitPalette
    let highlightQuery: String
    let subagentMatcher: OrbitSubagentNameMatcher?
    let subagentKeyTag: Int

    @State private var containerWidth: CGFloat = 0

    static func == (lhs: OrbitMacStageTableView, rhs: OrbitMacStageTableView) -> Bool {
        lhs.fontSize == rhs.fontSize
            && lhs.codeSize == rhs.codeSize
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.subagentKeyTag == rhs.subagentKeyTag
            && lhs.alignments == rhs.alignments
            && lhs.headers == rhs.headers
            && lhs.rows == rhs.rows
    }

    private var columnCount: Int {
        max(headers.count, rows.map(\.cells.count).max() ?? 0)
    }

    private var hasHeader: Bool { !headers.isEmpty }
    private var totalRowCount: Int { (hasHeader ? 1 : 0) + rows.count }

    var body: some View {
        let cols = columnCount
        let totalRows = totalRowCount
        if cols > 0 && totalRows > 0 {
            let dividerCount = max(0, totalRows - 1)
            ScrollView(.horizontal, showsIndicators: true) {
                OrbitMacTableGridLayout(
                    columnCount: cols,
                    rowCount: totalRows,
                    hasHeader: hasHeader,
                    alignments: alignments,
                    viewportWidth: containerWidth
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
                            cellView(cell: cell, rowIndex: 0, column: col, isHeader: true)
                        }
                    }

                    ForEach(0..<(rows.count * cols), id: \.self) { flatIdx in
                        let rowIdx = flatIdx / cols
                        let col = flatIdx % cols
                        let row = rows[rowIdx]
                        let cell = col < row.cells.count ? row.cells[col] : FfiTableCell(spans: [])
                        cellView(cell: cell, rowIndex: (hasHeader ? 1 : 0) + rowIdx, column: col, isHeader: false)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            updateContainerWidth(proxy.size.width)
                        }
                        .onChange(of: proxy.size.width) { _, next in
                            updateContainerWidth(next)
                        }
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

    private func updateContainerWidth(_ rawWidth: CGFloat) {
        guard rawWidth.isFinite, rawWidth > 1 else { return }
        let quantized = floor(rawWidth)
        if abs(quantized - containerWidth) > 0.5 {
            containerWidth = quantized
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

    private func cellView(cell: FfiTableCell, rowIndex: Int, column: Int, isHeader: Bool) -> some View {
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
        let ink = isHeader
            ? palette.fgSecondary
            : palette.fgPrimary.opacity(palette.isDark ? 0.90 : 0.92)
        let hasVisibleText = cell.spans.contains { !$0.text.isEmpty }
        // Wrap inside a single ZStack so empty cells ALWAYS yield exactly one Layout subview,
        // preserving row-major index alignment in `OrbitMacTableGridLayout`.
        return ZStack(alignment: topAlignment) {
            if hasVisibleText {
                OrbitMacRichInlineTextView(
                    spans: cell.spans,
                    baseSize: cellSize,
                    baseWeight: isHeader ? .medium : .regular,
                    codeSize: codeSize,
                    lineSpacing: 4.0,
                    foregroundColor: ink,
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag,
                    prefersAppKitInlineCodePills: true,
                    participatesInCrossBlockSelection: true,
                    selectionRole: .tableCell(tableKey: tableSelectionKey, row: rowIndex, col: column),
                    textAlignment: textAlignment
                )
                .equatable()
                .multilineTextAlignment(textAlignment)
            } else {
                Text(" ")
                    .font(.system(size: cellSize, weight: isHeader ? .medium : .regular))
                    .hidden()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}
