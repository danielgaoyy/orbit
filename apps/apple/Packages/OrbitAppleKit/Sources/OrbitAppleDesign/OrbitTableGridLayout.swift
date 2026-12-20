import CoreGraphics
import SwiftUI

// MARK: - Shared Cross-Platform Markdown Table Column Solver & Grid Layout

/// FFI-free horizontal column alignment for `OrbitTableGridLayout`, usable across
/// `OrbitAppleDesign`, `apps/macos`, and `apps/ios`.
public enum OrbitTableColumnAlignment: Sendable, Equatable, Hashable {
    case left
    case center
    case right
}

/// Deterministic HTML-table-grade column width distributor for Markdown and CSV tables (`w-full` parity with Desktop).
/// - When all columns fit on a single line within `viewportWidth`, expands proportionally to fill 100% width.
/// - When columns need wrapping but fit with readable minimum floors (`<= viewportWidth`), distributes remaining
///   budget via sqrt-dampened water-filling capped at each column's natural width so short ID/key columns never
///   waste space while rich description columns get generous width.
/// - When a table has too many wide columns to fit comfortably, caps columns at `maxHorizontalScrollColumnWidth`
///   and lets an enclosing horizontal `ScrollView` pan smoothly inside the rounded card frame.
public enum OrbitTableColumnWidthSolver {
    public static let minCellFloor: CGFloat = 44
    public static let minComfortableColumnWidth: CGFloat = 116
    public static let maxHorizontalScrollColumnWidth: CGFloat = 340

    public static func resolveColumnWidths(
        naturalWidths: [CGFloat],
        viewportWidth: CGFloat,
        minCellFloor: CGFloat = OrbitTableColumnWidthSolver.minCellFloor,
        minComfortableColumnWidth: CGFloat = OrbitTableColumnWidthSolver.minComfortableColumnWidth,
        maxHorizontalScrollColumnWidth: CGFloat = OrbitTableColumnWidthSolver.maxHorizontalScrollColumnWidth
    ) -> [CGFloat] {
        let count = naturalWidths.count
        guard count > 0 else { return [] }

        let safeFloor = max(1, minCellFloor.isFinite ? minCellFloor : Self.minCellFloor)
        let safeComfortable = max(
            safeFloor,
            minComfortableColumnWidth.isFinite ? minComfortableColumnWidth : Self.minComfortableColumnWidth
        )
        let safeMaxScroll = max(
            safeComfortable,
            maxHorizontalScrollColumnWidth.isFinite
                ? maxHorizontalScrollColumnWidth
                : Self.maxHorizontalScrollColumnWidth
        )

        let normalized = naturalWidths.map { raw in
            max(safeFloor, ceil(raw.isFinite ? raw : safeFloor))
        }

        guard viewportWidth.isFinite, viewportWidth > 1 else {
            return normalized.map { min(safeMaxScroll, $0) }
        }

        let naturalSum = normalized.reduce(0, +)
        if naturalSum <= viewportWidth {
            let extra = viewportWidth - naturalSum
            var widths = normalized.map { w in
                floor(w + extra * (w / max(1, naturalSum)))
            }
            let diff = floor(viewportWidth) - widths.reduce(0, +)
            if diff > 0, let last = widths.indices.last {
                widths[last] += diff
            }
            return widths
        }

        let comfortableCap = min(safeComfortable, max(safeFloor, floor(viewportWidth)))
        let floors = normalized.map { min($0, comfortableCap) }
        let floorSum = floors.reduce(0, +)

        if floorSum <= viewportWidth {
            var widths = floors
            var remaining = viewportWidth - floorSum
            for _ in 0..<(count + 2) {
                guard remaining > 0.5 else { break }
                var weights = Array(repeating: CGFloat(0), count: count)
                var totalWeight: CGFloat = 0
                for idx in 0..<count {
                    let demand = normalized[idx] - widths[idx]
                    if demand > 0.5 {
                        let weight = sqrt(demand)
                        weights[idx] = weight
                        totalWeight += weight
                    }
                }
                guard totalWeight > 0 else { break }
                var distributed: CGFloat = 0
                for idx in 0..<count where weights[idx] > 0 {
                    let share = remaining * (weights[idx] / totalWeight)
                    let grant = min(normalized[idx] - widths[idx], share)
                    widths[idx] += grant
                    distributed += grant
                }
                if distributed < 0.1 { break }
                remaining -= distributed
            }
            widths = widths.map { floor($0) }
            let remainder = floor(viewportWidth) - widths.reduce(0, +)
            if remainder > 0, let widestIdx = widths.indices.max(by: { widths[$0] < widths[$1] }) {
                widths[widestIdx] += remainder
            }
            return widths
        }

        return normalized.enumerated().map { idx, natural in
            max(floors[idx], min(safeMaxScroll, natural))
        }
    }
}

/// Custom SwiftUI `Layout` that measures every table cell at its exact resolved finite column width,
/// eliminating the SwiftUI `Grid` + `ScrollView(.horizontal)` + `.frame(minWidth:maxWidth:)` bug where
/// ideal-size (`width: nil`) probes collapsed row heights to 1 line and caused multi-line cells to
/// vertically overlap adjacent rows.
///
/// Expected child subview order:
/// 1. `hasHeader ? 1 : 0` header background view (`subviews[0]`)
/// 2. `max(0, rowCount - 1)` horizontal row divider views
/// 3. `rowCount * columnCount` cell views in row-major order (`row * columnCount + col`)
public struct OrbitTableGridLayout: Layout {
    public let columnCount: Int
    public let rowCount: Int
    public let hasHeader: Bool
    public let alignments: [OrbitTableColumnAlignment]
    public let viewportWidth: CGFloat
    public let dividerHeight: CGFloat

    public struct Cache {
        public var naturalWidths: [CGFloat] = []
        public var lastEffectiveWidth: CGFloat?
        public var colWidths: [CGFloat] = []
        public var rowHeights: [CGFloat] = []
        public var totalSize: CGSize = .zero
        public init() {}
    }

    public init(
        columnCount: Int,
        rowCount: Int,
        hasHeader: Bool = true,
        alignments: [OrbitTableColumnAlignment] = [],
        viewportWidth: CGFloat = 0,
        dividerHeight: CGFloat = 0.5
    ) {
        self.columnCount = max(0, columnCount)
        self.rowCount = max(0, rowCount)
        self.hasHeader = hasHeader
        self.alignments = alignments
        self.viewportWidth = viewportWidth
        self.dividerHeight = max(0, dividerHeight.isFinite ? dividerHeight : 0.5)
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.naturalWidths.removeAll(keepingCapacity: true)
        cache.lastEffectiveWidth = nil
        cache.colWidths.removeAll(keepingCapacity: true)
        cache.rowHeights.removeAll(keepingCapacity: true)
        cache.totalSize = .zero
    }

    private var headerBackgroundCount: Int { hasHeader ? 1 : 0 }
    private var dividerCount: Int { max(0, rowCount - 1) }
    private var cellStartIndex: Int { headerBackgroundCount + dividerCount }

    private func effectiveViewportWidth(for proposal: ProposedViewSize) -> CGFloat {
        if viewportWidth.isFinite && viewportWidth > 1 {
            return viewportWidth
        }
        if let proposedWidth = proposal.width, proposedWidth.isFinite && proposedWidth > 1 {
            return proposedWidth
        }
        return 0
    }

    private func computeGeometry(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> (colWidths: [CGFloat], rowHeights: [CGFloat], totalSize: CGSize) {
        guard columnCount > 0, rowCount > 0 else {
            return ([], [], .zero)
        }
        let effectiveWidth = effectiveViewportWidth(for: proposal)
        if let lastWidth = cache.lastEffectiveWidth,
           abs(lastWidth - effectiveWidth) < 0.01,
           cache.colWidths.count == columnCount,
           cache.rowHeights.count == rowCount {
            return (cache.colWidths, cache.rowHeights, cache.totalSize)
        }

        if cache.naturalWidths.count != columnCount {
            var natural = Array(repeating: OrbitTableColumnWidthSolver.minCellFloor, count: columnCount)
            for row in 0..<rowCount {
                for col in 0..<columnCount {
                    let idx = cellStartIndex + row * columnCount + col
                    guard idx < subviews.count else { continue }
                    let measured = subviews[idx].sizeThatFits(ProposedViewSize(width: nil, height: nil))
                    if measured.width.isFinite {
                        natural[col] = max(natural[col], ceil(measured.width))
                    }
                }
            }
            cache.naturalWidths = natural
        }

        let colWidths = OrbitTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: cache.naturalWidths,
            viewportWidth: effectiveWidth
        )
        var rowHeights = Array(repeating: CGFloat(0), count: rowCount)
        for row in 0..<rowCount {
            var maxHeight: CGFloat = 0
            for col in 0..<columnCount {
                let idx = cellStartIndex + row * columnCount + col
                guard idx < subviews.count else { continue }
                let fitted = subviews[idx].sizeThatFits(
                    ProposedViewSize(width: colWidths[col], height: nil)
                )
                if fitted.height.isFinite {
                    maxHeight = max(maxHeight, ceil(fitted.height))
                }
            }
            rowHeights[row] = max(1, maxHeight)
        }

        let totalWidth = colWidths.reduce(0, +)
        let totalHeight = rowHeights.reduce(0, +) + CGFloat(dividerCount) * dividerHeight
        let totalSize = CGSize(width: totalWidth, height: totalHeight)
        cache.lastEffectiveWidth = effectiveWidth
        cache.colWidths = colWidths
        cache.rowHeights = rowHeights
        cache.totalSize = totalSize
        return (colWidths, rowHeights, totalSize)
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        computeGeometry(proposal: proposal, subviews: subviews, cache: &cache).totalSize
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        let geometry = computeGeometry(proposal: proposal, subviews: subviews, cache: &cache)
        guard !geometry.colWidths.isEmpty, !geometry.rowHeights.isEmpty else { return }

        var rowYs: [CGFloat] = []
        rowYs.reserveCapacity(rowCount)
        var cursorY = bounds.minY
        for row in 0..<rowCount {
            rowYs.append(cursorY)
            cursorY += geometry.rowHeights[row]
            if row < rowCount - 1 {
                cursorY += dividerHeight
            }
        }

        var colXs: [CGFloat] = []
        colXs.reserveCapacity(columnCount)
        var cursorX = bounds.minX
        for col in 0..<columnCount {
            colXs.append(cursorX)
            cursorX += geometry.colWidths[col]
        }

        if hasHeader, !subviews.isEmpty {
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: rowYs[0]),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: geometry.totalSize.width, height: geometry.rowHeights[0])
            )
        }

        for div in 0..<dividerCount {
            let idx = headerBackgroundCount + div
            guard idx < subviews.count else { continue }
            let dividerY = rowYs[div] + geometry.rowHeights[div]
            subviews[idx].place(
                at: CGPoint(x: bounds.minX, y: dividerY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: geometry.totalSize.width, height: dividerHeight)
            )
        }

        for row in 0..<rowCount {
            for col in 0..<columnCount {
                let idx = cellStartIndex + row * columnCount + col
                guard idx < subviews.count else { continue }
                let colWidth = geometry.colWidths[col]
                let align: OrbitTableColumnAlignment = col < alignments.count ? alignments[col] : .left
                let x: CGFloat
                let anchor: UnitPoint
                switch align {
                case .center:
                    x = colXs[col] + colWidth * 0.5
                    anchor = .top
                case .right:
                    x = colXs[col] + colWidth
                    anchor = .topTrailing
                case .left:
                    x = colXs[col]
                    anchor = .topLeading
                }
                subviews[idx].place(
                    at: CGPoint(x: x, y: rowYs[row]),
                    anchor: anchor,
                    proposal: ProposedViewSize(width: colWidth, height: nil)
                )
            }
        }
    }
}
