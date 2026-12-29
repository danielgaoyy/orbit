import Foundation

// MARK: - Fenwick Tree (Binary Indexed Tree) Virtualized Stage Layout Engine (RFC §4.1 & §4.3)

/// Pure Swift 6 `O(log N)` Fenwick Tree (1-indexed Binary Indexed Tree) managing vertical block
/// geometry (`height + trailingGap`) across 2,000+ conversation turns (`8,000+` blocks) without
/// shifting `O(N)` `origin.y` arrays on streaming tail updates, disclosures, or live window resizes.
///
/// Key complexities:
/// - Bulk build: `O(N)` linear pass
/// - Single block height mutation (streaming tail / lazy off-screen refinement): `O(log N)`
/// - Exact `minY` of block `i`: `O(log N)` (`prefixSum(before: i)`)
/// - First block intersecting `dirtyRect.minY`: `O(log N)` single-pass binary lifting
public struct OrbitFenwickLayoutTree: Equatable, Sendable {
    /// 0-indexed individual slot spans (`blockHeight + verticalGap`, strictly `>= 0`).
    public private(set) var slotSpans: [Double]
    /// 0-indexed pure visual block heights (excluding trailing vertical gap).
    public private(set) var blockHeights: [Double]
    /// 1-indexed Fenwick cumulative tree (`tree.count == slotSpans.count + 1`).
    private var tree: [Double]
    /// Highest power of two `<= slotSpans.count`, precomputed for `O(log N)` binary lifting.
    private var highestBit: Int
    /// Cached sum of all `slotSpans` (`O(1)` total content height).
    public private(set) var totalSpanSum: Double

    public init() {
        self.slotSpans = []
        self.blockHeights = []
        self.tree = [0.0]
        self.highestBit = 0
        self.totalSpanSum = 0.0
    }

    public init(heights: [Double], gaps: [Double]) {
        self.init()
        rebuild(heights: heights, gaps: gaps)
    }

    public var count: Int {
        slotSpans.count
    }

    public var isEmpty: Bool {
        slotSpans.isEmpty
    }

    /// Rebuilds the entire Fenwick tree in `O(N)` linear time (zero `O(N log N)` repeated inserts).
    public mutating func rebuild(heights: [Double], gaps: [Double]) {
        let n = heights.count
        precondition(gaps.count == n, "heights and gaps counts must match")
        guard n > 0 else {
            slotSpans.removeAll(keepingCapacity: true)
            blockHeights.removeAll(keepingCapacity: true)
            tree = [0.0]
            highestBit = 0
            totalSpanSum = 0.0
            return
        }

        blockHeights = heights.map { Self.sanitizeNonNegative($0) }
        slotSpans = Array(repeating: 0.0, count: n)
        tree = Array(repeating: 0.0, count: n + 1)

        var runningTotal = 0.0
        for i in 0..<n {
            let span = blockHeights[i] + Self.sanitizeNonNegative(gaps[i])
            slotSpans[i] = span
            runningTotal += span
            tree[i + 1] = span
        }

        // Classic `O(N)` Fenwick construction: propagate each 1-indexed node exclusively to its immediate parent.
        for i in 1...n {
            let parent = i + (i & -i)
            if parent <= n {
                tree[parent] += tree[i]
            }
        }

        totalSpanSum = runningTotal
        highestBit = Self.computeHighestPowerOfTwo(atMost: n)
    }

    /// Updates block `index`'s visual height (and optional trailing gap) in `O(log N)` time.
    /// Returns the signed height delta applied (`newSpan - oldSpan`).
    @discardableResult
    public mutating func updateSlot(at index: Int, height: Double, gap: Double? = nil) -> Double {
        guard index >= 0 && index < slotSpans.count else { return 0.0 }
        let safeHeight = Self.sanitizeNonNegative(height)
        let oldHeight = blockHeights[index]
        let oldSpan = slotSpans[index]
        let resolvedGap = gap.map(Self.sanitizeNonNegative) ?? max(0.0, oldSpan - oldHeight)
        let newSpan = safeHeight + resolvedGap
        let delta = newSpan - oldSpan
        blockHeights[index] = safeHeight
        guard abs(delta) > 1e-9 else { return 0.0 }

        slotSpans[index] = newSpan
        totalSpanSum = max(0.0, totalSpanSum + delta)

        let n = slotSpans.count
        var i = index + 1
        while i <= n {
            tree[i] += delta
            i += i & -i
        }
        return delta
    }

    /// Scales all unrefined off-screen block heights proportionally during `inLiveResize` in `O(N)`
    /// while leaving already-measured viewport blocks untouched.
    public mutating func scaleUnmeasuredHeights(
        factor: Double,
        preservingMeasuredIndices measured: Range<Int>,
        minimumHeight: Double = 16.0
    ) {
        let n = slotSpans.count
        guard n > 0 else { return }
        let clampedFactor = min(3.0, max(0.35, factor.isFinite ? factor : 1.0))
        tree.withUnsafeMutableBufferPointer { buf in
            for idx in 0..<(n + 1) {
                buf[idx] = 0.0
            }
        }

        var runningTotal = 0.0
        for i in 0..<n {
            let oldH = blockHeights[i]
            let gap = max(0.0, slotSpans[i] - oldH)
            if !measured.contains(i) {
                blockHeights[i] = max(minimumHeight, (oldH * clampedFactor).rounded(.up))
            }
            let span = blockHeights[i] + gap
            slotSpans[i] = span
            runningTotal += span
            tree[i + 1] = span
        }
        for i in 1...n {
            let parent = i + (i & -i)
            if parent <= n {
                tree[parent] += tree[i]
            }
        }
        totalSpanSum = runningTotal
    }

    /// `O(log N)` vertical offset (`minY` relative to `topContentInset`) of block `index` (`0 <= index <= count`).
    public func prefixOffsetY(before index: Int) -> Double {
        let clamped = min(max(0, index), slotSpans.count)
        guard clamped > 0 else { return 0.0 }
        var sum = 0.0
        var i = clamped
        while i > 0 {
            sum += tree[i]
            i -= i & -i
        }
        return sum
    }

    /// Returns `(minY, maxY)` of block `index` relative to `topContentInset` in `O(log N)`.
    public func verticalBounds(at index: Int, topInset: Double = 0.0) -> (minY: Double, maxY: Double) {
        guard index >= 0 && index < slotSpans.count else {
            return (topInset, topInset)
        }
        let minY = topInset + prefixOffsetY(before: index)
        return (minY, minY + blockHeights[index])
    }

    /// `O(log N)` single-pass binary lifting: finds the smallest 0-based slot index whose trailing
    /// span boundary (`minY + blockHeight + gap`) is `>= relativeTargetY` (i.e. `prefixSum(i + 1) >= relativeTargetY`),
    /// where `relativeTargetY = viewportMinY - topContentInset`.
    /// Returns `count` when `relativeTargetY` is strictly past all blocks.
    public func firstIndex(intersectingRelativeY relativeTargetY: Double) -> Int {
        let n = slotSpans.count
        guard n > 0 else { return 0 }
        if relativeTargetY <= 0.0 {
            return 0
        }
        if relativeTargetY > totalSpanSum {
            return n
        }

        var idx = 0
        var accumulated = 0.0
        var bit = highestBit
        while bit > 0 {
            let next = idx + bit
            if next <= n && (accumulated + tree[next]) < relativeTargetY {
                idx = next
                accumulated += tree[next]
            }
            bit >>= 1
        }
        // `idx` is the count of prefix slots whose cumulative span is strictly `< relativeTargetY`.
        // Verify whether `relativeTargetY` falls in the trailing gap of `idx` vs inside `idx`.
        if idx < n {
            let slotMinY = accumulated
            let slotVisualMaxY = slotMinY + blockHeights[idx]
            if relativeTargetY > slotVisualMaxY && (idx + 1) <= n && relativeTargetY > (slotMinY + slotSpans[idx]) {
                return min(n, idx + 1)
            }
        }
        return idx
    }

    /// Total document height including `topInset` and `bottomInset` (excluding trailing gap after the last item if desired).
    public func totalDocumentHeight(topInset: Double, bottomInset: Double) -> Double {
        topInset + totalSpanSum + bottomInset
    }

    @inline(__always)
    private static func sanitizeNonNegative(_ value: Double) -> Double {
        guard value.isFinite, value > 0.0 else { return 0.0 }
        return value
    }

    @inline(__always)
    private static func computeHighestPowerOfTwo(atMost n: Int) -> Int {
        guard n > 0 else { return 0 }
        var p = 1
        while (p << 1) <= n {
            p <<= 1
        }
        return p
    }
}

/// Viewport-first lazy live-resize planner for `OrbitStageDocumentView` & iOS `UICollectionView`.
/// During active window/split-divider dragging (`inLiveResize`), limits synchronous main-thread
/// CoreText measurement strictly to the visible viewport `± overscanCount` (`~24` blocks, `< 1.0ms`)
/// and emits prioritized outward batches for progressive refinement with generation safety.
public struct OrbitLiveResizeRefinementPlanner: Equatable, Sendable {
    public let totalCount: Int
    public let synchronousWindow: Range<Int>
    public let deferredBatches: [Range<Int>]

    public init(
        totalCount: Int,
        anchorIndex: Int,
        estimatedVisibleCount: Int = 10,
        overscanCount: Int = 8,
        refinementBatchSize: Int = 32
    ) {
        self.totalCount = max(0, totalCount)
        guard totalCount > 0 else {
            self.synchronousWindow = 0..<0
            self.deferredBatches = []
            return
        }
        let clampedAnchor = min(max(0, anchorIndex), totalCount - 1)
        let lo = max(0, clampedAnchor - max(1, overscanCount))
        let hi = min(totalCount, clampedAnchor + max(1, estimatedVisibleCount) + max(1, overscanCount))
        self.synchronousWindow = lo..<hi

        let step = max(4, refinementBatchSize)
        var batches: [Range<Int>] = []
        var leftCursor = lo
        var rightCursor = hi
        while leftCursor > 0 || rightCursor < totalCount {
            if rightCursor < totalCount {
                let nextRight = min(totalCount, rightCursor + step)
                batches.append(rightCursor..<nextRight)
                rightCursor = nextRight
            }
            if leftCursor > 0 {
                let prevLeft = max(0, leftCursor - step)
                batches.append(prevLeft..<leftCursor)
                leftCursor = prevLeft
            }
        }
        self.deferredBatches = batches
    }
}
