import Combine
import SwiftUI
import UIKit

// MARK: - PTY Input Mode & Per-Slot LRU Draft Persistence (H-42)

enum OrbitPtyInputMode: String, CaseIterable, Identifiable {
    case raw
    case line

    var id: String { rawValue }

    var label: String {
        switch self {
        case .raw: return OrbitL10n.tr("Raw")
        case .line: return OrbitL10n.tr("Line")
        }
    }
}

/// Persists pending line-mode drafts per `(hostId, slot)` across Raw/Line toggles,
/// slot switches, and sheet dismiss/reopen cycles with LRU eviction (H-42).
@MainActor
final class OrbitPtyDraftStore {
    static let shared = OrbitPtyDraftStore()
    private static let maxEntries = 64
    private static let memoryWarningRetainedCount = 8

    private var draftsByKey: [String: String] = [:]
    private var accessOrder: [String] = []
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneOnMemoryWarning()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    private func key(hostId: String, slot: UInt8) -> String {
        "\(hostId)::\(slot)"
    }

    private func touch(_ k: String) {
        if let idx = accessOrder.firstIndex(of: k) {
            accessOrder.remove(at: idx)
        }
        accessOrder.append(k)
    }

    private func removeKey(_ k: String) {
        draftsByKey.removeValue(forKey: k)
        if let idx = accessOrder.firstIndex(of: k) {
            accessOrder.remove(at: idx)
        }
    }

    func draft(hostId: String, slot: UInt8) -> String {
        guard !hostId.isEmpty else { return "" }
        let k = key(hostId: hostId, slot: slot)
        guard let value = draftsByKey[k] else { return "" }
        touch(k)
        return value
    }

    func setDraft(_ text: String, hostId: String, slot: UInt8) {
        guard !hostId.isEmpty else { return }
        let k = key(hostId: hostId, slot: slot)
        if text.isEmpty {
            removeKey(k)
        } else {
            draftsByKey[k] = text
            touch(k)
            while draftsByKey.count > Self.maxEntries, !accessOrder.isEmpty {
                let evicted = accessOrder.removeFirst()
                draftsByKey.removeValue(forKey: evicted)
            }
        }
    }

    func purgeHost(_ hostId: String) {
        guard !hostId.isEmpty else { return }
        let prefix = "\(hostId)::"
        draftsByKey = draftsByKey.filter { !$0.key.hasPrefix(prefix) }
        accessOrder.removeAll { $0.hasPrefix(prefix) }
    }

    func pruneOnMemoryWarning() {
        guard draftsByKey.count > Self.memoryWarningRetainedCount else { return }
        let retainedKeys = Array(accessOrder.suffix(Self.memoryWarningRetainedCount))
        let retainedSet = Set(retainedKeys)
        draftsByKey = draftsByKey.filter { retainedSet.contains($0.key) }
        accessOrder = retainedKeys.filter { draftsByKey[$0] != nil }
    }
}

// MARK: - Dirty-Row Terminal Delta Reducer (1:1 Parity with HarmonyOS `applyTerminalScreenDelta`)

enum OrbitTerminalDeltaReducer {
    struct ApplyResult {
        let screen: FfiTerminalScreen
        let revision: UInt64
        let updatedRowCount: Int
        let changed: Bool
        let fullRebuild: Bool
        let dirtyRowIndices: Set<Int>
    }

    static func apply(
        prev: FfiTerminalScreen?,
        prevRevision: UInt64,
        delta: FfiTerminalScreenDelta
    ) -> ApplyResult {
        let rowCount = Int(delta.rows)
        let dimsMatch: Bool = {
            guard let prev else { return false }
            return prev.cols == delta.cols
                && prev.rows == delta.rows
                && prev.rowsData.count == rowCount
        }()

        if delta.reset || !dimsMatch || prev == nil {
            var nextRows: [FfiTerminalRow] = []
            nextRows.reserveCapacity(rowCount)
            for r in 0..<rowCount {
                nextRows.append(FfiTerminalRow(rowIndex: UInt16(r), spans: []))
            }
            for ch in delta.changedRows {
                let idx = Int(ch.rowIndex)
                if idx >= 0 && idx < nextRows.count {
                    nextRows[idx] = ch
                }
            }
            let screen = FfiTerminalScreen(
                cols: delta.cols,
                rows: delta.rows,
                cursorRow: delta.cursorRow,
                cursorCol: delta.cursorCol,
                rowsData: nextRows,
                scrollbackLines: delta.scrollbackLines ?? []
            )
            return ApplyResult(
                screen: screen,
                revision: delta.revision,
                updatedRowCount: delta.changedRows.count,
                changed: true,
                fullRebuild: true,
                dirtyRowIndices: []
            )
        }

        guard let prev else {
            let screen = FfiTerminalScreen(
                cols: delta.cols,
                rows: delta.rows,
                cursorRow: delta.cursorRow,
                cursorCol: delta.cursorCol,
                rowsData: delta.changedRows,
                scrollbackLines: delta.scrollbackLines ?? []
            )
            return ApplyResult(
                screen: screen,
                revision: delta.revision,
                updatedRowCount: delta.changedRows.count,
                changed: true,
                fullRebuild: true,
                dirtyRowIndices: []
            )
        }

        if delta.changedRows.isEmpty {
            let cursorSame = prev.cursorRow == delta.cursorRow && prev.cursorCol == delta.cursorCol
            let scrollbackUnchanged = delta.scrollbackLines == nil || delta.scrollbackLines == prev.scrollbackLines
            if cursorSame && scrollbackUnchanged {
                return ApplyResult(
                    screen: prev,
                    revision: delta.revision == prevRevision ? prevRevision : delta.revision,
                    updatedRowCount: 0,
                    changed: false,
                    fullRebuild: false,
                    dirtyRowIndices: []
                )
            }
            let screen = FfiTerminalScreen(
                cols: delta.cols,
                rows: delta.rows,
                cursorRow: delta.cursorRow,
                cursorCol: delta.cursorCol,
                rowsData: prev.rowsData,
                scrollbackLines: delta.scrollbackLines ?? prev.scrollbackLines
            )
            return ApplyResult(
                screen: screen,
                revision: delta.revision,
                updatedRowCount: 0,
                changed: true,
                fullRebuild: false,
                dirtyRowIndices: []
            )
        }

        var patchedRows = prev.rowsData
        var dirtyIndices: Set<Int> = []
        dirtyIndices.reserveCapacity(delta.changedRows.count)
        var updated = 0
        for ch in delta.changedRows {
            let idx = Int(ch.rowIndex)
            if idx >= 0 && idx < patchedRows.count {
                patchedRows[idx] = ch
                dirtyIndices.insert(idx)
                updated += 1
            }
        }
        let screen = FfiTerminalScreen(
            cols: delta.cols,
            rows: delta.rows,
            cursorRow: delta.cursorRow,
            cursorCol: delta.cursorCol,
            rowsData: patchedRows,
            scrollbackLines: delta.scrollbackLines ?? prev.scrollbackLines
        )
        return ApplyResult(
            screen: screen,
            revision: delta.revision,
            updatedRowCount: updated,
            changed: true,
            fullRebuild: false,
            dirtyRowIndices: dirtyIndices
        )
    }
}

// MARK: - Monotonic Scrollback Sequence Identity (Prevents 8Hz LazyVStack Full Invalidation)

struct IndexedScrollbackLine: Identifiable, Equatable {
    let id: UInt64
    let text: String
}

@MainActor
final class PtyScrollbackSequenceTracker {
    private var nextSeqId: UInt64 = 1
    private var entriesByScopeKey: [String: [IndexedScrollbackLine]] = [:]

    func clearAll() {
        entriesByScopeKey.removeAll()
    }

    func clear(scopeKey: String) {
        entriesByScopeKey.removeValue(forKey: scopeKey)
    }

    func reconcile(scopeKey: String, lines: [String]) -> [IndexedScrollbackLine] {
        guard !lines.isEmpty else {
            entriesByScopeKey.removeValue(forKey: scopeKey)
            return []
        }
        guard let prev = entriesByScopeKey[scopeKey], !prev.isEmpty else {
            let fresh = allocateEntries(lines)
            entriesByScopeKey[scopeKey] = fresh
            return fresh
        }

        if prev.count == lines.count {
            var exact = true
            for i in 0..<lines.count where prev[i].text != lines[i] {
                exact = false
                break
            }
            if exact {
                return prev
            }
        }

        // Fast path 1: Pure append (prefix matches `prev` completely).
        if lines.count > prev.count {
            var prefixMatches = true
            for i in 0..<prev.count where prev[i].text != lines[i] {
                prefixMatches = false
                break
            }
            if prefixMatches {
                var updated = prev
                updated.reserveCapacity(lines.count)
                for i in prev.count..<lines.count {
                    updated.append(IndexedScrollbackLine(id: allocateId(), text: lines[i]))
                }
                entriesByScopeKey[scopeKey] = updated
                return updated
            }
        }

        // Fast path 2: Ring-buffer shift (old front evicted by `shift` lines, new lines appended at tail).
        let maxShift = min(prev.count, 128)
        let firstNew = lines[0]
        for shift in 1..<maxShift {
            guard prev[shift].text == firstNew else { continue }
            let overlapCount = min(prev.count - shift, lines.count)
            guard overlapCount > 0 else { continue }
            var overlapMatches = true
            for offset in 1..<overlapCount {
                if prev[shift + offset].text != lines[offset] {
                    overlapMatches = false
                    break
                }
            }
            if overlapMatches {
                var updated: [IndexedScrollbackLine] = []
                updated.reserveCapacity(lines.count)
                updated.append(contentsOf: prev[shift..<(shift + overlapCount)])
                if overlapCount < lines.count {
                    for i in overlapCount..<lines.count {
                        updated.append(IndexedScrollbackLine(id: allocateId(), text: lines[i]))
                    }
                }
                entriesByScopeKey[scopeKey] = updated
                return updated
            }
        }

        let fresh = allocateEntries(lines)
        entriesByScopeKey[scopeKey] = fresh
        return fresh
    }

    private func allocateId() -> UInt64 {
        let id = nextSeqId
        nextSeqId &+= 1
        return id
    }

    private func allocateEntries(_ lines: [String]) -> [IndexedScrollbackLine] {
        lines.map { IndexedScrollbackLine(id: allocateId(), text: $0) }
    }
}

// MARK: - Non-Publishing Runtime Cache & Adaptive Poll Coordinator (I22-01, I22-02)

/// Holds mutable per-sheet ANSI styling caches and adaptive poll wakeups without triggering
/// SwiftUI `objectWillChange` invalidations.
@MainActor
final class PtySessionRuntime: ObservableObject {
    let poll = PtyPollCoordinator()
    let ansiCache = TerminalAnsiCache()
    let scrollbackTracker = PtyScrollbackSequenceTracker()
}

@MainActor
final class PtyPollCoordinator {
    var latestSeenRevisionBySlot: [UInt8: UInt64] = [:]
    var pendingForceReset: Bool = false
    var shouldResetBackoff: Bool = false
    private var sleepTask: Task<Void, Never>?
    private var sleepToken: UInt64 = 0

    func wake(forceReset: Bool = false) {
        if forceReset {
            pendingForceReset = true
        }
        shouldResetBackoff = true
        sleepTask?.cancel()
        sleepTask = nil
    }

    func consumeForceReset() -> Bool {
        let value = pendingForceReset
        pendingForceReset = false
        return value
    }

    func consumeBackoffReset() -> Bool {
        let value = shouldResetBackoff
        shouldResetBackoff = false
        return value
    }

    func clearRevisions() {
        latestSeenRevisionBySlot.removeAll()
        pendingForceReset = false
    }

    func clearRevision(for slot: UInt8) {
        latestSeenRevisionBySlot.removeValue(forKey: slot)
    }

    func cancelPendingSleep() {
        sleepTask?.cancel()
        sleepTask = nil
    }

    func sleepInterruptibly(nanoseconds: UInt64) async {
        guard !Task.isCancelled else { return }
        sleepToken &+= 1
        let token = sleepToken
        let waiter = Task<Void, Never> {
            _ = try? await Task.sleep(nanoseconds: nanoseconds)
        }
        sleepTask = waiter
        await withTaskCancellationHandler {
            await waiter.value
        } onCancel: {
            waiter.cancel()
        }
        if sleepToken == token {
            sleepTask = nil
        }
    }
}

@MainActor
final class TerminalAnsiCache {
    private var colorByHex: [String: Color] = [:]
    private let maxColors = 512
    private let regularFont = OrbitTypography.code(.regular)
    private let boldFont = OrbitTypography.code(.semibold)

    private var fallbackGeneration: UInt64 = 0
    private var fallbackThemeKey: String = ""
    private var fallbackCursorRow: UInt16 = 0
    private var fallbackCursorCol: UInt16 = 0
    private var fallbackRows: [AttributedString] = []

    func clearFallback() {
        fallbackGeneration = 0
        fallbackThemeKey = ""
        fallbackRows.removeAll(keepingCapacity: false)
    }

    func color(forHex hex: String) -> Color {
        if let cached = colorByHex[hex] {
            return cached
        }
        if colorByHex.count >= maxColors {
            colorByHex.removeAll(keepingCapacity: true)
        }
        let parsed = Color(hex: hex)
        colorByHex[hex] = parsed
        return parsed
    }

    func renderedRows(
        forFallbackScreen screen: FfiTerminalScreen,
        generation: UInt64,
        themeKey: String,
        surfaceBg: Color,
        defaultFg: Color
    ) -> [AttributedString] {
        if fallbackGeneration == generation,
           fallbackThemeKey == themeKey,
           fallbackCursorRow == screen.cursorRow,
           fallbackCursorCol == screen.cursorCol,
           fallbackRows.count == screen.rowsData.count {
            return fallbackRows
        }
        fallbackGeneration = generation
        fallbackThemeKey = themeKey
        fallbackCursorRow = screen.cursorRow
        fallbackCursorCol = screen.cursorCol
        fallbackRows = screen.rowsData.map { row in
            renderRow(
                row: row,
                cursorRow: screen.cursorRow,
                cursorCol: screen.cursorCol,
                surfaceBg: surfaceBg,
                defaultFg: defaultFg
            )
        }
        return fallbackRows
    }

    func updateRenderedRows(
        existing: [AttributedString],
        existingCursorRow: UInt16?,
        existingCursorCol: UInt16?,
        existingThemeKey: String?,
        screen: FfiTerminalScreen,
        fullRebuild: Bool,
        dirtyRowIndices: Set<Int>,
        themeKey: String,
        surfaceBg: Color,
        defaultFg: Color
    ) -> [AttributedString] {
        let rowCount = screen.rowsData.count
        if fullRebuild || existing.count != rowCount || existingThemeKey != themeKey {
            return screen.rowsData.map { row in
                renderRow(
                    row: row,
                    cursorRow: screen.cursorRow,
                    cursorCol: screen.cursorCol,
                    surfaceBg: surfaceBg,
                    defaultFg: defaultFg
                )
            }
        }

        var next = existing
        var toRebuild = dirtyRowIndices
        if existingCursorRow != screen.cursorRow || existingCursorCol != screen.cursorCol {
            if let prevRow = existingCursorRow {
                toRebuild.insert(Int(prevRow))
            }
            toRebuild.insert(Int(screen.cursorRow))
        }
        for idx in toRebuild where idx >= 0 && idx < rowCount {
            next[idx] = renderRow(
                row: screen.rowsData[idx],
                cursorRow: screen.cursorRow,
                cursorCol: screen.cursorCol,
                surfaceBg: surfaceBg,
                defaultFg: defaultFg
            )
        }
        return next
    }

    /// Computes terminal display cell width (East Asian Wide / Fullwidth CJK and Emoji occupy 2 cells).
    static func terminalCellWidth(of character: Character) -> Int {
        var hasVisibleScalar = false
        for scalar in character.unicodeScalars {
            let v = scalar.value
            // Zero-width combining marks, variation selectors, and joiners
            if (v >= 0x0300 && v <= 0x036F)
                || (v >= 0x1AB0 && v <= 0x1AFF)
                || (v >= 0x1DC0 && v <= 0x1DFF)
                || (v >= 0x20D0 && v <= 0x20FF)
                || (v >= 0xFE00 && v <= 0xFE0F)
                || (v >= 0xFE20 && v <= 0xFE2F)
                || (v >= 0x200B && v <= 0x200F)
                || (v >= 0xE0100 && v <= 0xE01EF) {
                continue
            }
            hasVisibleScalar = true
            if OrbitVirtualCodeModel.isWideScalar(scalar)
                || scalar.properties.isEmojiPresentation
                || (v >= 0x2600 && v <= 0x27BF && scalar.properties.isEmoji) {
                return 2
            }
        }
        return hasVisibleScalar ? 1 : 0
    }

    private func renderRow(
        row: FfiTerminalRow,
        cursorRow: UInt16,
        cursorCol: UInt16,
        surfaceBg: Color,
        defaultFg: Color
    ) -> AttributedString {
        var out = AttributedString()
        var currentCol = 0
        let isCursorLine = (row.rowIndex == cursorRow)
        let targetCol = Int(cursorCol)

        for span in row.spans {
            var spanCells = 0
            var cursorCharIndex: String.Index? = nil

            var idx = span.text.startIndex
            while idx < span.text.endIndex {
                let ch = span.text[idx]
                let cellW = max(1, Self.terminalCellWidth(of: ch))
                if isCursorLine && !span.inverse && cursorCharIndex == nil {
                    let cellStart = currentCol + spanCells
                    if targetCol >= cellStart && targetCol < cellStart + cellW {
                        cursorCharIndex = idx
                    }
                }
                spanCells += cellW
                idx = span.text.index(after: idx)
            }

            if let matchIdx = cursorCharIndex {
                let nextIdx = span.text.index(after: matchIdx)
                let prefixText = String(span.text[..<matchIdx])
                let cursorChar = String(span.text[matchIdx..<nextIdx])
                let suffixText = String(span.text[nextIdx...])

                if !prefixText.isEmpty {
                    out.append(styledSpanFragment(
                        text: prefixText,
                        span: span,
                        forceInverse: false,
                        surfaceBg: surfaceBg,
                        defaultFg: defaultFg
                    ))
                }
                if !cursorChar.isEmpty {
                    out.append(styledSpanFragment(
                        text: cursorChar,
                        span: span,
                        forceInverse: true,
                        surfaceBg: surfaceBg,
                        defaultFg: defaultFg
                    ))
                }
                if !suffixText.isEmpty {
                    out.append(styledSpanFragment(
                        text: suffixText,
                        span: span,
                        forceInverse: false,
                        surfaceBg: surfaceBg,
                        defaultFg: defaultFg
                    ))
                }
            } else {
                out.append(styledSpanFragment(
                    text: span.text,
                    span: span,
                    forceInverse: false,
                    surfaceBg: surfaceBg,
                    defaultFg: defaultFg
                ))
            }

            currentCol += spanCells
        }

        if isCursorLine && targetCol >= currentCol {
            let padCount = max(0, targetCol - currentCol)
            if padCount > 0 {
                var pad = AttributedString(String(repeating: " ", count: padCount))
                pad.font = regularFont
                out.append(pad)
            }
            var cursorBlock = AttributedString(" ")
            cursorBlock.font = regularFont
            cursorBlock.backgroundColor = defaultFg
            cursorBlock.foregroundColor = surfaceBg
            out.append(cursorBlock)
        } else if out.characters.isEmpty {
            var space = AttributedString(" ")
            space.font = regularFont
            out.append(space)
        }

        return out
    }

    private func styledSpanFragment(
        text: String,
        span: FfiTerminalSpan,
        forceInverse: Bool,
        surfaceBg: Color,
        defaultFg: Color
    ) -> AttributedString {
        var part = AttributedString(text)
        part.font = span.bold ? boldFont : regularFont

        let rawFg = span.fgHex.isEmpty ? defaultFg : color(forHex: span.fgHex)
        let rawBg = span.bgHex.flatMap { $0.isEmpty ? nil : color(forHex: $0) }
        let inverted = span.inverse || forceInverse

        if inverted {
            part.foregroundColor = rawBg ?? surfaceBg
            part.backgroundColor = rawFg
        } else {
            part.foregroundColor = rawFg
            if let bg = rawBg {
                part.backgroundColor = bg
            }
        }

        if span.underline {
            part.underlineStyle = .single
        }

        return part
    }
}

struct TerminalRowView: View, Equatable {
    let attributed: AttributedString

    static func == (lhs: TerminalRowView, rhs: TerminalRowView) -> Bool {
        lhs.attributed == rhs.attributed
    }

    var body: some View {
        Text(attributed)
            .font(OrbitTypography.code(.regular))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PtyBottomOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct PtyScrollObserverModifier: ViewModifier {
    let viewportHeight: CGFloat
    @Binding var isScrolledUp: Bool
    @Binding var isUserScrollInteracting: Bool
    @Binding var isNearBottom: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollPhaseChange { _, newPhase in
                    let interacting = (newPhase == .interacting || newPhase == .decelerating)
                    isUserScrollInteracting = interacting
                    if interacting {
                        if !isNearBottom {
                            isScrolledUp = true
                        }
                    } else if isNearBottom {
                        isScrolledUp = false
                    }
                }
                .onScrollGeometryChange(for: Bool.self) { geo in
                    let distanceFromBottom = geo.contentSize.height + geo.contentInsets.bottom
                        - (geo.contentOffset.y + geo.containerSize.height)
                    return distanceFromBottom <= 32
                } action: { _, nearBottom in
                    if isNearBottom != nearBottom {
                        isNearBottom = nearBottom
                    }
                    if nearBottom {
                        if isScrolledUp {
                            isScrolledUp = false
                        }
                    } else if isUserScrollInteracting {
                        if !isScrolledUp {
                            isScrolledUp = true
                        }
                    }
                }
        } else {
            content
                .coordinateSpace(name: "orbit-pty-scroll")
                .onPreferenceChange(PtyBottomOffsetPreferenceKey.self) { bottomMaxY in
                    guard bottomMaxY.isFinite else { return }
                    let nearBottom = (bottomMaxY - viewportHeight) <= 32
                    if isNearBottom != nearBottom {
                        isNearBottom = nearBottom
                    }
                    if nearBottom {
                        if isScrolledUp && !isUserScrollInteracting {
                            isScrolledUp = false
                        }
                    } else if isUserScrollInteracting {
                        if !isScrolledUp {
                            isScrolledUp = true
                        }
                    }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            if value.translation.height > 8 {
                                isUserScrollInteracting = true
                                if !isNearBottom {
                                    isScrolledUp = true
                                }
                            } else if value.translation.height < -8 {
                                isUserScrollInteracting = false
                                if isNearBottom {
                                    isScrolledUp = false
                                }
                            }
                        }
                        .onEnded { value in
                            if value.translation.height > 8 && !isNearBottom {
                                isScrolledUp = true
                            } else if isNearBottom {
                                isScrolledUp = false
                            }
                            isUserScrollInteracting = false
                        }
                )
        }
    }
}
