import CoreText
import OrbitAppleDesign
import OrbitAppleLogic
import SwiftUI
import UIKit

// MARK: - Fenwick-Tree Virtualized UIKit `UICollectionView` Stage Engine (RFC §4.3)

/// Custom `UICollectionViewLayout` backed by `OrbitAppleLogic.OrbitFenwickLayoutTree`:
/// - `layoutAttributesForElements(in:)` runs `O(log N)` Fenwick binary lifting (`firstIndex(intersectingRelativeY:)`)
///   instead of scanning `O(N)` row frames across 1,000+ turns during 120Hz ProMotion scrolling.
/// - Single-row height refinement (self-sized cells or streaming tail token updates) mutates the
///   Fenwick tree in `O(log N)` (`updateSlot(at:height:gap:)`) without rebuilding `0 ..< N` frames!
@MainActor
final class OrbitFenwickCollectionViewLayout: UICollectionViewLayout {
    private(set) var fenwickTree = OrbitFenwickLayoutTree()
    var topContentPadding: CGFloat = 12
    var horizontalInset: CGFloat = 16
    var bottomAnchorHeight: CGFloat = 12

    private var cachedItemCount: Int = 0
    private var lastPreparedWidth: CGFloat = 0

    func resetHeights(_ heights: [CGFloat], gaps: [CGFloat]) {
        let count = heights.count
        cachedItemCount = count
        fenwickTree.rebuild(
            heights: heights.map(Double.init),
            gaps: gaps.map(Double.init)
        )
        invalidateLayout()
    }

    /// Updates a single cell's measured height in `O(log N)` time, returning the signed vertical delta.
    @discardableResult
    func updateItemHeight(at index: Int, to newHeight: CGFloat) -> CGFloat {
        guard index >= 0 && index < fenwickTree.count else { return 0 }
        let clamped = max(1.0, ceil(newHeight))
        let old = CGFloat(fenwickTree.blockHeights[index])
        guard abs(clamped - old) > 0.5 else { return 0 }
        let delta = CGFloat(fenwickTree.updateSlot(at: index, height: Double(clamped)))
        invalidateLayout()
        return delta
    }

    override func prepare() {
        super.prepare()
        if let cv = collectionView {
            lastPreparedWidth = cv.bounds.width
        }
    }

    override var collectionViewContentSize: CGSize {
        let width = max(1, collectionView?.bounds.width ?? lastPreparedWidth)
        let totalH = fenwickTree.totalDocumentHeight(
            topInset: Double(topContentPadding),
            bottomInset: Double(bottomAnchorHeight)
        )
        return CGSize(width: width, height: max(1, CGFloat(totalH)))
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let n = fenwickTree.count
        guard n > 0 else { return [] }
        let relMinY = Double(rect.minY - topContentPadding)
        let startIdx = max(0, fenwickTree.firstIndex(intersectingRelativeY: relMinY) - 1)
        guard startIdx < n else { return [] }

        let contentWidth = max(40, (collectionView?.bounds.width ?? lastPreparedWidth) - horizontalInset * 2)
        var attrsList: [UICollectionViewLayoutAttributes] = []

        for idx in startIdx..<n {
            let bounds = fenwickTree.verticalBounds(at: idx, topInset: Double(topContentPadding))
            if CGFloat(bounds.minY) > rect.maxY {
                break
            }
            if CGFloat(bounds.maxY) < rect.minY {
                continue
            }
            let attr = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: idx, section: 0))
            attr.frame = CGRect(
                x: horizontalInset,
                y: CGFloat(bounds.minY),
                width: contentWidth,
                height: max(1, CGFloat(bounds.maxY - bounds.minY))
            )
            attrsList.append(attr)
        }
        return attrsList
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let idx = indexPath.item
        guard idx >= 0 && idx < fenwickTree.count else { return nil }
        let contentWidth = max(40, (collectionView?.bounds.width ?? lastPreparedWidth) - horizontalInset * 2)
        let bounds = fenwickTree.verticalBounds(at: idx, topInset: Double(topContentPadding))
        let attr = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attr.frame = CGRect(
            x: horizontalInset,
            y: CGFloat(bounds.minY),
            width: contentWidth,
            height: max(1, CGFloat(bounds.maxY - bounds.minY))
        )
        return attr
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        abs(newBounds.width - lastPreparedWidth) > 0.5
    }
}

/// CoreText pre-laid-out `UICollectionViewCell` for plain notice / status rows with long-press
/// native `UIPasteboard` copy and full VoiceOver accessibility traits.
@MainActor
private final class OrbitIosCoreTextNoticeCell: UICollectionViewCell {
    static let reuseId = "OrbitIosCoreTextNoticeCell"

    private final class CoreTextCanvasView: UIView {
        var attributedText: NSAttributedString? {
            didSet { setNeedsDisplay() }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func draw(_ rect: CGRect) {
            guard let attr = attributedText, attr.length > 0, let ctx = UIGraphicsGetCurrentContext() else { return }
            let insetBounds = bounds.insetBy(dx: 0, dy: 4)
            guard insetBounds.width > 8, insetBounds.height > 4 else { return }
            let fs = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
            let path = CGPath(rect: CGRect(origin: .zero, size: insetBounds.size), transform: nil)
            let frame = CTFramesetterCreateFrame(fs, CFRange(location: 0, length: 0), path, nil)

            ctx.saveGState()
            ctx.translateBy(x: insetBounds.minX, y: insetBounds.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity
            CTFrameDraw(frame, ctx)
            ctx.restoreGState()
        }
    }

    private let canvas = CoreTextCanvasView()
    private var rawCopyText: String = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        canvas.frame = contentView.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(canvas)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        contentView.addGestureRecognizer(longPress)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String, isError: Bool, palette: OrbitPalette) {
        rawCopyText = text
        let uiColor = isError ? UIColor(palette.danger) : UIColor(palette.fgMuted)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        para.lineBreakMode = .byWordWrapping
        let attr = NSAttributedString(
            string: text,
            attributes: [
                .font: UIFont.preferredFont(forTextStyle: .footnote),
                .foregroundColor: uiColor,
                .paragraphStyle: para,
            ]
        )
        canvas.attributedText = attr
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityLabel = text
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, !rawCopyText.isEmpty else { return }
        UIPasteboard.general.string = rawCopyText
        OrbitHaptics.trigger(.selection)
    }

    static func measureHeight(text: String, availableWidth: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 24 }
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        para.lineBreakMode = .byWordWrapping
        let attr = NSAttributedString(
            string: text,
            attributes: [
                .font: UIFont.preferredFont(forTextStyle: .footnote),
                .paragraphStyle: para,
            ]
        )
        let fs = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            fs,
            CFRange(location: 0, length: 0),
            nil,
            CGSize(width: max(80, availableWidth), height: .greatestFiniteMagnitude),
            nil
        )
        return max(24, ceil(suggested.height) + 10)
    }
}

@MainActor
private final class OrbitIosHostedStageCell: UICollectionViewCell {
    static let reuseId = "OrbitIosHostedStageCell"
    var onMeasuredHeightChange: ((CGFloat) -> Void)?
    private var lastReportedWidth: CGFloat = 0
    private var lastReportedHeight: CGFloat = 0

    override func prepareForReuse() {
        super.prepareForReuse()
        onMeasuredHeightChange = nil
        lastReportedWidth = 0
        lastReportedHeight = 0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        guard w > 40 else { return }
        let fitted = contentView.systemLayoutSizeFitting(
            CGSize(width: w, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        let h = max(1, ceil(fitted.height))
        if abs(w - lastReportedWidth) > 0.5 || abs(h - lastReportedHeight) > 0.5 {
            lastReportedWidth = w
            lastReportedHeight = h
            onMeasuredHeightChange?(h)
        }
    }
}

/// Pure UIKit `UICollectionView` + `OrbitFenwickCollectionViewLayout` Stage surface for iOS 17+:
/// - Preserves `0.00pt` `contentOffset.y` across upward history pagination (`prependCommitVersion`)
///   synchronously inside `CATransaction.setDisableActions(true)`
/// - Preserves `orbit.stage.scrollView`, `orbit.stage.loadEarlierButton`, and `orbit.stage.activityWave`
///   accessibility identifiers, interactive keyboard dismissal, pull-to-refresh, and iPhone Duo 2D sizing.
struct OrbitIosCollectionStageView: UIViewRepresentable {
    let sessionKey: StageSessionKey
    let rows: [StageDisplayRow]
    let rowsVersion: UInt64
    let prependCommitVersion: UInt64
    let activeCwd: String
    let selectedHostId: String?
    let isHostOnline: Bool
    let isActiveAgentTurnBusy: Bool
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let livePendingPermissionIds: Set<String>
    let hostDisplayNames: [String: String]
    let delegatedPromptContext: StageDelegatedPromptContext
    let activityWaveSummary: OrbitStageActivitySummary?
    let isActivityWaveInteractive: Bool
    let hasOlderHistory: Bool
    let isLoadingOlderTurns: Bool
    let topInset: CGFloat
    let bottomInset: CGFloat
    let palette: OrbitPalette
    let actions: StageTurnActions
    let expansionStore: StageRowExpansionStore
    let scrollController: StageScrollAnchorController
    let onLoadEarlier: () -> Void
    let onPullToRefresh: () async -> Void
    let onTapActivityWave: (OrbitStageActivityPrimarySection) -> Void
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void
    let onScrolledFromTopChanged: ((Bool) -> Void)?
    let scrollToBottomNonce: UInt64
    let scrollToBottomAnimated: Bool
    @Binding var pendingScrollTargetTurnKey: String?
    @Binding var wasPinnedToBottom: Bool
    @Binding var isBottomAnchorMounted: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = OrbitFenwickCollectionViewLayout()
        layout.topContentPadding = topInset + OrbitSpacing.md
        layout.horizontalInset = OrbitSpacing.lg
        layout.bottomAnchorHeight = OrbitSpacing.sm + bottomInset

        let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.alwaysBounceVertical = true
        cv.showsVerticalScrollIndicator = true
        cv.keyboardDismissMode = .interactive
        cv.contentInsetAdjustmentBehavior = .never
        cv.accessibilityIdentifier = "orbit.stage.scrollView"
        cv.register(OrbitIosCoreTextNoticeCell.self, forCellWithReuseIdentifier: OrbitIosCoreTextNoticeCell.reuseId)
        cv.register(OrbitIosHostedStageCell.self, forCellWithReuseIdentifier: OrbitIosHostedStageCell.reuseId)

        let refresh = UIRefreshControl()
        refresh.addTarget(context.coordinator, action: #selector(Coordinator.handleRefresh(_:)), for: .valueChanged)
        cv.refreshControl = refresh

        cv.dataSource = context.coordinator
        cv.delegate = context.coordinator
        context.coordinator.collectionView = cv
        context.coordinator.fenwickLayout = layout
        scrollController.attach(to: cv, forSessionId: sessionKey.ownershipId)
        context.coordinator.applySnapshot(from: self, isInitial: true)
        return cv
    }

    func updateUIView(_ cv: UICollectionView, context: Context) {
        context.coordinator.parent = self
        scrollController.attach(to: cv, forSessionId: sessionKey.ownershipId)
        context.coordinator.applySnapshot(from: self, isInitial: false)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        enum Item: Equatable {
            case loadEarlierHeader(isLoading: Bool)
            case displayRow(StageDisplayRow)
            case activityWaveFooter(OrbitStageActivitySummary, isInteractive: Bool)
            case busyPlaceholderFooter

            var stableId: String {
                switch self {
                case .loadEarlierHeader: return "__load_earlier__"
                case let .displayRow(r): return r.id
                case .activityWaveFooter: return "stage_activity_wave"
                case .busyPlaceholderFooter: return "stage_activity_wave_placeholder"
                }
            }
        }

        var parent: OrbitIosCollectionStageView
        weak var collectionView: UICollectionView?
        weak var fenwickLayout: OrbitFenwickCollectionViewLayout?

        private var items: [Item] = []
        private var itemIndexById: [String: Int] = [:]
        private var measuredHeightsById: [String: CGFloat] = [:]
        private var pendingHeightMeasurements: [String: CGFloat] = [:]
        private var isHeightDrainScheduled: Bool = false
        private var isApplyingProgrammaticScroll: Bool = false
        private var lastSessionKey: StageSessionKey?
        private var lastRowsVersion: UInt64 = .max
        private var lastPrependVersion: UInt64 = 0
        private var lastTopInset: CGFloat = -1
        private var lastBottomInset: CGFloat = -1
        private var lastHasOlder: Bool = false
        private var lastIsLoadingOlder: Bool = false
        private var lastIsDark: Bool? = nil
        private var lastIsHostOnline: Bool? = nil
        private var lastIsTurnBusy: Bool? = nil
        private var lastPermissionIds: Set<String> = []
        private var lastWave: OrbitStageActivitySummary?
        private var lastScrollToBottomNonce: UInt64 = 0

        init(parent: OrbitIosCollectionStageView) {
            self.parent = parent
        }

        @objc func handleRefresh(_ sender: UIRefreshControl) {
            let action = parent.onPullToRefresh
            Task { @MainActor in
                await action()
                sender.endRefreshing()
            }
        }

        func applySnapshot(from next: OrbitIosCollectionStageView, isInitial: Bool) {
            guard let cv = collectionView, let layout = fenwickLayout else { return }
            let sessionChanged = (lastSessionKey != next.sessionKey)
            let didPrepend = !sessionChanged && (next.prependCommitVersion != lastPrependVersion) && next.prependCommitVersion > 0
            let insetsChanged = abs(lastTopInset - next.topInset) > 0.5 || abs(lastBottomInset - next.bottomInset) > 0.5
            let chromeStateChanged = (lastIsDark != next.palette.isDark)
                || (lastIsHostOnline != next.isHostOnline)
                || (lastIsTurnBusy != next.isActiveAgentTurnBusy)
                || (lastPermissionIds != next.livePendingPermissionIds)
            let dataChanged = isInitial
                || sessionChanged
                || didPrepend
                || chromeStateChanged
                || next.rowsVersion != lastRowsVersion
                || next.hasOlderHistory != lastHasOlder
                || next.isLoadingOlderTurns != lastIsLoadingOlder
                || next.activityWaveSummary != lastWave

            if !dataChanged && !insetsChanged {
                handleProgrammaticScrollRequests(next: next, cv: cv, layout: layout)
                return
            }

            // Capture topmost visible anchor BEFORE mutating items when older history prepends (`0.00pt` drift!).
            let topAnchor: (id: String, intraOffsetY: CGFloat)? = {
                guard didPrepend, !items.isEmpty else { return nil }
                let visibleMinY = cv.contentOffset.y
                let relY = Double(visibleMinY - layout.topContentPadding)
                let idx = min(max(0, layout.fenwickTree.firstIndex(intersectingRelativeY: relY)), items.count - 1)
                let itemMinY = CGFloat(layout.fenwickTree.verticalBounds(at: idx, topInset: Double(layout.topContentPadding)).minY)
                return (items[idx].stableId, visibleMinY - itemMinY)
            }()

            let wasAtBottom = isNearBottom(cv)
            layout.topContentPadding = next.topInset + OrbitSpacing.md
            layout.bottomAnchorHeight = OrbitSpacing.sm + next.bottomInset

            if sessionChanged {
                measuredHeightsById.removeAll(keepingCapacity: true)
                pendingHeightMeasurements.removeAll(keepingCapacity: true)
            }

            var nextItems: [Item] = []
            nextItems.reserveCapacity(next.rows.count + 2)
            if next.hasOlderHistory {
                nextItems.append(.loadEarlierHeader(isLoading: next.isLoadingOlderTurns))
            }
            for row in next.rows {
                nextItems.append(.displayRow(row))
            }
            if let wave = next.activityWaveSummary {
                nextItems.append(.activityWaveFooter(wave, isInteractive: next.isActivityWaveInteractive))
            } else if next.isActiveAgentTurnBusy {
                nextItems.append(.busyPlaceholderFooter)
            }

            let availWidth = max(240, (cv.bounds.width > 0 ? cv.bounds.width : 360) - layout.horizontalInset * 2)

            // Fast O(log N) streaming tail path: identical item IDs where ONLY the last row mutated!
            if !isInitial, !sessionChanged, !didPrepend, !insetsChanged, !chromeStateChanged,
               nextItems.count == items.count,
               !nextItems.isEmpty,
               zip(nextItems.dropLast(), items.dropLast()).allSatisfy({ $0.0 == $0.1 }),
               nextItems.last?.stableId == items.last?.stableId {
                let tailIdx = nextItems.count - 1
                items[tailIdx] = nextItems[tailIdx]
                let est = estimatedOrMeasuredHeight(for: nextItems[tailIdx], availableWidth: availWidth, forceEstimate: false)
                _ = layout.updateItemHeight(at: tailIdx, to: est)
                isApplyingProgrammaticScroll = true
                UIView.performWithoutAnimation {
                    cv.reloadItems(at: [IndexPath(item: tailIdx, section: 0)])
                }
                if wasAtBottom {
                    scrollToBottom(cv, animated: false)
                }
                isApplyingProgrammaticScroll = false
            } else {
                items = nextItems
                rebuildItemIndexMap()
                var heights: [CGFloat] = []
                var gaps: [CGFloat] = []
                heights.reserveCapacity(nextItems.count)
                gaps.reserveCapacity(nextItems.count)
                for item in nextItems {
                    heights.append(estimatedOrMeasuredHeight(for: item, availableWidth: availWidth, forceEstimate: false))
                    gaps.append(verticalGap(for: item))
                }

                isApplyingProgrammaticScroll = true
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                UIView.performWithoutAnimation {
                    layout.resetHeights(heights, gaps: gaps)
                    cv.reloadData()
                    cv.layoutIfNeeded()
                    if let anchor = topAnchor,
                       let matchedIdx = itemIndexById[anchor.id] {
                        let newMinY = CGFloat(
                            layout.fenwickTree.verticalBounds(
                                at: matchedIdx,
                                topInset: Double(layout.topContentPadding)
                            ).minY
                        )
                        let maxOffset = max(0, cv.contentSize.height - cv.bounds.height)
                        cv.contentOffset = CGPoint(x: 0, y: min(maxOffset, max(0, newMinY + anchor.intraOffsetY)))
                    } else if sessionChanged || (wasAtBottom && !didPrepend) {
                        scrollToBottom(cv, animated: false)
                    }
                }
                CATransaction.commit()
                isApplyingProgrammaticScroll = false
            }

            lastSessionKey = next.sessionKey
            lastRowsVersion = next.rowsVersion
            lastPrependVersion = next.prependCommitVersion
            lastTopInset = next.topInset
            lastBottomInset = next.bottomInset
            lastHasOlder = next.hasOlderHistory
            lastIsLoadingOlder = next.isLoadingOlderTurns
            lastIsDark = next.palette.isDark
            lastIsHostOnline = next.isHostOnline
            lastIsTurnBusy = next.isActiveAgentTurnBusy
            lastPermissionIds = next.livePendingPermissionIds
            lastWave = next.activityWaveSummary

            handleProgrammaticScrollRequests(next: next, cv: cv, layout: layout)
        }

        private func rebuildItemIndexMap() {
            var map: [String: Int] = Dictionary(minimumCapacity: items.count)
            for (i, item) in items.enumerated() {
                map[item.stableId] = i
            }
            itemIndexById = map
        }

        private func handleProgrammaticScrollRequests(
            next: OrbitIosCollectionStageView,
            cv: UICollectionView,
            layout: OrbitFenwickCollectionViewLayout
        ) {
            if next.scrollToBottomNonce != lastScrollToBottomNonce {
                lastScrollToBottomNonce = next.scrollToBottomNonce
                scrollToBottom(cv, animated: next.scrollToBottomAnimated)
            }
            if let targetKey = next.pendingScrollTargetTurnKey {
                let resolvedRowId = OrbitStageRowBuilder.firstRowId(forTurnKey: targetKey, in: next.rows) ?? targetKey
                if let targetIdx = itemIndexById[resolvedRowId] {
                    DispatchQueue.main.async {
                        next.pendingScrollTargetTurnKey = nil
                        next.wasPinnedToBottom = false
                    }
                    let targetMinY = CGFloat(
                        layout.fenwickTree.verticalBounds(
                            at: targetIdx,
                            topInset: Double(layout.topContentPadding)
                        ).minY
                    )
                    let maxOffset = max(0, cv.contentSize.height - cv.bounds.height)
                    let centeredY = min(maxOffset, max(0, targetMinY - cv.bounds.height * 0.3))
                    cv.setContentOffset(CGPoint(x: 0, y: centeredY), animated: true)
                }
            }
        }

        private func enqueueMeasuredHeight(itemId: String, measuredHeight: CGFloat) {
            let prev = measuredHeightsById[itemId] ?? 0
            guard abs(prev - measuredHeight) > 0.5 else { return }
            pendingHeightMeasurements[itemId] = measuredHeight
            guard !isHeightDrainScheduled else { return }
            isHeightDrainScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isHeightDrainScheduled = false
                self.drainPendingHeightMeasurements()
            }
        }

        private func drainPendingHeightMeasurements() {
            guard !pendingHeightMeasurements.isEmpty,
                  let cv = collectionView,
                  let layout = fenwickLayout else {
                pendingHeightMeasurements.removeAll(keepingCapacity: true)
                return
            }
            let batch = pendingHeightMeasurements
            pendingHeightMeasurements.removeAll(keepingCapacity: true)

            let pinnedBottom = isNearBottom(cv)
            let currentTopY = cv.contentOffset.y
            var aboveViewportDelta: CGFloat = 0
            var didMutate = false

            for (itemId, height) in batch {
                measuredHeightsById[itemId] = height
                guard let idx = itemIndexById[itemId], idx < items.count else { continue }
                let itemMinY = CGFloat(
                    layout.fenwickTree.verticalBounds(
                        at: idx,
                        topInset: Double(layout.topContentPadding)
                    ).minY
                )
                let delta = layout.updateItemHeight(at: idx, to: height)
                if abs(delta) > 0.5 {
                    didMutate = true
                    if !pinnedBottom && itemMinY < currentTopY - 2.0 {
                        aboveViewportDelta += delta
                    }
                }
            }

            guard didMutate else { return }
            isApplyingProgrammaticScroll = true
            defer { isApplyingProgrammaticScroll = false }
            if pinnedBottom {
                cv.layoutIfNeeded()
                scrollToBottom(cv, animated: false)
            } else if abs(aboveViewportDelta) > 0.5 {
                cv.layoutIfNeeded()
                let maxOffset = max(0, cv.contentSize.height - cv.bounds.height)
                cv.contentOffset = CGPoint(
                    x: 0,
                    y: min(maxOffset, max(0, currentTopY + aboveViewportDelta))
                )
            }
        }

        private func estimatedOrMeasuredHeight(for item: Item, availableWidth: CGFloat, forceEstimate: Bool) -> CGFloat {
            if !forceEstimate, let cached = measuredHeightsById[item.stableId] {
                return cached
            }
            switch item {
            case .loadEarlierHeader:
                return 44
            case .activityWaveFooter, .busyPlaceholderFooter:
                return 36
            case let .displayRow(row):
                if case let .notice(_, message, retry) = row.kind, retry == nil {
                    let h = OrbitIosCoreTextNoticeCell.measureHeight(text: message, availableWidth: availableWidth)
                    measuredHeightsById[item.stableId] = h
                    return h
                }
                return 72
            }
        }

        private func verticalGap(for item: Item) -> CGFloat {
            switch item {
            case let .displayRow(row):
                return max(0, row.spacing.topPadding)
            default:
                return 4
            }
        }

        private func isNearBottom(_ cv: UICollectionView) -> Bool {
            let maxOffset = max(0, cv.contentSize.height - cv.bounds.height)
            return (maxOffset - cv.contentOffset.y) <= 56
        }

        private func scrollToBottom(_ cv: UICollectionView, animated: Bool) {
            let maxOffset = max(0, cv.contentSize.height - cv.bounds.height)
            cv.setContentOffset(CGPoint(x: 0, y: maxOffset), animated: animated)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            OrbitDiagramOffscreenRasterizer.shared.setStageScrolling(true)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                OrbitDiagramOffscreenRasterizer.shared.setStageScrolling(false)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            OrbitDiagramOffscreenRasterizer.shared.setStageScrolling(false)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isApplyingProgrammaticScroll else { return }
            let scrolledFromTop = scrollView.contentOffset.y > 4
            parent.onScrolledFromTopChanged?(scrolledFromTop)
            guard let cv = collectionView ?? (scrollView as? UICollectionView) else { return }
            let pinned = isNearBottom(cv)
            if parent.wasPinnedToBottom != pinned || parent.isBottomAnchorMounted != pinned {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.parent.wasPinnedToBottom != pinned {
                        self.parent.wasPinnedToBottom = pinned
                    }
                    if self.parent.isBottomAnchorMounted != pinned {
                        self.parent.isBottomAnchorMounted = pinned
                    }
                }
            }
            let userActivelyScrolling = scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
            if userActivelyScrolling,
               scrollView.refreshControl?.isRefreshing != true,
               scrollView.contentOffset.y < max(180, scrollView.bounds.height * 0.65),
               parent.hasOlderHistory,
               !parent.isLoadingOlderTurns {
                parent.onLoadEarlier()
            }
        }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            items.count
        }

        func collectionView(
            _ collectionView: UICollectionView,
            cellForItemAt indexPath: IndexPath
        ) -> UICollectionViewCell {
            let idx = indexPath.item
            let item = items[idx]

            if case let .displayRow(row) = item, case let .notice(level, message, retry) = row.kind, retry == nil {
                let cell = collectionView.dequeueReusableCell(
                    withReuseIdentifier: OrbitIosCoreTextNoticeCell.reuseId,
                    for: indexPath
                ) as! OrbitIosCoreTextNoticeCell
                cell.configure(text: message, isError: level == "error", palette: parent.palette)
                return cell
            }

            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: OrbitIosHostedStageCell.reuseId,
                for: indexPath
            ) as! OrbitIosHostedStageCell
            let itemId = item.stableId
            cell.onMeasuredHeightChange = { [weak self] measuredHeight in
                self?.enqueueMeasuredHeight(itemId: itemId, measuredHeight: measuredHeight)
            }

            let p = self.parent
            let hasMultipleHosts = p.hostDisplayNames.count > 1
            cell.contentConfiguration = UIHostingConfiguration {
                switch item {
                case let .loadEarlierHeader(isLoading):
                    Button {
                        OrbitHaptics.trigger(.selection)
                        p.onLoadEarlier()
                    } label: {
                        Text(OrbitL10n.tr("Load earlier messages"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(p.palette.fgMuted)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(isLoading ? 0 : 1)
                    .disabled(isLoading)
                    .accessibilityIdentifier("orbit.stage.loadEarlierButton")
                    .environment(\.orbitPalette, p.palette)

                case let .displayRow(row):
                    StageDisplayRowView(
                        row: row,
                        activeCwd: p.activeCwd,
                        selectedHostId: p.selectedHostId,
                        isHostOnline: p.isHostOnline,
                        isActiveAgentTurnBusy: p.isActiveAgentTurnBusy,
                        expandAllWorkGroupsByDefault: p.expandAllWorkGroupsByDefault,
                        expandFirstStepByDefault: p.expandFirstStepByDefault,
                        expandFirstTurnByDefault: p.expandFirstTurnByDefault,
                        isPermissionLive: row.permissionContext.map { ctx in
                            let host = ctx.childHostId ?? p.selectedHostId ?? ""
                            return p.livePendingPermissionIds.contains(
                                "\(host)::\(ctx.childAgentId)::\(ctx.permissionRequestId)"
                            )
                        } ?? false,
                        hostName: row.isPersonalAgentReport && hasMultipleHosts
                            ? (row.reportSourceHostId ?? p.selectedHostId).flatMap { p.hostDisplayNames[$0] }
                            : nil,
                        delegatedPromptContext: p.delegatedPromptContext,
                        livePendingPermissionIds: p.livePendingPermissionIds,
                        actions: p.actions,
                        expansionStore: p.expansionStore,
                        onRequestRewind: p.onRequestRewind,
                        onOpenImageGallery: p.onOpenImageGallery
                    )
                    .environment(\.orbitPalette, p.palette)

                case let .activityWaveFooter(wave, isInteractive):
                    StageActivityWaveView(
                        summary: wave,
                        isInteractive: isInteractive,
                        onTap: isInteractive ? { p.onTapActivityWave(wave.primarySection) } : nil
                    )
                    .environment(\.orbitPalette, p.palette)

                case .busyPlaceholderFooter:
                    Color.clear.frame(height: 36)
                }
            }
            .margins(.all, 0)
            return cell
        }
    }
}
