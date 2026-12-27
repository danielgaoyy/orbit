import AppKit
import Foundation
import SwiftUI

// MARK: - Stage-Wide Native AppKit Cross-Block & Cross-Turn Text Selection Coordinator (Layer 2)

/// Identifies the semantic surface of a registered `OrbitInlineLinkTextView` so cross-block `⌘C`
/// reconstructs clean plain text / Markdown (fencing code blocks only when mixed with prose and
/// preserving TSV layout across table cells).
enum OrbitStageSelectableRole: Equatable {
    case prose
    case codeBlock(language: String)
    case codeBlockLine(blockKey: String, language: String)
    case tableCell(tableKey: String, row: Int, col: Int)
}

@MainActor
final class OrbitStageCrossBlockSelectionCoordinator {
    private static let coordinators = NSMapTable<NSScrollView, OrbitStageCrossBlockSelectionCoordinator>.weakToStrongObjects()

    private weak var scrollView: NSScrollView?
    private weak var observedWindow: NSWindow?
    private let participants = NSHashTable<OrbitInlineLinkTextView>.weakObjects()
    private var participantsGeneration: UInt64 = 0

    private weak var anchorView: OrbitInlineLinkTextView?
    private var anchorRange: NSRange = NSRange(location: 0, length: 0)
    private weak var focusView: OrbitInlineLinkTextView?
    private var focusRange: NSRange = NSRange(location: 0, length: 0)

    private var mouseDownMonitor: Any?
    private var becomeKeyObserver: NSObjectProtocol?
    private var resignKeyObserver: NSObjectProtocol?
    private var isDragging: Bool = false

    private init(scrollView: NSScrollView) {
        self.scrollView = scrollView
        installWindowObserversIfNeeded()
    }

    // MARK: - Attachment & Lookup

    @discardableResult
    static func attach(to scrollView: NSScrollView) -> OrbitStageCrossBlockSelectionCoordinator {
        if let existing = coordinators.object(forKey: scrollView) {
            existing.installWindowObserversIfNeeded()
            if let docView = scrollView.documentView {
                existing.reconcileMountedParticipants(in: docView)
            }
            return existing
        }
        let coordinator = OrbitStageCrossBlockSelectionCoordinator(scrollView: scrollView)
        coordinators.setObject(coordinator, forKey: scrollView)
        if let docView = scrollView.documentView {
            coordinator.reconcileMountedParticipants(in: docView)
        }
        return coordinator
    }

    static func detach(from scrollView: NSScrollView) {
        if let existing = coordinators.object(forKey: scrollView) {
            existing.teardownMonitors()
            coordinators.removeObject(forKey: scrollView)
        }
    }

    /// Walks up the AppKit view hierarchy (skipping inner horizontal code/table scroll views)
    /// to locate the enclosing conversation Stage `NSScrollView` coordinator.
    static func coordinator(for view: NSView) -> OrbitStageCrossBlockSelectionCoordinator? {
        var cursor: NSView? = view.superview
        while let current = cursor {
            if let sv = current as? NSScrollView,
               let coord = coordinators.object(forKey: sv) {
                return coord
            }
            cursor = current.superview
        }
        return nil
    }

    // MARK: - Participant Registry

    func register(_ textView: OrbitInlineLinkTextView) {
        if !participants.contains(textView) {
            participantsGeneration &+= 1
        }
        participants.add(textView)
        installWindowObserversIfNeeded()
    }

    /// Discovers any `OrbitInlineLinkTextView` descendants that mounted before `attach(to:)` ran
    /// or were reparented by SwiftUI view diffing.
    func reconcileMountedParticipants(in rootView: NSView) {
        var stack: [NSView] = [rootView]
        while let current = stack.popLast() {
            if let tv = current as? OrbitInlineLinkTextView {
                if !participants.contains(tv) {
                    participantsGeneration &+= 1
                }
                participants.add(tv)
                tv.attachResolvedCoordinatorIfNeeded(self)
                continue
            }
            if !current.subviews.isEmpty {
                stack.append(contentsOf: current.subviews)
            }
        }
    }

    func unregister(_ textView: OrbitInlineLinkTextView) {
        if participants.contains(textView) {
            participantsGeneration &+= 1
        }
        participants.remove(textView)
        if anchorView === textView {
            anchorView = nil
            anchorRange = NSRange(location: 0, length: 0)
        }
        if focusView === textView {
            focusView = nil
            focusRange = NSRange(location: 0, length: 0)
        }
    }

    var hasAnySelection: Bool {
        for view in participants.allObjects {
            if view.selectedRange().length > 0 {
                return true
            }
        }
        return false
    }

    var hasCrossBlockSelection: Bool {
        var selectedCount = 0
        for view in participants.allObjects {
            if view.selectedRange().length > 0 {
                selectedCount += 1
                if selectedCount >= 2 {
                    return true
                }
            }
        }
        return false
    }

    func clearAllSelections(except keptView: OrbitInlineLinkTextView? = nil) {
        for view in participants.allObjects where view !== keptView {
            if view.selectedRange().length > 0 {
                view.setSelectedRange(NSRange(location: 0, length: 0))
            }
            if view.isPartOfActiveCrossBlockSelection {
                view.isPartOfActiveCrossBlockSelection = false
            }
        }
        if keptView == nil {
            anchorView = nil
            anchorRange = NSRange(location: 0, length: 0)
            focusView = nil
            focusRange = NSRange(location: 0, length: 0)
        } else if let keptView {
            keptView.isPartOfActiveCrossBlockSelection = false
        }
    }

    // MARK: - Window & Passive Outside-Click Monitors

    private func installWindowObserversIfNeeded() {
        guard let window = scrollView?.window else { return }
        if observedWindow === window, mouseDownMonitor != nil {
            return
        }
        teardownMonitors()
        observedWindow = window

        let nc = NotificationCenter.default
        becomeKeyObserver = nc.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCrossBlockHighlightAppearance()
            }
        }
        resignKeyObserver = nc.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCrossBlockHighlightAppearance()
            }
        }

        // Passive monitor (always returns `event` untouched) to clear stale Stage selections
        // when the user clicks elsewhere in the window (whitespace, sidebar, composer, buttons).
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handlePassiveWindowMouseDown(event)
            }
            return event
        }
    }

    private func teardownMonitors() {
        if let monitor = mouseDownMonitor {
            NSEvent.removeMonitor(monitor)
            mouseDownMonitor = nil
        }
        if let observer = becomeKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            becomeKeyObserver = nil
        }
        if let observer = resignKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            resignKeyObserver = nil
        }
        observedWindow = nil
    }

    private func refreshCrossBlockHighlightAppearance() {
        for view in participants.allObjects where view.isPartOfActiveCrossBlockSelection {
            view.needsDisplay = true
        }
    }

    private func handlePassiveWindowMouseDown(_ event: NSEvent) {
        guard !isDragging,
              let window = scrollView?.window,
              event.window === window,
              hasAnySelection,
              !event.modifierFlags.contains(.shift) else {
            return
        }
        guard let contentView = window.contentView else { return }
        let pt = contentView.convert(event.locationInWindow, from: nil)
        var hit: NSView? = contentView.hitTest(pt)
        while let current = hit {
            if let tv = current as? OrbitInlineLinkTextView, participants.contains(tv) {
                // Click landed inside a participant; `handleMouseDown` will take over.
                return
            }
            hit = current.superview
        }
        clearAllSelections()
    }

    // MARK: - Reading-Order Participant Sorting

    func sortedParticipants() -> [(view: OrbitInlineLinkTextView, frame: CGRect)] {
        guard let scrollView, let docView = scrollView.documentView else { return [] }
        let targetWindow = scrollView.window
        var entries: [(view: OrbitInlineLinkTextView, frame: CGRect)] = []
        let all = participants.allObjects
        entries.reserveCapacity(all.count)

        for tv in all {
            guard tv.window === targetWindow,
                  !tv.isHiddenOrHasHiddenAncestor,
                  (tv.textStorage?.length ?? 0) > 0 else {
                continue
            }
            let frame = docView.convert(tv.bounds, from: tv)
            guard frame.width >= 1, frame.height >= 1 else { continue }
            entries.append((tv, frame))
        }

        let isFlipped = docView.isFlipped
        entries.sort { lhs, rhs in
            if isFlipped {
                if abs(lhs.frame.minY - rhs.frame.minY) > 4.0 {
                    return lhs.frame.minY < rhs.frame.minY
                }
                return lhs.frame.minX < rhs.frame.minX
            } else {
                if abs(lhs.frame.maxY - rhs.frame.maxY) > 4.0 {
                    return lhs.frame.maxY > rhs.frame.maxY
                }
                return lhs.frame.minX < rhs.frame.minX
            }
        }
        return entries
    }

    // MARK: - Pure Range-Allocation Algorithm (Unit-Tested)

    /// Computes exact per-participant `NSRange` selections given anchor & focus endpoints in
    /// document-sorted participant space. Supports forward drag, reverse drag, single-view drag,
    /// and multi-character word/paragraph anchor granularity.
    static func computeParticipantRanges(
        anchorViewIndex: Int,
        anchorRange: NSRange,
        focusViewIndex: Int,
        focusRange: NSRange,
        lengths: [Int]
    ) -> [NSRange] {
        var result = Array(repeating: NSRange(location: 0, length: 0), count: lengths.count)
        guard anchorViewIndex >= 0, anchorViewIndex < lengths.count,
              focusViewIndex >= 0, focusViewIndex < lengths.count else {
            return result
        }

        func clamp(_ r: NSRange, maxLen: Int) -> NSRange {
            let loc = min(max(0, r.location), maxLen)
            let end = min(max(loc, NSMaxRange(r)), maxLen)
            return NSRange(location: loc, length: end - loc)
        }

        let a = clamp(anchorRange, maxLen: lengths[anchorViewIndex])
        let f = clamp(focusRange, maxLen: lengths[focusViewIndex])

        if anchorViewIndex == focusViewIndex {
            let loc = min(a.location, f.location)
            let end = max(NSMaxRange(a), NSMaxRange(f))
            result[anchorViewIndex] = NSRange(location: loc, length: max(0, end - loc))
            return result
        }

        if anchorViewIndex < focusViewIndex {
            // Forward (downward) cross-block drag.
            let aLen = lengths[anchorViewIndex]
            result[anchorViewIndex] = NSRange(location: a.location, length: max(0, aLen - a.location))
            if anchorViewIndex + 1 < focusViewIndex {
                for mid in (anchorViewIndex + 1)..<focusViewIndex {
                    result[mid] = NSRange(location: 0, length: lengths[mid])
                }
            }
            let fEnd = NSMaxRange(f)
            result[focusViewIndex] = NSRange(location: 0, length: fEnd)
        } else {
            // Reverse (upward) cross-block drag.
            let fLen = lengths[focusViewIndex]
            result[focusViewIndex] = NSRange(location: f.location, length: max(0, fLen - f.location))
            if focusViewIndex + 1 < anchorViewIndex {
                for mid in (focusViewIndex + 1)..<anchorViewIndex {
                    result[mid] = NSRange(location: 0, length: lengths[mid])
                }
            }
            let aEnd = NSMaxRange(a)
            result[anchorViewIndex] = NSRange(location: 0, length: aEnd)
        }

        return result
    }

    // MARK: - Interactive Mouse-Down & Cross-Block Drag Tracking

    func handleMouseDown(on clickedView: OrbitInlineLinkTextView, event: NSEvent) -> Bool {
        guard event.buttonNumber == 0,
              let window = clickedView.window,
              let scrollView,
              let docView = scrollView.documentView else {
            return false
        }

        installWindowObserversIfNeeded()
        if !participants.contains(clickedView) {
            reconcileMountedParticipants(in: docView)
        }
        window.makeFirstResponder(clickedView)

        let localStartPt = clickedView.convert(event.locationInWindow, from: nil)
        let clickCount = event.clickCount
        let isShiftExtend = event.modifierFlags.contains(.shift) && anchorView != nil
        let isSingleLinkClickCandidate = (clickCount == 1 && !isShiftExtend && clickedView.linkHit(at: localStartPt) != nil)

        let clickedCharRange = characterRange(in: clickedView, at: localStartPt, clickCount: clickCount)

        if isShiftExtend, let existingAnchor = anchorView {
            focusView = clickedView
            focusRange = clickedCharRange
            applyCrossBlockSelection(
                anchorView: existingAnchor,
                anchorRange: anchorRange,
                focusView: clickedView,
                focusRange: clickedCharRange
            )
        } else {
            clearAllSelections(except: clickedView)
            anchorView = clickedView
            anchorRange = clickedCharRange
            focusView = clickedView
            focusRange = clickedCharRange
            clickedView.setSelectedRange(clickedCharRange)
        }

        let startWindowPt = event.locationInWindow
        var didDrag = false
        var periodicRunning = false
        isDragging = true

        // Snapshot reading-order participant geometry once per drag session so 120Hz–240Hz
        // `.leftMouseDragged` events avoid O(M log M) view-hierarchy coordinate transforms.
        // Invalidated automatically on participant mount/unmount (`participantsGeneration`),
        // autoscroll viewport shifts, `docView` resize, or streaming text-length changes.
        var dragSnapshot: (
            ordered: [(view: OrbitInlineLinkTextView, frame: CGRect)],
            anchorIdx: Int,
            lengths: [Int],
            docSize: NSSize,
            participantsGen: UInt64
        )? = nil
        var previousAppliedRanges: [NSRange]? = nil
        var didClearNonSnapshotParticipants = false

        defer {
            isDragging = false
            if periodicRunning {
                NSEvent.stopPeriodicEvents()
            }
        }

        func resolveDragSnapshot() -> (
            ordered: [(view: OrbitInlineLinkTextView, frame: CGRect)],
            anchorIdx: Int,
            lengths: [Int]
        )? {
            guard let activeAnchor = anchorView else { return nil }
            let currentDocSize = docView.frame.size
            if var snap = dragSnapshot,
               snap.participantsGen == participantsGeneration,
               abs(snap.docSize.width - currentDocSize.width) < 0.5,
               abs(snap.docSize.height - currentDocSize.height) < 0.5,
               snap.anchorIdx < snap.ordered.count,
               snap.ordered[snap.anchorIdx].view === activeAnchor,
               (activeAnchor.textStorage?.length ?? 0) == snap.lengths[snap.anchorIdx] {
                // Refresh live textStorage lengths in O(M) integers (zero geometry transforms) so
                // same-line streaming character appends stay selectable up to the newest glyph.
                var lengthsMutated = false
                for i in snap.ordered.indices {
                    let liveLen = snap.ordered[i].view.textStorage?.length ?? 0
                    if snap.lengths[i] != liveLen {
                        snap.lengths[i] = liveLen
                        lengthsMutated = true
                    }
                }
                if lengthsMutated {
                    dragSnapshot = snap
                    previousAppliedRanges = nil
                }
                return (snap.ordered, snap.anchorIdx, snap.lengths)
            }
            let ordered = sortedParticipants()
            guard let anchorIdx = ordered.firstIndex(where: { $0.view === activeAnchor }) else {
                dragSnapshot = nil
                return nil
            }
            let lengths = ordered.map { $0.view.textStorage?.length ?? 0 }
            dragSnapshot = (ordered, anchorIdx, lengths, currentDocSize, participantsGeneration)
            previousAppliedRanges = nil
            didClearNonSnapshotParticipants = false
            return (ordered, anchorIdx, lengths)
        }

        func updateSelectionForWindowPoint(_ windowPt: NSPoint) {
            guard let snap = resolveDragSnapshot() else { return }
            let ordered = snap.ordered
            let anchorIdx = snap.anchorIdx

            let docPt = docView.convert(windowPt, from: nil)
            let resolved = resolveFocusEndpoint(
                docPoint: docPt,
                windowPoint: windowPt,
                ordered: ordered,
                anchorIndex: anchorIdx,
                isFlipped: docView.isFlipped,
                clickCount: clickCount
            )
            focusView = ordered[resolved.viewIndex].view
            focusRange = resolved.charRange

            let ranges = Self.computeParticipantRanges(
                anchorViewIndex: anchorIdx,
                anchorRange: anchorRange,
                focusViewIndex: resolved.viewIndex,
                focusRange: resolved.charRange,
                lengths: snap.lengths
            )
            if ranges == previousAppliedRanges {
                return
            }
            let activeSpanCount = ranges.reduce(into: 0) { count, range in
                if range.length > 0 { count += 1 }
            }
            let isMultiBlock = activeSpanCount >= 2

            if !didClearNonSnapshotParticipants {
                let activeViews = Set(ordered.map { ObjectIdentifier($0.view) })
                for other in participants.allObjects where !activeViews.contains(ObjectIdentifier(other)) {
                    if other.selectedRange().length > 0 {
                        other.setSelectedRange(NSRange(location: 0, length: 0))
                    }
                    if other.isPartOfActiveCrossBlockSelection {
                        other.isPartOfActiveCrossBlockSelection = false
                    }
                }
                didClearNonSnapshotParticipants = true
            }

            for (idx, entry) in ordered.enumerated() {
                let targetRange = ranges[idx]
                let shouldHighlightAsCrossBlock = isMultiBlock && targetRange.length > 0
                if entry.view.isPartOfActiveCrossBlockSelection != shouldHighlightAsCrossBlock {
                    entry.view.isPartOfActiveCrossBlockSelection = shouldHighlightAsCrossBlock
                }
                if previousAppliedRanges?[idx] != targetRange && entry.view.selectedRange() != targetRange {
                    entry.view.setSelectedRange(targetRange)
                }
            }
            previousAppliedRanges = ranges
        }

        func edgeAutoscrollDelta(for windowPt: NSPoint) -> CGFloat {
            let clipView = scrollView.contentView
            let clipPt = clipView.convert(windowPt, from: nil)
            let visible = clipView.bounds
            let edgeZone: CGFloat = 24
            let isClipFlipped = clipView.isFlipped

            if isClipFlipped {
                if clipPt.y < visible.minY + edgeZone {
                    let overshoot = (visible.minY + edgeZone) - clipPt.y
                    return -min(24, max(3, overshoot * 0.35))
                }
                if clipPt.y > visible.maxY - edgeZone {
                    let overshoot = clipPt.y - (visible.maxY - edgeZone)
                    return min(24, max(3, overshoot * 0.35))
                }
            } else {
                if clipPt.y > visible.maxY - edgeZone {
                    let overshoot = clipPt.y - (visible.maxY - edgeZone)
                    return min(24, max(3, overshoot * 0.35))
                }
                if clipPt.y < visible.minY + edgeZone {
                    let overshoot = (visible.minY + edgeZone) - clipPt.y
                    return -min(24, max(3, overshoot * 0.35))
                }
            }
            return 0
        }

        func performAutoscroll(deltaY: CGFloat) {
            guard abs(deltaY) > 0.1 else { return }
            let clipView = scrollView.contentView
            let visible = clipView.bounds
            let maxOriginY = max(0, docView.frame.height - visible.height)
            let nextY = min(max(0, visible.origin.y + deltaY), maxOriginY)
            if abs(nextY - visible.origin.y) > 0.1 {
                clipView.scroll(to: NSPoint(x: visible.origin.x, y: nextY))
                scrollView.reflectScrolledClipView(clipView)
                dragSnapshot = nil
            }
        }

        var latestWindowPt = startWindowPt

        while let nextEvent = window.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp, .periodic],
            until: .distantFuture,
            inMode: .eventTracking,
            dequeue: true
        ) {
            switch nextEvent.type {
            case .leftMouseDragged:
                latestWindowPt = nextEvent.locationInWindow
                let dx = latestWindowPt.x - startWindowPt.x
                let dy = latestWindowPt.y - startWindowPt.y
                if !didDrag && hypot(dx, dy) > 3.0 {
                    didDrag = true
                    clickedView.clearHoverLinkState()
                    NSCursor.iBeam.set()
                }
                if didDrag {
                    updateSelectionForWindowPoint(latestWindowPt)
                    let scrollDelta = edgeAutoscrollDelta(for: latestWindowPt)
                    if abs(scrollDelta) > 0.1 {
                        if !periodicRunning {
                            NSEvent.startPeriodicEvents(afterDelay: 0.04, withPeriod: 0.016)
                            periodicRunning = true
                        }
                    } else if periodicRunning {
                        NSEvent.stopPeriodicEvents()
                        periodicRunning = false
                    }
                }

            case .periodic:
                if didDrag {
                    latestWindowPt = window.mouseLocationOutsideOfEventStream
                    let scrollDelta = edgeAutoscrollDelta(for: latestWindowPt)
                    if abs(scrollDelta) > 0.1 {
                        performAutoscroll(deltaY: scrollDelta)
                        updateSelectionForWindowPoint(latestWindowPt)
                    } else if periodicRunning {
                        NSEvent.stopPeriodicEvents()
                        periodicRunning = false
                    }
                }

            case .leftMouseUp:
                if !didDrag && isSingleLinkClickCandidate {
                    let upPt = clickedView.convert(nextEvent.locationInWindow, from: nil)
                    if let hit = clickedView.linkHit(at: upPt) {
                        clickedView.onOpenURL?(hit.url)
                    }
                } else if !didDrag && clickCount == 1 && !isShiftExtend {
                    clickedView.setSelectedRange(NSRange(location: clickedCharRange.location, length: 0))
                    clearAllSelections(except: clickedView)
                }
                return true

            default:
                break
            }
        }

        return true
    }

    // MARK: - Focus Endpoint Resolution & Multi-View Application

    private func characterRange(
        in textView: OrbitInlineLinkTextView,
        at localPoint: NSPoint,
        clickCount: Int
    ) -> NSRange {
        let len = textView.textStorage?.length ?? 0
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let clampedPt = NSPoint(
            x: min(max(0, localPoint.x), max(0, textView.bounds.width)),
            y: min(max(0, localPoint.y), max(0, textView.bounds.height))
        )
        let idx = min(textView.characterIndexForInsertion(at: clampedPt), len)
        if clickCount == 2 {
            let probe = NSRange(location: min(idx, max(0, len - 1)), length: 0)
            return textView.selectionRange(forProposedRange: probe, granularity: .selectByWord)
        }
        if clickCount >= 3 {
            let probe = NSRange(location: min(idx, max(0, len - 1)), length: 0)
            return textView.selectionRange(forProposedRange: probe, granularity: .selectByParagraph)
        }
        return NSRange(location: idx, length: 0)
    }

    private func resolveFocusEndpoint(
        docPoint: NSPoint,
        windowPoint: NSPoint,
        ordered: [(view: OrbitInlineLinkTextView, frame: CGRect)],
        anchorIndex: Int,
        isFlipped: Bool,
        clickCount: Int
    ) -> (viewIndex: Int, charRange: NSRange) {
        // 1. Direct containment hit (highest precision, including table cells side-by-side).
        for (idx, entry) in ordered.enumerated() {
            if entry.frame.contains(docPoint) {
                let localPt = entry.view.convert(windowPoint, from: nil)
                return (idx, characterRange(in: entry.view, at: localPt, clickCount: clickCount))
            }
        }

        // 2. Vertical overlap hit (pointer is in left/right margin beside a block or table row).
        var verticalMatches: [Int] = []
        for (idx, entry) in ordered.enumerated() {
            if docPoint.y >= entry.frame.minY - 2 && docPoint.y <= entry.frame.maxY + 2 {
                verticalMatches.append(idx)
            }
        }
        if !verticalMatches.isEmpty {
            let bestIdx = verticalMatches.min(by: { lhs, rhs in
                let lf = ordered[lhs].frame
                let rf = ordered[rhs].frame
                let ld = docPoint.x < lf.minX ? (lf.minX - docPoint.x) : (docPoint.x > lf.maxX ? (docPoint.x - lf.maxX) : 0)
                let rd = docPoint.x < rf.minX ? (rf.minX - docPoint.x) : (docPoint.x > rf.maxX ? (docPoint.x - rf.maxX) : 0)
                return ld < rd
            }) ?? verticalMatches[0]
            let target = ordered[bestIdx]
            let localPt = target.view.convert(windowPoint, from: nil)
            let clampedX: CGFloat = docPoint.x < target.frame.minX
                ? 0
                : (docPoint.x > target.frame.maxX ? target.view.bounds.width : localPt.x)
            let clampedPt = NSPoint(x: clampedX, y: localPt.y)
            return (bestIdx, characterRange(in: target.view, at: clampedPt, clickCount: clickCount))
        }

        // 3. Strictly above the first block or strictly below the last block.
        let isAboveFirst = isFlipped
            ? (docPoint.y < ordered[0].frame.minY)
            : (docPoint.y > ordered[0].frame.maxY)
        if isAboveFirst {
            return (0, NSRange(location: 0, length: 0))
        }
        let lastIdx = ordered.count - 1
        let isBelowLast = isFlipped
            ? (docPoint.y > ordered[lastIdx].frame.maxY)
            : (docPoint.y < ordered[lastIdx].frame.minY)
        if isBelowLast {
            let lastLen = ordered[lastIdx].view.textStorage?.length ?? 0
            return (lastIdx, NSRange(location: lastLen, length: 0))
        }

        // 4. Vertical gap between two blocks (e.g., code header, horizontal rule, inter-turn spacing).
        var lastAboveIdx = 0
        var firstBelowIdx = lastIdx
        for (idx, entry) in ordered.enumerated() {
            let isEntryAbove = isFlipped ? (entry.frame.maxY <= docPoint.y) : (entry.frame.minY >= docPoint.y)
            if isEntryAbove {
                lastAboveIdx = idx
            } else {
                firstBelowIdx = idx
                break
            }
        }

        if lastAboveIdx >= anchorIndex {
            let len = ordered[lastAboveIdx].view.textStorage?.length ?? 0
            return (lastAboveIdx, NSRange(location: len, length: 0))
        } else {
            return (firstBelowIdx, NSRange(location: 0, length: 0))
        }
    }

    private func applyCrossBlockSelection(
        anchorView: OrbitInlineLinkTextView,
        anchorRange: NSRange,
        focusView: OrbitInlineLinkTextView,
        focusRange: NSRange
    ) {
        let ordered = sortedParticipants()
        guard let anchorIdx = ordered.firstIndex(where: { $0.view === anchorView }),
              let focusIdx = ordered.firstIndex(where: { $0.view === focusView }) else {
            return
        }
        applyCrossBlockSelection(
            ordered: ordered,
            anchorIndex: anchorIdx,
            anchorRange: anchorRange,
            focusIndex: focusIdx,
            focusRange: focusRange
        )
    }

    private func applyCrossBlockSelection(
        ordered: [(view: OrbitInlineLinkTextView, frame: CGRect)],
        anchorIndex: Int,
        anchorRange: NSRange,
        focusIndex: Int,
        focusRange: NSRange
    ) {
        let lengths = ordered.map { $0.view.textStorage?.length ?? 0 }
        let ranges = Self.computeParticipantRanges(
            anchorViewIndex: anchorIndex,
            anchorRange: anchorRange,
            focusViewIndex: focusIndex,
            focusRange: focusRange,
            lengths: lengths
        )

        let activeSpanCount = ranges.reduce(into: 0) { count, range in
            if range.length > 0 { count += 1 }
        }
        let isMultiBlock = activeSpanCount >= 2

        let activeViews = Set(ordered.map { ObjectIdentifier($0.view) })
        for other in participants.allObjects where !activeViews.contains(ObjectIdentifier(other)) {
            if other.selectedRange().length > 0 {
                other.setSelectedRange(NSRange(location: 0, length: 0))
            }
            if other.isPartOfActiveCrossBlockSelection {
                other.isPartOfActiveCrossBlockSelection = false
            }
        }

        for (idx, entry) in ordered.enumerated() {
            let targetRange = ranges[idx]
            let shouldHighlightAsCrossBlock = isMultiBlock && targetRange.length > 0
            if entry.view.isPartOfActiveCrossBlockSelection != shouldHighlightAsCrossBlock {
                entry.view.isPartOfActiveCrossBlockSelection = shouldHighlightAsCrossBlock
            }
            if entry.view.selectedRange() != targetRange {
                entry.view.setSelectedRange(targetRange)
            }
        }
    }

    // MARK: - Smart Cross-Block Pasteboard Reconstruction

    static func normalizeListMarkerTabs(in text: String) -> String {
        guard text.contains("\t") else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var out: [String] = []
        out.reserveCapacity(lines.count)
        for rawLine in lines {
            let line = String(rawLine)
            if line.hasPrefix("•\t") {
                out.append("• " + line.dropFirst(2))
            } else if line.hasPrefix("◦\t") {
                out.append("◦ " + line.dropFirst(2))
            } else if line.hasPrefix("▪\t") {
                out.append("▪ " + line.dropFirst(2))
            } else if line.hasPrefix("☑\t") {
                out.append("[x] " + line.dropFirst(2))
            } else if line.hasPrefix("☐\t") {
                out.append("[ ] " + line.dropFirst(2))
            } else if let tabIdx = line.firstIndex(of: "\t") {
                let prefix = line[..<tabIdx]
                if prefix.hasSuffix("."),
                   prefix.count >= 2,
                   prefix.dropLast().allSatisfy(\.isNumber) {
                    out.append(String(prefix) + " " + line[line.index(after: tabIdx)...])
                } else {
                    out.append(line)
                }
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    /// Extracts copyable plain text from `storage` in `range`, seamlessly substituting any inline
    /// `NSTextAttachment` (`\u{FFFC}`, e.g. complex WebKit MathML snapshots) with its `.orbitCopyText`.
    static func extractPlainText(from storage: NSAttributedString, range: NSRange) -> String {
        guard range.length > 0, range.location >= 0, NSMaxRange(range) <= storage.length else {
            return ""
        }
        let raw = (storage.string as NSString).substring(with: range)
        guard raw.contains("\u{FFFC}") else {
            return raw
        }
        var out = ""
        out.reserveCapacity(raw.count + 16)
        let fullStr = storage.string as NSString
        storage.enumerateAttribute(.orbitCopyText, in: range, options: []) { value, subRange, _ in
            if let replacement = value as? String, !replacement.isEmpty {
                out.append(replacement)
            } else {
                let piece = fullStr.substring(with: subRange)
                if piece.contains("\u{FFFC}") {
                    out.append(piece.replacingOccurrences(of: "\u{FFFC}", with: ""))
                } else {
                    out.append(piece)
                }
            }
        }
        return out
    }

    static func assembleCopiedText(
        from segments: [(text: String, role: OrbitStageSelectableRole)]
    ) -> String {
        let nonEmpty = segments.filter { !$0.text.isEmpty }
        guard !nonEmpty.isEmpty else { return "" }

        // Coalesce consecutive `.codeBlockLine` rows sharing the same `blockKey` into one `.codeBlock`.
        var merged: [(text: String, role: OrbitStageSelectableRole)] = []
        merged.reserveCapacity(nonEmpty.count)
        for seg in nonEmpty {
            if case let .codeBlockLine(blockKey, language) = seg.role {
                if let last = merged.last,
                   case let .codeBlockLine(prevKey, _) = last.role,
                   prevKey == blockKey {
                    merged[merged.count - 1] = (last.text + "\n" + seg.text, seg.role)
                } else {
                    merged.append((seg.text, .codeBlockLine(blockKey: blockKey, language: language)))
                }
            } else {
                merged.append(seg)
            }
        }
        let normalized: [(text: String, role: OrbitStageSelectableRole)] = merged.map { item in
            if case let .codeBlockLine(_, language) = item.role {
                return (item.text, .codeBlock(language: language))
            }
            return item
        }

        // Single code block selected on its own: return exact verbatim code without fences.
        if normalized.count == 1 {
            let only = normalized[0]
            switch only.role {
            case .codeBlock, .codeBlockLine:
                return only.text
            case .prose, .tableCell:
                return normalizeListMarkerTabs(in: only.text)
            }
        }

        let hasNonCodeBlock = normalized.contains {
            switch $0.role {
            case .codeBlock, .codeBlockLine: return false
            case .prose, .tableCell: return true
            }
        }

        var output = ""
        var prevRole: OrbitStageSelectableRole? = nil

        for segment in normalized {
            let formatted: String
            switch segment.role {
            case let .codeBlock(language), let .codeBlockLine(_, language):
                if hasNonCodeBlock {
                    let fenceLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedEnd = segment.text.hasSuffix("\n") ? segment.text : (segment.text + "\n")
                    formatted = "```\(fenceLang)\n\(trimmedEnd)```"
                } else {
                    formatted = segment.text
                }
            case .prose, .tableCell:
                formatted = normalizeListMarkerTabs(in: segment.text)
            }

            if let prev = prevRole {
                switch (prev, segment.role) {
                case let (.tableCell(t1, r1, _), .tableCell(t2, r2, _)) where t1 == t2:
                    output += (r1 == r2) ? "\t" : "\n"
                default:
                    output += "\n\n"
                }
            }

            output += formatted
            prevRole = segment.role
        }

        return output
    }

    func selectedTextForCopy() -> String? {
        let ordered = sortedParticipants()
        var segments: [(text: String, role: OrbitStageSelectableRole)] = []
        for entry in ordered {
            let range = entry.view.selectedRange()
            guard range.length > 0, let storage = entry.view.textStorage else { continue }
            let fullLen = storage.length
            guard range.location >= 0, NSMaxRange(range) <= fullLen else { continue }
            let sub = Self.extractPlainText(from: storage, range: range)
            segments.append((sub, entry.view.selectionRole))
        }
        guard !segments.isEmpty else { return nil }
        return Self.assembleCopiedText(from: segments)
    }

    @discardableResult
    func copySelectionToPasteboard() -> Bool {
        guard let copied = selectedTextForCopy(), !copied.isEmpty else {
            return false
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(copied, forType: .string)
        return true
    }
}

/// Zero-overhead AppKit bridge mounted inside standalone Markdown preview `ScrollView`s (File Viewer,
/// Markdown Artifacts) to calibrate `40pt` line-scroll physics on mount and attach
/// `OrbitStageCrossBlockSelectionCoordinator` across chunked `LazyVStack` prose/code views.
struct OrbitMacMarkdownScrollViewBridge: NSViewRepresentable {
    final class Coordinator {
        weak var attachedScrollView: NSScrollView?

        @MainActor
        func attachIfNeeded(from view: NSView) {
            if let sv = view.enclosingScrollView {
                attach(to: sv)
                return
            }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, let sv = view.enclosingScrollView else { return }
                self.attach(to: sv)
            }
        }

        @MainActor
        private func attach(to scrollView: NSScrollView) {
            guard attachedScrollView !== scrollView else { return }
            if let old = attachedScrollView {
                OrbitStageCrossBlockSelectionCoordinator.detach(from: old)
            }
            attachedScrollView = scrollView
            OrbitMacScrollPhysicsController.calibrateScrollView(scrollView)
            OrbitStageCrossBlockSelectionCoordinator.attach(to: scrollView)
        }

        @MainActor
        func detach() {
            if let old = attachedScrollView {
                OrbitStageCrossBlockSelectionCoordinator.detach(from: old)
                attachedScrollView = nil
            }
        }
    }

    final class ProbeView: NSView {
        weak var coordinator: Coordinator?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                coordinator?.attachIfNeeded(from: self)
            } else {
                coordinator?.detach()
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.coordinator = context.coordinator
        context.coordinator.attachIfNeeded(from: nsView)
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }
}
