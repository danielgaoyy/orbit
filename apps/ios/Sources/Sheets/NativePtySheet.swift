import Combine
import SwiftUI
import UIKit

// MARK: - PTY Input Mode & Per-Slot Draft Persistence (H-42)

private enum OrbitPtyInputMode: String, CaseIterable, Identifiable {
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
/// slot switches, and sheet dismiss/reopen cycles (H-42).
@MainActor
final class OrbitPtyDraftStore {
    static let shared = OrbitPtyDraftStore()
    private var draftsByKey: [String: String] = [:]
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

    func draft(hostId: String, slot: UInt8) -> String {
        guard !hostId.isEmpty else { return "" }
        return draftsByKey[key(hostId: hostId, slot: slot)] ?? ""
    }

    func setDraft(_ text: String, hostId: String, slot: UInt8) {
        guard !hostId.isEmpty else { return }
        let k = key(hostId: hostId, slot: slot)
        if text.isEmpty {
            draftsByKey.removeValue(forKey: k)
        } else {
            if draftsByKey.count >= 64 {
                draftsByKey.removeAll()
            }
            draftsByKey[k] = text
        }
    }

    func purgeHost(_ hostId: String) {
        guard !hostId.isEmpty else { return }
        let prefix = "\(hostId)::"
        draftsByKey = draftsByKey.filter { !$0.key.hasPrefix(prefix) }
    }

    func pruneOnMemoryWarning() {
        if draftsByKey.count > 8 {
            draftsByKey.removeAll()
        }
    }
}

// MARK: - Dirty-Row Terminal Delta Reducer (1:1 Parity with HarmonyOS `applyTerminalScreenDelta`)

private enum OrbitTerminalDeltaReducer {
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
            // Unreachable due to guard above, kept explicit to avoid force unwrap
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

// MARK: - Non-Publishing Runtime Cache & Adaptive Poll Coordinator (I22-01, I22-02)

/// Holds mutable per-sheet ANSI styling caches and adaptive poll wakeups without triggering
/// SwiftUI `objectWillChange` invalidations.
@MainActor
private final class PtySessionRuntime: ObservableObject {
    let poll = PtyPollCoordinator()
    let ansiCache = TerminalAnsiCache()
}

@MainActor
private final class PtyPollCoordinator {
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
private final class TerminalAnsiCache {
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

        for span in row.spans {
            let spanLen = span.text.count
            let cursorOffsetInSpan: Int? = {
                guard isCursorLine else { return nil }
                let c = Int(cursorCol)
                if c >= currentCol && c < currentCol + spanLen {
                    return c - currentCol
                }
                return nil
            }()

            if let cIdx = cursorOffsetInSpan, !span.inverse {
                let prefixText = String(span.text.prefix(cIdx))
                let restAfterPrefix = span.text.dropFirst(cIdx)
                let cursorChar = String(restAfterPrefix.prefix(1))
                let suffixText = String(restAfterPrefix.dropFirst(1))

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

            currentCol += spanLen
        }

        if isCursorLine && Int(cursorCol) >= currentCol {
            let padCount = max(0, Int(cursorCol) - currentCol)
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

private struct TerminalRowView: View, Equatable {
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

// MARK: - Multi-Slot Native PTY Sheet (H-42, H-35, H-47)

struct NativePtySheet: View {
    @ObservedObject var store: OrbitIosStore
    let targetHostId: String?
    let targetRootCwd: String?
    @ObservedObject private var terminalState: OrbitTerminalState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var runtime = PtySessionRuntime()

    /// 4 independent 1-based backend slots (`S1`..`S4`), matching `orbit-ffi-uniffi` `slot.clamp(1, 250)`.
    private static let availableSlots: [UInt8] = [1, 2, 3, 4]

    private struct SlotViewState {
        var attachedTerminalId: String? = nil
        var bindingGeneration: UInt64 = 0
        var screen: FfiTerminalScreen? = nil
        var renderedRows: [AttributedString] = []
        var renderedCursorRow: UInt16? = nil
        var renderedCursorCol: UInt16? = nil
        var renderedThemeKey: String? = nil
        var revision: UInt64 = 0
        var lastConsumedRevision: UInt64 = 0
        var inputMode: OrbitPtyInputMode = .raw
        var isCtrlArmed: Bool = false
        var isAltArmed: Bool = false
    }

    private struct HostTerminalAttachment: Equatable {
        let slot: UInt8
        let terminalId: String?
    }

    @State private var activeSlot: UInt8 = 1
    @State private var slotStates: [UInt8: SlotViewState] = [:]
    @State private var bindingSlots: Set<UInt8> = []
    @State private var pendingSpawn: (id: UUID, slot: UInt8, existingIds: Set<String>)?
    @State private var inputMode: OrbitPtyInputMode = .raw
    @State private var isRawKeyboardFocused = false
    @State private var commandBuffer = ""
    @State private var isCtrlArmed = false
    @State private var isAltArmed = false
    @State private var hasInitializedPty = false
    @State private var copiedSnapshot = false
    @State private var killConfirmTarget: (id: String, label: String)? = nil
    @State private var currentGridCols: UInt16 = 80
    @State private var currentGridRows: UInt16 = 24
    @State private var isScrolledUp = false
    @State private var isUserScrollInteracting = false
    @State private var isNearBottom = true
    @State private var activeScope: OrbitHostRequestScope? = nil
    @State private var renderTick: UInt64 = 0
    @State private var isInputFocused = false

    init(store: OrbitIosStore, targetHostId: String? = nil, targetRootCwd: String? = nil) {
        self.store = store
        self.targetHostId = targetHostId
        self.targetRootCwd = targetRootCwd
        self._terminalState = ObservedObject(wrappedValue: store.terminalState)
    }

    /// Semantic dark ANSI terminal surface that adapts to OLED dark mode while preserving
    /// legible contrast for VT100/ANSI foreground colors when the app chrome is in Light mode.
    private var terminalSurfaceBg: Color {
        palette.isDark ? palette.code : OrbitPalette.graphiteDark.code
    }

    private var terminalDefaultFg: Color {
        palette.isDark ? palette.fgPrimary : OrbitPalette.graphiteDark.fgPrimary
    }

    private var terminalThemeKey: String {
        "\(palette.isDark):\(palette == .oledPure)"
    }

    private var compactHostBadgeLabel: String? {
        guard store.hosts.count > 1, !currentHostId.isEmpty else { return nil }
        if let host = store.hosts.first(where: { $0.hostId == currentHostId }) {
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }
        return OrbitFormatters.compactHostLabel(hostId: currentHostId, displayName: "", in: store.hosts)
    }

    private var canQuoteToComposer: Bool {
        currentHostId == store.selectedHostId
    }

    private var currentHostId: String {
        if let targetHostId, !targetHostId.isEmpty { return targetHostId }
        return store.selectedHostId ?? ""
    }

    private var currentRootCwd: String {
        if let targetRootCwd, !targetRootCwd.isEmpty { return targetRootCwd }
        return currentHostId == store.selectedHostId ? store.activeCwd : "~"
    }

    private var matchesStoreTarget: Bool {
        currentHostId == store.selectedHostId
            && OrbitPathLogic.areCanonicalPathsEqual(currentRootCwd, store.activeCwd)
    }

    private func captureTargetScope() -> OrbitHostRequestScope? {
        store.captureHostScope(hostId: currentHostId.isEmpty ? nil : currentHostId)
    }

    private var terminals: [FfiTerminalSummary] {
        store.detail(forHostId: currentHostId)?.terminals ?? []
    }

    private var hostTerminalAttachment: HostTerminalAttachment? {
        guard let detail = store.detail(forHostId: currentHostId) else { return nil }
        return HostTerminalAttachment(slot: detail.activeTerminalSlot, terminalId: detail.activeTerminalId)
    }

    private var activeTerminalId: String? {
        attachedTerminalId(for: activeSlot)
    }

    private var repoTerminals: [FfiTerminalSummary] {
        guard targetRootCwd?.isEmpty == false else { return terminals }
        return terminals.filter { OrbitPathLogic.areCanonicalPathsEqual($0.cwd, currentRootCwd) }
    }

    private func terminalMatchesCurrentRepo(_ terminalId: String) -> Bool {
        targetRootCwd?.isEmpty != false || terminals.contains {
            $0.terminalId == terminalId && OrbitPathLogic.areCanonicalPathsEqual($0.cwd, currentRootCwd)
        }
    }

    private func attachedTerminalId(for slot: UInt8) -> String? {
        guard !bindingSlots.contains(slot), pendingSpawn?.slot != slot else { return nil }
        if let explicit = slotStates[slot]?.attachedTerminalId {
            return terminalMatchesCurrentRepo(explicit) ? explicit : nil
        }
        if targetRootCwd?.isEmpty == false, (slotStates[slot]?.bindingGeneration ?? 0) > 0 { return nil }
        if let attachment = hostTerminalAttachment, attachment.slot == slot,
           let hostActive = attachment.terminalId, terminalMatchesCurrentRepo(hostActive) {
            return hostActive
        }
        if targetRootCwd?.isEmpty != false && slot == 1 {
            return store.detail(forHostId: currentHostId)?.activeTerminalId ?? terminals.first?.terminalId
        }
        return nil
    }

    private func canAccessSlot(_ slot: UInt8) -> Bool {
        guard !bindingSlots.contains(slot), pendingSpawn?.slot != slot else { return false }
        guard targetRootCwd?.isEmpty == false else { return true }
        guard let terminalId = attachedTerminalId(for: slot) else { return false }
        if let attachment = hostTerminalAttachment, attachment.slot == slot {
            return attachment.terminalId == terminalId
        }
        return true
    }

    private var activeScreen: FfiTerminalScreen? {
        guard canAccessSlot(activeSlot) else { return nil }
        let terminalId = attachedTerminalId(for: activeSlot)
        if let state = slotStates[activeSlot], state.attachedTerminalId == terminalId,
           let slotScreen = state.screen {
            return slotScreen
        }
        guard activeSlot == 1, matchesStoreTarget, let terminalId,
              terminalState.terminalScreenHostId == currentHostId,
              terminalState.terminalScreenTerminalId == terminalId else { return nil }
        return terminalState.terminalScreen
    }

    private var activeScrollbackLines: [String] {
        guard canAccessSlot(activeSlot) else { return [] }
        if let screen = activeScreen, !screen.scrollbackLines.isEmpty {
            return screen.scrollbackLines
        }
        if activeSlot == 1, let terminalId = attachedTerminalId(for: 1) {
            let legacy = terminalState.scrollbackLines(for: terminalId, hostId: currentHostId)
            let screenCount = min(activeScreen?.rowsData.count ?? 0, legacy.count)
            let prefixCount = max(0, legacy.count - screenCount)
            if prefixCount > 0 {
                return Array(legacy.prefix(prefixCount))
            }
        }
        return []
    }

    private func formatPtyChipLabel(_ term: FfiTerminalSummary, index: Int) -> String {
        let cleanTitle = term.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let dirName = OrbitPathLogic.basename(term.cwd)
        if !cleanTitle.isEmpty && cleanTitle.lowercased() != "orbit pty" {
            return "#\(index + 1) · \(cleanTitle)"
        }
        return !dirName.isEmpty ? "#\(index + 1) · \(dirName)" : "PTY #\(index + 1)"
    }

    private func activeRenderedRows(for screen: FfiTerminalScreen) -> [AttributedString] {
        let terminalId = attachedTerminalId(for: activeSlot)
        if let state = slotStates[activeSlot],
           state.attachedTerminalId == terminalId,
           state.screen != nil,
           state.renderedThemeKey == terminalThemeKey,
           state.renderedRows.count == screen.rowsData.count {
            return state.renderedRows
        }
        return runtime.ansiCache.renderedRows(
            forFallbackScreen: screen,
            generation: terminalState.screenGeneration,
            themeKey: terminalThemeKey,
            surfaceBg: terminalSurfaceBg,
            defaultFg: terminalDefaultFg
        )
    }

    private func rebuildCachedRowsForTheme() {
        let themeKey = terminalThemeKey
        let surfaceBg = terminalSurfaceBg
        let defaultFg = terminalDefaultFg
        runtime.ansiCache.clearFallback()
        var updated = slotStates
        var changed = false
        for (slot, var state) in slotStates {
            guard let screen = state.screen, state.renderedThemeKey != themeKey else { continue }
            state.renderedRows = runtime.ansiCache.updateRenderedRows(
                existing: state.renderedRows,
                existingCursorRow: state.renderedCursorRow,
                existingCursorCol: state.renderedCursorCol,
                existingThemeKey: state.renderedThemeKey,
                screen: screen,
                fullRebuild: true,
                dirtyRowIndices: [],
                themeKey: themeKey,
                surfaceBg: surfaceBg,
                defaultFg: defaultFg
            )
            state.renderedCursorRow = screen.cursorRow
            state.renderedCursorCol = screen.cursorCol
            state.renderedThemeKey = themeKey
            updated[slot] = state
            changed = true
        }
        if changed {
            slotStates = updated
        }
    }

    var body: some View {
        GeometryReader { rootGeo in
            // Drive compact landscape strictly from verticalSizeClass so opening the software
            // keyboard in portrait never collapses tabs or drops Line-mode input (I22-03).
            let isCompactHeight = verticalSizeClass == .compact
            let isCompactWidth = rootGeo.size.width > 0 && rootGeo.size.width < 460
            let bottomLayout = isCompactHeight
                ? AnyLayout(HStackLayout(spacing: OrbitSpacing.xs))
                : AnyLayout(VStackLayout(spacing: 0))

            VStack(spacing: 0) {
                sheetHeader(isCompactHeight: isCompactHeight, isCompactWidth: isCompactWidth)
                if !isCompactHeight {
                    slotAndSessionTabsBar
                }
                OrbitHairline()
                terminalViewport
                OrbitHairline()
                bottomLayout {
                    developerAccessoryKeybar(compact: isCompactHeight)
                        .frame(maxWidth: .infinity)

                    if isCompactHeight {
                        OrbitHairline(axis: .vertical)
                            .frame(height: 24)
                    }

                    if inputMode == .raw {
                        rawModeBottomControl(isCompactHeight: isCompactHeight)
                    } else {
                        commandInputBar(isCompactHeight: isCompactHeight, availableWidth: rootGeo.size.width)
                    }
                }
                .padding(.horizontal, isCompactHeight ? OrbitSpacing.sm : 0)
                .background(palette.elevated)
            }
            .frame(width: max(1, rootGeo.size.width), height: max(1, rootGeo.size.height))
            .background(alignment: .bottom) {
                if inputMode == .raw {
                    RawPtyInputView(
                        isFirstResponder: $isRawKeyboardFocused,
                        isCtrlArmed: $isCtrlArmed,
                        isAltArmed: $isAltArmed,
                        isDark: palette.isDark,
                        onSendBytes: { bytes in
                            sendBytesToActiveSlot(bytes)
                        }
                    )
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                }
            }
        }
        .background(palette.canvas.ignoresSafeArea())
        .onAppear {
            activeScope = captureTargetScope()
            restoreSlotLocalState(for: activeSlot)
        }
        .onDisappear {
            saveSlotLocalState(for: activeSlot)
            runtime.poll.cancelPendingSleep()
            isRawKeyboardFocused = false
            isInputFocused = false
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                saveSlotLocalState(for: activeSlot)
                runtime.poll.cancelPendingSleep()
                isRawKeyboardFocused = false
            } else {
                runtime.poll.wake()
            }
        }
        .onChange(of: palette) {
            rebuildCachedRowsForTheme()
        }
        .onChange(of: store.hostSelectionEpoch) {
            // Strict cross-host reset (H-47)
            let outgoingHostId = activeScope?.hostId ?? ""
            saveSlotLocalState(for: activeSlot, hostId: outgoingHostId)
            activeScope = captureTargetScope()
            killConfirmTarget = nil
            slotStates.removeAll()
            bindingSlots.removeAll()
            pendingSpawn = nil
            runtime.poll.clearRevisions()
            runtime.ansiCache.clearFallback()
            activeSlot = 1
            isScrolledUp = false
            restoreSlotLocalState(for: activeSlot)
        }
        .onChange(of: terminalState.screenGeneration) {
            guard scenePhase == .active else { return }
            runtime.poll.wake()
        }
        .onChange(of: terminals) {
            attachNewlyCreatedTerminal()
        }
        .onChange(of: hostTerminalAttachment) { _, attachment in
            guard let attachment, !bindingSlots.contains(attachment.slot),
                  pendingSpawn?.slot != attachment.slot,
                  let state = slotStates[attachment.slot],
                  state.attachedTerminalId != attachment.terminalId else { return }
            resetSlotScreen(attachment.slot, terminalId: attachment.terminalId)
        }
        .task(id: "\(store.hostSelectionEpoch)::\(activeSlot)::\(scenePhase == .active)") {
            guard scenePhase == .active else { return }
            await runScopedDeltaPollLoop()
        }
        .task(id: pendingSpawn?.id) {
            guard let id = pendingSpawn?.id else { return }
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
            if pendingSpawn?.id == id { pendingSpawn = nil }
        }
        .confirmationDialog(
            OrbitL10n.tr("Kill this terminal session?"),
            isPresented: Binding(
                get: { killConfirmTarget != nil },
                set: { if !$0 { killConfirmTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = killConfirmTarget {
                Button(OrbitL10n.tr("Kill Terminal"), role: .destructive) {
                    let tid = target.id
                    killConfirmTarget = nil
                    OrbitHaptics.trigger(.warning)
                    killTerminalOnTargetHost(tid)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                killConfirmTarget = nil
            }
        } message: {
            if let target = killConfirmTarget {
                Text(OrbitL10n.fmt("Close \"%@\" and terminate its shell process?", target.label))
            }
        }
    }

    // MARK: - Header

    private func sheetHeader(isCompactHeight: Bool, isCompactWidth: Bool) -> some View {
        let collapseActions = isCompactWidth || isCompactHeight
        return HStack(spacing: OrbitSpacing.xs) {
            VStack(alignment: .leading, spacing: 1) {
                Text(OrbitL10n.tr("Terminal"))
                    .font(isCompactHeight ? OrbitTypography.subhead(.semibold) : OrbitTypography.title)
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                if let hostLabel = compactHostBadgeLabel {
                    Text(hostLabel)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(OrbitL10n.fmt("Host: %@", hostLabel))
                }
            }
            .frame(maxWidth: collapseActions ? 92 : 160, alignment: .leading)
            .fixedSize(horizontal: compactHostBadgeLabel == nil, vertical: false)

            if !collapseActions, let screen = activeScreen {
                Text("\(screen.cols)×\(screen.rows)")
                    .font(OrbitTypography.meta(.medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, OrbitSpacing.sm)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill)
                    .clipShape(Capsule())
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel(
                        OrbitL10n.fmt("%d columns by %d rows", Int(screen.cols), Int(screen.rows))
                    )
            }

            // Raw / Line toggle preserving pending line-mode draft (H-42)
            HStack(spacing: 2) {
                ForEach(OrbitPtyInputMode.allCases) { mode in
                    let selected = inputMode == mode
                    Button {
                        switchInputMode(to: mode)
                    } label: {
                        Text(mode.label)
                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? palette.fgPrimary : palette.fgMuted)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .frame(height: isCompactHeight ? 24 : 26)
                            .background(selected ? palette.elevated : Color.clear, in: Capsule())
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(mode.label)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 2)
            .background {
                Capsule()
                    .fill(palette.subtleFill)
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    .frame(height: isCompactHeight ? 28 : 30)
            }
            .fixedSize(horizontal: true, vertical: false)

            if isCompactHeight {
                inlineCompactSlotsAndTabsStrip
            } else {
                Spacer(minLength: OrbitSpacing.xs)
            }

            HStack(spacing: 0) {
                if collapseActions {
                    Menu {
                        Button {
                            if copyActiveSlotOutput() {
                                triggerCopiedIndicator()
                            }
                        } label: {
                            Label(
                                OrbitL10n.tr("Copy Terminal Output"),
                                systemImage: copiedSnapshot ? "checkmark" : "square.on.square"
                            )
                        }
                        if canQuoteToComposer {
                            Button {
                                if quoteActiveSlotOutputToComposer() {
                                    dismiss()
                                }
                            } label: {
                                Label(OrbitL10n.tr("Quote Terminal Output"), systemImage: "text.quote")
                            }
                        }
                        if let tid = activeTerminalId {
                            let activeLabel: String = {
                                if let idx = repoTerminals.firstIndex(where: { $0.terminalId == tid }) {
                                    return formatPtyChipLabel(repoTerminals[idx], index: idx)
                                }
                                return "S\(activeSlot)"
                            }()
                            Divider()
                            Button(role: .destructive) {
                                OrbitHaptics.trigger(.warning)
                                killConfirmTarget = (tid, activeLabel)
                            } label: {
                                Label(OrbitL10n.tr("Kill Active Terminal"), systemImage: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: copiedSnapshot ? "checkmark" : "ellipsis")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copiedSnapshot ? palette.direct : palette.fgSecondary)
                            .frame(width: 34, height: 34)
                            .orbitGlassSurface(
                                in: Circle(),
                                interactive: true,
                                fallbackFill: palette.subtleFill,
                                fallbackBorder: palette.hairline
                            )
                            .orbitSymbolReplaceTransition()
                            .orbitHitTarget()
                    }
                    .accessibilityLabel(OrbitL10n.tr("Terminal Actions"))
                } else {
                    Button {
                        if copyActiveSlotOutput() {
                            triggerCopiedIndicator()
                        }
                    } label: {
                        Image(systemName: copiedSnapshot ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copiedSnapshot ? palette.direct : palette.fgSecondary)
                            .orbitSymbolReplaceTransition()
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Copy Terminal Output"))

                    if canQuoteToComposer {
                        Button {
                            if quoteActiveSlotOutputToComposer() {
                                dismiss()
                            }
                        } label: {
                            Image(systemName: "text.quote")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.primary)
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Quote Terminal Output into Composer"))
                    }
                }

                Button {
                    spawnNewShellInActiveSlot()
                } label: {
                    Image(systemName: "plus")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 34, height: 34)
                        .orbitGlassSurface(
                            in: Circle(),
                            interactive: true,
                            fallbackFill: palette.subtleFill,
                            fallbackBorder: palette.hairline
                        )
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("New Terminal"))

                if !collapseActions, let tid = activeTerminalId {
                    let activeLabel: String = {
                        if let idx = repoTerminals.firstIndex(where: { $0.terminalId == tid }) {
                            return formatPtyChipLabel(repoTerminals[idx], index: idx)
                        }
                        return "S\(activeSlot)"
                    }()
                    Button {
                        OrbitHaptics.trigger(.warning)
                        killConfirmTarget = (tid, activeLabel)
                    } label: {
                        Image(systemName: "trash")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.danger)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Kill Active Terminal"))
                }

                Button {
                    dismiss()
                } label: {
                    Text(OrbitL10n.tr("Done"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .orbitGlassSurface(
                            in: Capsule(),
                            interactive: true,
                            fallbackFill: palette.elevated,
                            fallbackBorder: palette.hairline,
                            fallbackShadowOpacity: palette.isDark ? 0.16 : 0.05
                        )
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Close Terminal"))
            }
        }
        .padding(.top, isCompactHeight ? 2 : OrbitSpacing.sm)
        .padding(.horizontal, collapseActions ? OrbitSpacing.md : OrbitSpacing.lg)
        .frame(height: isCompactHeight ? OrbitSpacing.hitTarget : 50)
    }

    private func triggerCopiedIndicator() {
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copiedSnapshot = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copiedSnapshot = false
            }
        }
    }

    // MARK: - Multi-Slot Tabs (`S1..S4`) + Session Chips with Confirm-Before-Kill (H-42)

    private var inlineCompactSlotsAndTabsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: OrbitSpacing.xs) {
                ForEach(Self.availableSlots, id: \.self) { slot in
                    slotTabPill(slot: slot, compact: true)
                }
                ForEach(Array(repoTerminals.enumerated()), id: \.element.terminalId) { idx, term in
                    let isSelected = term.terminalId == activeTerminalId
                    let label = formatPtyChipLabel(term, index: idx)
                    Button {
                        attachTerminalToActiveSlot(term.terminalId)
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            Circle()
                                .fill(isSelected ? palette.direct : palette.fgMuted)
                                .frame(width: 5, height: 5)
                                .accessibilityHidden(true)
                            Text(label)
                                .font(OrbitTypography.code(isSelected ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, OrbitSpacing.sm)
                        .frame(height: 28)
                        .background(isSelected ? palette.elevated : palette.subtleFill, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(isSelected ? palette.primary.opacity(0.5) : palette.hairline, lineWidth: 0.5)
                        )
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .contextMenu {
                        Button(role: .destructive) {
                            OrbitHaptics.trigger(.warning)
                            killConfirmTarget = (term.terminalId, label)
                        } label: {
                            Label(OrbitL10n.tr("Kill Terminal"), systemImage: "trash")
                        }
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.xs)
        }
    }

    private var slotAndSessionTabsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: OrbitSpacing.xs) {
                // Multi-slot switcher (S1..S4)
                ForEach(Self.availableSlots, id: \.self) { slot in
                    slotTabPill(slot: slot, compact: false)
                }

                if !repoTerminals.isEmpty {
                    OrbitHairline(axis: .vertical)
                        .frame(height: 20)
                        .padding(.horizontal, 2)

                    ForEach(Array(repoTerminals.enumerated()), id: \.element.terminalId) { idx, term in
                        let isSelected = term.terminalId == activeTerminalId
                        let label = formatPtyChipLabel(term, index: idx)
                        HStack(spacing: 0) {
                            Button {
                                attachTerminalToActiveSlot(term.terminalId)
                            } label: {
                                HStack(spacing: OrbitSpacing.xs) {
                                    Circle()
                                        .fill(isSelected ? palette.direct : palette.fgMuted)
                                        .frame(width: 6, height: 6)
                                        .accessibilityHidden(true)
                                    Text(label)
                                        .font(OrbitTypography.code(isSelected ? .semibold : .regular))
                                        .monospacedDigit()
                                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                                        .lineLimit(1)
                                }
                                .padding(.leading, OrbitSpacing.md)
                                .padding(.trailing, OrbitSpacing.xs)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(label)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])

                            Button {
                                OrbitHaptics.trigger(.warning)
                                killConfirmTarget = (term.terminalId, label)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(OrbitTypography.iconMicro)
                                    .foregroundStyle(palette.fgMuted)
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.fmt("Kill %@", label))
                        }
                        .background {
                            Capsule()
                                .fill(isSelected ? palette.elevated : palette.subtleFill)
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            isSelected ? palette.primary.opacity(0.55) : palette.hairline,
                                            lineWidth: 0.5
                                        )
                                )
                                .frame(height: 34)
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                OrbitHaptics.trigger(.warning)
                                killConfirmTarget = (term.terminalId, label)
                            } label: {
                                Label(OrbitL10n.tr("Kill Terminal"), systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
        }
    }

    private func slotTabPill(slot: UInt8, compact: Bool) -> some View {
        let selected = activeSlot == slot
        let hasScreen = slotStates[slot]?.screen != nil
        return Button {
            selectSlot(slot)
        } label: {
            HStack(spacing: OrbitSpacing.xs) {
                if hasScreen {
                    Circle()
                        .fill(selected ? palette.onPrimary : palette.direct)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
                Text("S\(slot)")
                    .font(OrbitTypography.code(selected ? .semibold : .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
            .padding(.horizontal, compact ? OrbitSpacing.sm : 10)
            .frame(minWidth: compact ? 34 : 38, minHeight: compact ? 28 : 34)
            .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(selected ? Color.clear : palette.hairline, lineWidth: 0.5)
            )
            .frame(minWidth: compact ? 40 : OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Terminal slot %d", Int(slot)))
        .accessibilityValue(hasScreen ? OrbitL10n.tr("Active") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Single-Axis Vertical ANSI Viewport with Real Scrollback (H-42, H-35)

    private var terminalViewport: some View {
        GeometryReader { geo in
            let insetPad: CGFloat = OrbitSpacing.sm * 2
            let availW = max(120, geo.size.width - insetPad)
            let availH = max(80, geo.size.height - insetPad)

            ZStack(alignment: .bottomTrailing) {
                ScrollViewReader { proxy in
                    // Single-axis vertical ScrollView so top-edge downward drag hands off
                    // cleanly to UISheetPresentationController without gesture trapping (H-35).
                    ScrollView(.vertical, showsIndicators: true) {
                        let screen = activeScreen
                        let scrollback = activeScrollbackLines
                        LazyVStack(alignment: .leading, spacing: OrbitTypography.metaLineSpacing) {
                            if let screen, (!screen.rowsData.isEmpty || !scrollback.isEmpty) {
                                // 1. Real scrollback history lines prepended above active ANSI viewport (H-42)
                                ForEach(scrollback.indices, id: \.self) { sIdx in
                                    let line = scrollback[sIdx]
                                    Text(line.isEmpty ? " " : line)
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(terminalDefaultFg.opacity(0.84))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id("sb_\(sIdx)")
                                }

                                // 2. Cached pre-styled ANSI viewport rows keyed by row index (I22-02)
                                let rows = activeRenderedRows(for: screen)
                                ForEach(rows.indices, id: \.self) { rIdx in
                                    TerminalRowView(attributed: rows[rIdx]).equatable()
                                }

                                Color.clear
                                    .frame(height: 1)
                                    .id("pty-bottom")
                                    .background(
                                        GeometryReader { anchorGeo in
                                            Color.clear.preference(
                                                key: PtyBottomOffsetPreferenceKey.self,
                                                value: anchorGeo.frame(in: .named("orbit-pty-scroll")).maxY
                                            )
                                        }
                                    )
                            } else if repoTerminals.isEmpty {
                                terminalEmptyStateView
                                    .frame(maxWidth: .infinity, minHeight: max(120, availH * 0.7))
                            } else {
                                Text(
                                    OrbitL10n.fmt(
                                        "Connecting to slot S%d in %@…",
                                        Int(activeSlot),
                                        OrbitFormatters.compactPath(currentRootCwd)
                                    )
                                )
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(terminalDefaultFg.opacity(0.6))
                            }
                        }
                        .padding(OrbitSpacing.sm)
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .modifier(
                        PtyScrollObserverModifier(
                            viewportHeight: geo.size.height,
                            isScrolledUp: $isScrolledUp,
                            isUserScrollInteracting: $isUserScrollInteracting,
                            isNearBottom: $isNearBottom
                        )
                    )
                    .onChange(of: renderTick) {
                        if !isScrolledUp {
                            proxy.scrollTo("pty-bottom", anchor: .bottom)
                        }
                    }
                    .onAppear {
                        proxy.scrollTo("pty-bottom", anchor: .bottom)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isScrolledUp && activeScreen != nil {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                    isScrolledUp = false
                                    proxy.scrollTo("pty-bottom", anchor: .bottom)
                                }
                            } label: {
                                HStack(spacing: OrbitSpacing.xs) {
                                    Image(systemName: "arrow.down")
                                        .font(OrbitTypography.iconMicro)
                                    Text(OrbitL10n.tr("Bottom"))
                                        .font(OrbitTypography.meta(.semibold))
                                }
                                .foregroundStyle(palette.isDark ? palette.onPrimary : OrbitPalette.graphiteDark.onPrimary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .frame(height: 32)
                                .background(
                                    palette.isDark ? palette.primary : OrbitPalette.graphiteDark.primary,
                                    in: Capsule()
                                )
                                .shadow(color: Color.black.opacity(0.24), radius: 4, y: 2)
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Scroll to bottom"))
                            .padding(.trailing, OrbitSpacing.sm)
                            .padding(.bottom, OrbitSpacing.xs)
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        }
                    }
                    .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isScrolledUp)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .background(terminalSurfaceBg)
            .contentShape(Rectangle())
            .onTapGesture {
                if inputMode == .raw {
                    isRawKeyboardFocused = true
                } else {
                    isInputFocused = true
                }
            }
            .onAppear {
                let grid = computeGridSize(width: availW, height: availH)
                currentGridCols = grid.cols
                currentGridRows = grid.rows
                if !hasInitializedPty {
                    hasInitializedPty = true
                    if targetRootCwd?.isEmpty != false && matchesStoreTarget {
                        store.ensureTerminalReady(cols: grid.cols, rows: grid.rows)
                    } else {
                        if let terminalId = attachedTerminalId(for: activeSlot) ?? repoTerminals.first?.terminalId {
                            attachTerminalToActiveSlot(terminalId)
                        } else {
                            spawnNewShellInActiveSlot()
                        }
                    }
                } else {
                    resizeActiveSlot(cols: grid.cols, rows: grid.rows)
                }
            }
            .onChange(of: geo.size) { _, newSize in
                let w = max(120, newSize.width - insetPad)
                let h = max(80, newSize.height - insetPad)
                let grid = computeGridSize(width: w, height: h)
                guard grid.cols != currentGridCols || grid.rows != currentGridRows else { return }
                currentGridCols = grid.cols
                currentGridRows = grid.rows
                resizeActiveSlot(cols: grid.cols, rows: grid.rows)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var terminalEmptyStateView: some View {
        let descriptionText = OrbitL10n.fmt(
            "No active terminal session in %@. Tap + to start one.",
            OrbitFormatters.compactPath(currentRootCwd)
        )
        let actionButton = Button {
            spawnNewShellInActiveSlot()
        } label: {
            Text(OrbitL10n.tr("Start Shell"))
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(OrbitPalette.graphiteDark.onPrimary)
                .padding(.horizontal, OrbitSpacing.lg)
                .frame(height: 36)
                .background(OrbitPalette.graphiteDark.primary, in: Capsule())
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if #available(iOS 17.0, *) {
            ContentUnavailableView {
                Label(OrbitL10n.tr("No Active Terminal"), systemImage: "terminal")
                    .foregroundStyle(terminalDefaultFg)
            } description: {
                Text(descriptionText)
                    .foregroundStyle(terminalDefaultFg.opacity(0.72))
            } actions: {
                actionButton
            }
            .environment(\.colorScheme, .dark)
        } else {
            VStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "terminal")
                    .font(OrbitTypography.title)
                    .foregroundStyle(terminalDefaultFg.opacity(0.72))
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("No Active Terminal"))
                    .font(OrbitTypography.body(.semibold))
                    .foregroundStyle(terminalDefaultFg)
                Text(descriptionText)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(terminalDefaultFg.opacity(0.72))
                    .multilineTextAlignment(.center)
                actionButton
            }
            .padding(OrbitSpacing.lg)
        }
    }

    private func computeGridSize(width: CGFloat, height: CGFloat) -> (cols: UInt16, rows: UInt16) {
        let cell = OrbitTypography.terminalCellMetrics()
        let cols = UInt16(max(24, min(220, Int(floor(width / cell.width)))))
        let rows = UInt16(max(6, min(100, Int(floor(height / cell.height)))))
        return (cols, rows)
    }

    // MARK: - Developer Accessory Keybar

    private func developerAccessoryKeybar(compact: Bool) -> some View {
        HStack(spacing: 0) {
            if compact {
                HStack(spacing: 0) {
                    pinnedModifierKeys(compact: true)
                }
                OrbitHairline(axis: .vertical)
                    .frame(height: 22)
                    .padding(.horizontal, 2)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: compact ? 0 : 2) {
                    if !compact {
                        pinnedModifierKeys(compact: false)
                    }

                    accessoryKey("^C", accessibilityLabel: OrbitL10n.tr("Control C, interrupt"), compact: compact) {
                        sendRawKey("\u{0003}")
                    }
                    accessoryKey("^D", accessibilityLabel: OrbitL10n.tr("Control D, end of input"), compact: compact) {
                        sendRawKey("\u{0004}")
                    }
                    accessoryKey("^Z", accessibilityLabel: OrbitL10n.tr("Control Z, suspend"), compact: compact) {
                        sendRawKey("\u{001A}")
                    }
                    accessoryKey("^L", accessibilityLabel: OrbitL10n.tr("Control L, clear screen"), compact: compact) {
                        sendRawKey("\u{000C}")
                    }
                    accessoryKey("↑", accessibilityLabel: OrbitL10n.tr("Up arrow"), compact: compact) {
                        sendSpecialKey(.arrowUp)
                    }
                    accessoryKey("↓", accessibilityLabel: OrbitL10n.tr("Down arrow"), compact: compact) {
                        sendSpecialKey(.arrowDown)
                    }
                    accessoryKey("←", accessibilityLabel: OrbitL10n.tr("Left arrow"), compact: compact) {
                        sendSpecialKey(.arrowLeft)
                    }
                    accessoryKey("→", accessibilityLabel: OrbitL10n.tr("Right arrow"), compact: compact) {
                        sendSpecialKey(.arrowRight)
                    }
                    accessoryKey("|", accessibilityLabel: OrbitL10n.tr("Pipe"), compact: compact) {
                        insertOrSendSymbol("|")
                    }
                    accessoryKey("/", accessibilityLabel: OrbitL10n.tr("Slash"), compact: compact) {
                        insertOrSendSymbol("/")
                    }
                    accessoryKey("-", accessibilityLabel: OrbitL10n.tr("Hyphen"), compact: compact) {
                        insertOrSendSymbol("-")
                    }
                    accessoryKey("~", accessibilityLabel: OrbitL10n.tr("Tilde"), compact: compact) {
                        insertOrSendSymbol("~")
                    }
                }
                .padding(.horizontal, compact ? 2 : OrbitSpacing.sm)
                .padding(.vertical, compact ? 0 : 2)
            }
        }
        .background(compact ? Color.clear : palette.drawer)
    }

    @ViewBuilder
    private func pinnedModifierKeys(compact: Bool) -> some View {
        accessoryKey("ESC", accessibilityLabel: OrbitL10n.tr("Escape"), compact: compact) {
            sendSpecialKey(.escape)
        }
        accessoryKey("TAB", accessibilityLabel: OrbitL10n.tr("Tab"), compact: compact) {
            sendSpecialKey(.tab)
        }
        stickyModifierKey(
            "CTRL",
            accessibilityLabel: OrbitL10n.tr("Control modifier"),
            isArmed: isCtrlArmed,
            compact: compact
        ) {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                isCtrlArmed.toggle()
            }
        }
        stickyModifierKey(
            "ALT",
            accessibilityLabel: OrbitL10n.tr("Alt modifier"),
            isArmed: isAltArmed,
            compact: compact
        ) {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                isAltArmed.toggle()
            }
        }
    }

    private func accessoryKey(
        _ label: String,
        accessibilityLabel: String,
        compact: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(OrbitTypography.code(.semibold))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, compact ? 6 : OrbitSpacing.sm)
                .frame(minWidth: compact ? 34 : 38, minHeight: compact ? 30 : 34)
                .background(palette.elevated)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private func stickyModifierKey(
        _ label: String,
        accessibilityLabel: String,
        isArmed: Bool,
        compact: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(OrbitTypography.code(.semibold))
                .foregroundStyle(isArmed ? palette.onPrimary : palette.fgPrimary)
                .padding(.horizontal, compact ? 6 : OrbitSpacing.sm + 2)
                .frame(minWidth: compact ? 38 : 42, minHeight: compact ? 30 : 34)
                .background(isArmed ? palette.primary : palette.elevated)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isArmed ? palette.primary : palette.hairline, lineWidth: 0.5)
                )
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isArmed ? OrbitL10n.tr("Armed") : OrbitL10n.tr("Off"))
        .accessibilityAddTraits(isArmed ? .isSelected : [])
    }

    // MARK: - Raw Mode Status Bar & Line Mode Input Bar

    private var rawStatusText: String {
        if isCtrlArmed && isAltArmed {
            return OrbitL10n.tr("CTRL+ALT+…")
        }
        if isCtrlArmed {
            return OrbitL10n.tr("CTRL+…")
        }
        if isAltArmed {
            return OrbitL10n.tr("ALT+…")
        }
        return isRawKeyboardFocused
            ? OrbitL10n.tr("Raw keyboard active")
            : OrbitL10n.tr("Tap terminal to type")
    }

    private func commandFieldPlaceholder(compact: Bool) -> String {
        if isCtrlArmed && isAltArmed {
            return compact ? OrbitL10n.tr("CTRL+ALT+…") : OrbitL10n.tr("Press key for CTRL+ALT+…")
        }
        if isCtrlArmed {
            return compact ? OrbitL10n.tr("CTRL+…") : OrbitL10n.tr("Press key for CTRL+…")
        }
        if isAltArmed {
            return compact ? OrbitL10n.tr("ALT+…") : OrbitL10n.tr("Press key for ALT+…")
        }
        return compact ? OrbitL10n.tr("Command…") : OrbitL10n.tr("Send command or keys…")
    }

    @ViewBuilder
    private func rawModeBottomControl(isCompactHeight: Bool) -> some View {
        if isCompactHeight {
            Button {
                OrbitHaptics.trigger(.selection)
                isRawKeyboardFocused.toggle()
            } label: {
                Image(systemName: isRawKeyboardFocused ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: 36, height: 32)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isRawKeyboardFocused ? OrbitL10n.tr("Hide Keyboard") : OrbitL10n.tr("Show Keyboard"))
        } else {
            // Single combined button avoids duplicate VoiceOver focus stops (I22-11).
            Button {
                OrbitHaptics.trigger(.selection)
                isRawKeyboardFocused.toggle()
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    Circle()
                        .fill(isRawKeyboardFocused ? palette.direct : palette.fgMuted)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(rawStatusText)
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(
                            (isCtrlArmed || isAltArmed || isRawKeyboardFocused)
                                ? palette.fgPrimary
                                : palette.fgSecondary
                        )
                        .lineLimit(1)
                    Spacer(minLength: OrbitSpacing.xs)
                    Image(systemName: isRawKeyboardFocused ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 36, height: 34)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.xs)
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isRawKeyboardFocused ? OrbitL10n.tr("Hide Keyboard") : OrbitL10n.tr("Show Keyboard"))
            .accessibilityValue(rawStatusText)
            .background(palette.elevated)
        }
    }

    private func commandInputBar(isCompactHeight: Bool, availableWidth: CGFloat) -> some View {
        let compactWidth = min(260, max(150, availableWidth * 0.34))
        return HStack(spacing: OrbitSpacing.xs) {
            if !isCompactHeight {
                Text("$")
                    .font(OrbitTypography.code(.semibold))
                    .foregroundStyle(palette.primary)
                    .padding(.leading, OrbitSpacing.sm)
                    .accessibilityHidden(true)
            }

            commandField(placeholder: commandFieldPlaceholder(compact: isCompactHeight))
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: isCompactHeight ? 32 : 34)

            if !isCompactHeight {
                Button {
                    OrbitHaptics.trigger(.selection)
                    if !commandBuffer.isEmpty {
                        let next = String(commandBuffer.dropLast())
                        commandBuffer = next
                        persistLineDraftIfInLineMode(next)
                    } else {
                        sendKeysToActiveSlot("\u{007F}")
                    }
                } label: {
                    Image(systemName: "delete.left")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgSecondary)
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Backspace"))
            }

            Button {
                submitCommandLine()
            } label: {
                Image(systemName: "return")
                    .font(isCompactHeight ? OrbitTypography.iconMicro : OrbitTypography.iconSmall)
                    .foregroundStyle(palette.onPrimary)
                    .frame(width: isCompactHeight ? 30 : 34, height: isCompactHeight ? 30 : 34)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Enter"))
        }
        .padding(.leading, OrbitSpacing.sm)
        .padding(.trailing, isCompactHeight ? 0 : OrbitSpacing.sm)
        .padding(.vertical, isCompactHeight ? 0 : OrbitSpacing.xs)
        .background {
            if isCompactHeight {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.recessed)
                    .frame(height: 34)
            } else {
                palette.elevated
            }
        }
        .frame(width: isCompactHeight ? compactWidth : nil)
    }

    // MARK: - Multi-Slot Lifecycle, Raw/Line Draft Survival & Delta Sync (H-42, H-47)

    private func switchInputMode(to nextMode: OrbitPtyInputMode) {
        guard nextMode != inputMode else { return }
        OrbitHaptics.trigger(.selection)
        let hostId = currentHostId

        if nextMode == .raw {
            // Preserve pending line-mode draft before entering Raw mode (H-42)
            OrbitPtyDraftStore.shared.setDraft(commandBuffer, hostId: hostId, slot: activeSlot)
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                inputMode = .raw
            }
            isInputFocused = false
            isRawKeyboardFocused = true
        } else {
            // Restore preserved line-mode draft cleanly when returning to Line mode (H-42)
            let restored = OrbitPtyDraftStore.shared.draft(hostId: hostId, slot: activeSlot)
            commandBuffer = restored
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                inputMode = .line
            }
            isRawKeyboardFocused = false
            isInputFocused = true
        }
        saveSlotLocalState(for: activeSlot)
    }

    private func persistLineDraftIfInLineMode(_ text: String) {
        guard inputMode == .line, let hostId = activeScope?.hostId else { return }
        OrbitPtyDraftStore.shared.setDraft(text, hostId: hostId, slot: activeSlot)
    }

    private func saveSlotLocalState(for slot: UInt8, hostId: String? = nil) {
        var state = slotStates[slot] ?? SlotViewState()
        state.inputMode = inputMode
        state.isCtrlArmed = isCtrlArmed
        state.isAltArmed = isAltArmed
        slotStates[slot] = state
        if inputMode == .line {
            OrbitPtyDraftStore.shared.setDraft(commandBuffer, hostId: hostId ?? activeScope?.hostId ?? "", slot: slot)
        }
    }

    private func restoreSlotLocalState(for slot: UInt8) {
        let state = slotStates[slot] ?? SlotViewState()
        inputMode = state.inputMode
        isCtrlArmed = state.isCtrlArmed
        isAltArmed = state.isAltArmed
        let restored = (state.inputMode == .line)
            ? OrbitPtyDraftStore.shared.draft(hostId: currentHostId, slot: slot)
            : ""
        commandBuffer = restored
    }

    private func selectSlot(_ slot: UInt8) {
        guard slot != activeSlot else { return }
        OrbitHaptics.trigger(.selection)
        saveSlotLocalState(for: activeSlot)
        activeSlot = slot
        isScrolledUp = false
        restoreSlotLocalState(for: slot)
        resizeActiveSlot(cols: currentGridCols, rows: currentGridRows)
        runtime.poll.wake()
    }

    private func spawnNewShellInActiveSlot() {
        let slot = activeSlot
        guard !bindingSlots.contains(slot), pendingSpawn == nil, let scope = captureTargetScope() else { return }
        OrbitHaptics.trigger(.action)
        let cwd = currentRootCwd
        let cols = currentGridCols
        let rows = currentGridRows
        let spawnId = UUID()
        bindingSlots.insert(slot)
        pendingSpawn = (spawnId, slot, [])
        resetSlotScreen(slot, terminalId: nil)
        isScrolledUp = false
        Task {
            let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
                let existingIds = Set(core.hostDetail(hostId: hid)?.terminals.map(\.terminalId) ?? [])
                core.startTerminalSlot(hostId: hid, cwd: cwd, cols: cols, rows: rows, slot: slot)
                return existingIds
            }
            guard store.isScopeCurrent(scope) else { return }
            bindingSlots.remove(slot)
            guard pendingSpawn?.id == spawnId else { return }
            guard case let .success(existingIds) = outcome else {
                pendingSpawn = nil
                return
            }
            pendingSpawn = (spawnId, slot, existingIds)
            store.reloadHostDetail(scope.hostId)
            attachNewlyCreatedTerminal()
        }
    }

    private func attachNewlyCreatedTerminal() {
        guard let pendingSpawn, !bindingSlots.contains(pendingSpawn.slot) else { return }
        let candidates = repoTerminals.filter { !pendingSpawn.existingIds.contains($0.terminalId) }
        guard candidates.count == 1, let terminalId = candidates.first?.terminalId else { return }
        // Slot creation can preserve the host's active slot. Explicitly bind the
        // new terminal before allowing this slot to consume output.
        attachTerminal(terminalId, to: pendingSpawn.slot)
    }

    private func killTerminalOnTargetHost(_ terminalId: String) {
        guard let scope = captureTargetScope() else { return }
        for slot in Self.availableSlots where attachedTerminalId(for: slot) == terminalId {
            resetSlotScreen(slot, terminalId: nil)
        }
        if targetRootCwd?.isEmpty != false && scope.hostId == store.selectedHostId {
            store.killTerminal(terminalId)
            return
        }
        terminalState.clearScrollback(for: terminalId, hostId: scope.hostId)
        Task {
            _ = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
                core.killTerminal(hostId: hid, terminalId: terminalId)
            }
            guard store.isScopeCurrent(scope) else { return }
            store.reloadHostDetail(scope.hostId)
            runtime.poll.wake(forceReset: true)
        }
    }

    private func attachTerminalToActiveSlot(_ terminalId: String) {
        OrbitHaptics.trigger(.selection)
        attachTerminal(terminalId, to: activeSlot)
    }

    private func resetSlotScreen(_ slot: UInt8, terminalId: String?) {
        var state = slotStates[slot] ?? SlotViewState()
        state.attachedTerminalId = terminalId
        state.bindingGeneration &+= 1
        state.screen = nil
        state.renderedRows.removeAll(keepingCapacity: false)
        state.renderedCursorRow = nil
        state.renderedCursorCol = nil
        state.renderedThemeKey = nil
        state.revision = 0
        state.lastConsumedRevision = 0
        slotStates[slot] = state
        runtime.poll.clearRevision(for: slot)
    }

    private func attachTerminal(_ terminalId: String, to slot: UInt8) {
        guard !bindingSlots.contains(slot), terminalMatchesCurrentRepo(terminalId),
              let scope = captureTargetScope() else { return }
        bindingSlots.insert(slot)
        if pendingSpawn?.slot == slot { pendingSpawn = nil }
        resetSlotScreen(slot, terminalId: nil)
        let cols = currentGridCols
        let rows = currentGridRows
        Task {
            let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
                core.attachTerminal(hostId: hid, terminalId: terminalId, slot: slot)
                core.resizeTerminalSlot(hostId: hid, slot: slot, cols: cols, rows: rows)
            }
            guard store.isScopeCurrent(scope) else { return }
            bindingSlots.remove(slot)
            guard case .success = outcome else { return }
            resetSlotScreen(slot, terminalId: terminalId)
            store.reloadHostDetail(scope.hostId)
            if slot == activeSlot {
                isScrolledUp = false
                if matchesStoreTarget { store.dispatchPendingLaunchPtyCommand(in: slot) }
                runtime.poll.wake(forceReset: true)
            }
        }
    }

    private func resizeActiveSlot(cols: UInt16, rows: UInt16) {
        guard canAccessSlot(activeSlot), let scope = captureTargetScope() else { return }
        let slot = activeSlot
        let clampedCols = max(24, min(220, cols))
        let clampedRows = max(6, min(100, rows))
        Task {
            _ = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
                core.resizeTerminalSlot(hostId: hid, slot: slot, cols: clampedCols, rows: clampedRows)
            }
            guard store.isScopeCurrent(scope) else { return }
            runtime.poll.wake()
        }
    }

    private func runScopedDeltaPollLoop() async {
        guard scenePhase == .active else { return }
        var idleStreak = 0
        var isFirstTick = true

        while !Task.isCancelled && scenePhase == .active {
            let forceReset = runtime.poll.consumeForceReset()
            let burstWake = runtime.poll.consumeBackoffReset()
            let changed = await pollActiveSlotDelta(forceReset: forceReset)
            guard !Task.isCancelled && scenePhase == .active else { break }

            if changed || forceReset || isFirstTick || burstWake || runtime.poll.consumeBackoffReset() {
                idleStreak = 0
                isFirstTick = false
            } else {
                idleStreak = min(idleStreak + 1, 12)
            }

            if runtime.poll.pendingForceReset || runtime.poll.shouldResetBackoff {
                await runtime.poll.sleepInterruptibly(nanoseconds: 25_000_000)
                continue
            }

            let usesPushChannel = (activeSlot == 1 && matchesStoreTarget)
            let intervalNs: UInt64 = {
                switch idleStreak {
                case 0:     return 120_000_000
                case 1...2: return 180_000_000
                case 3...4: return 400_000_000
                case 5...6: return 800_000_000
                default:    return usesPushChannel ? 2_000_000_000 : 1_250_000_000
                }
            }()
            await runtime.poll.sleepInterruptibly(nanoseconds: intervalNs)
        }
    }

    @discardableResult
    private func pollActiveSlotDelta(forceReset: Bool) async -> Bool {
        let slot = activeSlot
        guard canAccessSlot(slot), let scope = captureTargetScope() else { return false }
        let terminalId = attachedTerminalId(for: slot)
        let existing = slotStates[slot] ?? SlotViewState()
        let needsReset = forceReset || existing.attachedTerminalId != terminalId
        let prevScreen = needsReset ? nil : existing.screen
        let trackedRevision = runtime.poll.latestSeenRevisionBySlot[slot] ?? 0
        var sinceRev: UInt64 = needsReset ? 0 : max(existing.revision, trackedRevision)
        if !forceReset && sinceRev > 0 && sinceRev < existing.lastConsumedRevision {
            sinceRev = 0
        }

        func isCurrentPoll() -> Bool {
            let state = slotStates[slot] ?? SlotViewState()
            return !Task.isCancelled && store.isScopeCurrent(scope) && activeSlot == slot && canAccessSlot(slot)
                && attachedTerminalId(for: slot) == terminalId
                && state.bindingGeneration == existing.bindingGeneration && state.revision == existing.revision
        }

        let outcome = await store.fetchTerminalScreenDelta(
            hostId: scope.hostId,
            slot: slot,
            sinceRevision: sinceRev
        )
        guard isCurrentPoll() else { return false }

        if case let .success(maybeDelta) = outcome, let delta = maybeDelta {
            let applied = OrbitTerminalDeltaReducer.apply(
                prev: sinceRev == 0 ? nil : prevScreen,
                prevRevision: sinceRev,
                delta: delta
            )
            runtime.poll.latestSeenRevisionBySlot[slot] = applied.revision

            let needsStateWrite = applied.changed
                || forceReset
                || sinceRev == 0
                || existing.attachedTerminalId != terminalId
                || existing.screen == nil
            guard needsStateWrite else {
                return false
            }

            let themeKey = terminalThemeKey
            var nextState = slotStates[slot] ?? SlotViewState()
            nextState.attachedTerminalId = terminalId
            nextState.screen = applied.screen
            nextState.renderedRows = runtime.ansiCache.updateRenderedRows(
                existing: nextState.renderedRows,
                existingCursorRow: nextState.renderedCursorRow,
                existingCursorCol: nextState.renderedCursorCol,
                existingThemeKey: nextState.renderedThemeKey,
                screen: applied.screen,
                fullRebuild: applied.fullRebuild || needsReset,
                dirtyRowIndices: applied.dirtyRowIndices,
                themeKey: themeKey,
                surfaceBg: terminalSurfaceBg,
                defaultFg: terminalDefaultFg
            )
            nextState.renderedCursorRow = applied.screen.cursorRow
            nextState.renderedCursorCol = applied.screen.cursorCol
            nextState.renderedThemeKey = themeKey
            nextState.revision = applied.revision
            nextState.lastConsumedRevision = (delta.reset || sinceRev == 0)
                ? applied.revision
                : max(nextState.lastConsumedRevision, applied.revision)
            slotStates[slot] = nextState
            renderTick &+= 1
            return true
        }

        // Fallback to full slot snapshot if delta returned nil
        if prevScreen == nil {
            let fallbackOutcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
                core.terminalScreenSlot(hostId: hid, slot: slot)
            }
            guard isCurrentPoll() else { return false }
            if case let .success(screen) = fallbackOutcome, let screen {
                let themeKey = terminalThemeKey
                var nextState = slotStates[slot] ?? SlotViewState()
                nextState.attachedTerminalId = terminalId
                nextState.screen = screen
                nextState.renderedRows = runtime.ansiCache.updateRenderedRows(
                    existing: [],
                    existingCursorRow: nil,
                    existingCursorCol: nil,
                    existingThemeKey: nil,
                    screen: screen,
                    fullRebuild: true,
                    dirtyRowIndices: [],
                    themeKey: themeKey,
                    surfaceBg: terminalSurfaceBg,
                    defaultFg: terminalDefaultFg
                )
                nextState.renderedCursorRow = screen.cursorRow
                nextState.renderedCursorCol = screen.cursorCol
                nextState.renderedThemeKey = themeKey
                nextState.revision = 0
                nextState.lastConsumedRevision = 0
                slotStates[slot] = nextState
                renderTick &+= 1
                return true
            }
        }
        return false
    }

    // MARK: - Input Routing (Per Active Slot)

    private func sendBytesToActiveSlot(_ bytes: Data) {
        guard !bytes.isEmpty, canAccessSlot(activeSlot), let scope = activeScope, store.isScopeCurrent(scope),
              let core = store.core else { return }
        let slot = activeSlot
        let poll = runtime.poll
        store.coreWriteQueue.async { [weak poll] in
            core.sendTerminalBytes(hostId: scope.hostId, slot: slot, bytes: bytes)
            Task { @MainActor [weak poll] in
                poll?.wake()
            }
        }
        if isScrolledUp {
            isScrolledUp = false
        }
    }

    private func sendKeysToActiveSlot(_ keys: String) {
        guard !keys.isEmpty, canAccessSlot(activeSlot), let scope = activeScope, store.isScopeCurrent(scope),
              let core = store.core else { return }
        let slot = activeSlot
        let poll = runtime.poll
        // Serialize on coreWriteQueue alongside sendTerminalBytes to preserve strict FIFO keystroke ordering (I22-07).
        store.coreWriteQueue.async { [weak poll] in
            core.sendTerminalKeysSlot(hostId: scope.hostId, slot: slot, keys: keys)
            Task { @MainActor [weak poll] in
                poll?.wake()
            }
        }
        if isScrolledUp {
            isScrolledUp = false
        }
    }

    private func commandField(placeholder: String) -> some View {
        OrbitPtyCommandField(
            text: commandBuffer,
            placeholder: placeholder,
            textColor: UIColor(palette.fgPrimary),
            isDark: palette.isDark,
            isFocused: $isInputFocused,
            onEdit: { text in
                commandBuffer = text
                persistLineDraftIfInLineMode(text)
            },
            onModifierEdit: handleLiveModifierIfArmed,
            onSubmit: submitCommandLine
        )
    }

    /// Returns the replacement after consuming the first typed character, or nil for a normal edit.
    private func handleLiveModifierIfArmed(_ replacement: String) -> String? {
        guard (isCtrlArmed || isAltArmed), let character = replacement.first else { return nil }
        let bytes = OrbitPtyInputLogic.encodeText(String(character), ctrl: isCtrlArmed, alt: isAltArmed)
        isCtrlArmed = false
        isAltArmed = false
        sendBytesToActiveSlot(bytes)
        OrbitHaptics.trigger(.selection)
        return String(replacement.dropFirst())
    }

    private func sendSpecialKey(_ key: OrbitPtySpecialKey) {
        OrbitHaptics.trigger(.selection)
        let useCtrl = isCtrlArmed
        let useAlt = isAltArmed
        if isCtrlArmed { isCtrlArmed = false }
        if isAltArmed { isAltArmed = false }
        let bytes = RawPtyInputView.encodeSpecialKey(key, ctrl: useCtrl, alt: useAlt)
        sendBytesToActiveSlot(bytes)
    }

    private func sendRawKey(_ seq: String) {
        OrbitHaptics.trigger(.selection)
        let useAlt = isAltArmed
        if isCtrlArmed { isCtrlArmed = false }
        if isAltArmed { isAltArmed = false }
        if useAlt && seq != "\u{001B}" {
            sendBytesToActiveSlot(Data(("\u{001B}" + seq).utf8))
        } else {
            sendBytesToActiveSlot(Data(seq.utf8))
        }
    }

    private func insertOrSendSymbol(_ sym: String) {
        OrbitHaptics.trigger(.selection)
        if inputMode == .line && isInputFocused && !isCtrlArmed && !isAltArmed {
            let next = commandBuffer + sym
            commandBuffer = next
            persistLineDraftIfInLineMode(next)
        } else {
            sendBytesToActiveSlot(OrbitPtyInputLogic.encodeText(sym, ctrl: isCtrlArmed, alt: isAltArmed))
            isCtrlArmed = false
            isAltArmed = false
        }
    }

    private func submitCommandLine() {
        guard canAccessSlot(activeSlot) else { return }
        OrbitHaptics.trigger(.selection)
        let line = commandBuffer
        commandBuffer = ""
        persistLineDraftIfInLineMode("")
        sendKeysToActiveSlot(line + "\r")
    }

    // MARK: - Copy / Quote Active Slot Output

    private func extractActiveSlotPlainText() -> String? {
        var lines = activeScrollbackLines
        let visible = (activeScreen?.rowsData ?? []).map { row in
            row.spans.map(\.text).joined()
                .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        lines.append(contentsOf: visible)
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    @discardableResult
    private func copyActiveSlotOutput() -> Bool {
        guard let text = extractActiveSlotPlainText(), !text.isEmpty else {
            OrbitHaptics.trigger(.warning)
            store.showToast(OrbitL10n.tr("Terminal output is empty"))
            return false
        }
        UIPasteboard.general.string = text
        OrbitHaptics.trigger(.selection)
        store.showToast(OrbitL10n.tr("Copied terminal output"))
        return true
    }

    @discardableResult
    private func quoteActiveSlotOutputToComposer() -> Bool {
        guard canQuoteToComposer else { return false }
        guard let text = extractActiveSlotPlainText(), !text.isEmpty else {
            OrbitHaptics.trigger(.warning)
            store.showToast(OrbitL10n.tr("Terminal output is empty"))
            return false
        }
        let nonEmpty = text
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let tail = Array(nonEmpty.suffix(35)).joined(separator: "\n")
        store.attachedContexts.removeAll { item in
            if case .terminalOutput = item { return true }
            return false
        }
        store.attachedContexts.append(.terminalOutput(label: "@terminal", content: tail))
        OrbitHaptics.trigger(.selection)
        store.showToast(OrbitL10n.tr("Attached @terminal to composer"))
        return true
    }
}

private struct PtyBottomOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct PtyScrollObserverModifier: ViewModifier {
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


// UITextField exposes the replacement and its UTF-16 range for edits at the caret or in a selection.
private struct OrbitPtyCommandField: UIViewRepresentable {
    let text: String
    let placeholder: String
    let textColor: UIColor
    var isDark: Bool = true
    @Binding var isFocused: Bool
    let onEdit: (String) -> Void
    let onModifierEdit: (String) -> String?
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        field.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .monospacedSystemFont(ofSize: 13, weight: .regular)
        )
        field.adjustsFontForContentSizeCategory = true
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.keyboardAppearance = isDark ? .dark : .light
        field.returnKeyType = .go
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        field.placeholder = placeholder
        field.accessibilityLabel = placeholder
        field.textColor = textColor
        let targetAppearance: UIKeyboardAppearance = isDark ? .dark : .light
        if field.keyboardAppearance != targetAppearance {
            field.keyboardAppearance = targetAppearance
            if field.isFirstResponder {
                field.reloadInputViews()
            }
        }
        if field.isFirstResponder != isFocused {
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak field, weak coordinator] in
                guard let field, field.window != nil, let coordinator else { return }
                if coordinator.parent.isFocused {
                    field.becomeFirstResponder()
                } else {
                    field.resignFirstResponder()
                }
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: OrbitPtyCommandField

        init(parent: OrbitPtyCommandField) {
            self.parent = parent
        }

        @objc func textChanged(_ field: UITextField) {
            parent.onEdit(field.text ?? "")
        }

        func textField(
            _ field: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString replacement: String
        ) -> Bool {
            let text = field.text ?? ""
            guard field.markedTextRange == nil,
                  let editRange = Range(range, in: text),
                  let remainder = parent.onModifierEdit(replacement) else { return true }
            if !remainder.isEmpty {
                let updated = text.replacingCharacters(in: editRange, with: remainder)
                field.text = updated
                if let caret = field.position(from: field.beginningOfDocument, offset: range.location + remainder.utf16.count) {
                    field.selectedTextRange = field.textRange(from: caret, to: caret)
                }
                parent.onEdit(updated)
            }
            return false
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            parent.isFocused = true
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            parent.isFocused = false
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onSubmit()
            return false
        }
    }
}
