import Combine
import SwiftUI
import UIKit

// MARK: - Multi-Slot Native PTY Sheet (H-42, H-35, H-47)

struct NativePtySheet: View {
    @ObservedObject var store: OrbitIosStore
    let targetHostId: String?
    let targetRootCwd: String?
    @ObservedObject var terminalState: OrbitTerminalState
    @Environment(\.dismiss) var dismiss
    @Environment(\.orbitPalette) var palette
    @Environment(\.verticalSizeClass) var verticalSizeClass
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @StateObject var runtime = PtySessionRuntime()

    /// 4 independent 1-based backend slots (`S1`..`S4`), matching `orbit-ffi-uniffi` `slot.clamp(1, 250)`.
    static let availableSlots: [UInt8] = [1, 2, 3, 4]

    struct SlotViewState {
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

    struct HostTerminalAttachment: Equatable {
        let slot: UInt8
        let terminalId: String?
    }

    @State var activeSlot: UInt8 = 1
    @State var slotStates: [UInt8: SlotViewState] = [:]
    @State var bindingSlots: Set<UInt8> = []
    @State var pendingSpawn: (id: UUID, slot: UInt8, existingIds: Set<String>)?
    @State var inputMode: OrbitPtyInputMode = .raw
    @State var isRawKeyboardFocused = false
    @State var commandBuffer = ""
    @State var isCtrlArmed = false
    @State var isAltArmed = false
    @State var hasInitializedPty = false
    @State var copiedSnapshot = false
    @State var killConfirmTarget: (id: String, label: String)? = nil
    @State var currentGridCols: UInt16 = 80
    @State var currentGridRows: UInt16 = 24
    @State var isScrolledUp = false
    @State var isUserScrollInteracting = false
    @State var isNearBottom = true
    @State var activeScope: OrbitHostRequestScope? = nil
    @State var renderTick: UInt64 = 0
    @State var isInputFocused = false
    @State var scrollCoalesceTask: Task<Void, Never>? = nil

    init(store: OrbitIosStore, targetHostId: String? = nil, targetRootCwd: String? = nil) {
        self.store = store
        self.targetHostId = targetHostId
        self.targetRootCwd = targetRootCwd
        self._terminalState = ObservedObject(wrappedValue: store.terminalState)
    }

    /// Semantic dark ANSI terminal surface that adapts to OLED dark mode while preserving
    /// legible contrast for VT100/ANSI foreground colors when the app chrome is in Light mode.
    var terminalSurfaceBg: Color {
        palette.isDark ? palette.code : OrbitPalette.graphiteDark.code
    }

    var terminalDefaultFg: Color {
        palette.isDark ? palette.fgPrimary : OrbitPalette.graphiteDark.fgPrimary
    }

    var terminalThemeKey: String {
        "\(palette.isDark):\(palette == .oledPure)"
    }

    var compactHostBadgeLabel: String? {
        guard store.hosts.count > 1, !currentHostId.isEmpty else { return nil }
        if let host = store.hosts.first(where: { $0.hostId == currentHostId }) {
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }
        return OrbitFormatters.compactHostLabel(hostId: currentHostId, displayName: "", in: store.hosts)
    }

    var canQuoteToComposer: Bool {
        currentHostId == store.selectedHostId
    }

    var currentHostId: String {
        if let targetHostId, !targetHostId.isEmpty { return targetHostId }
        return store.selectedHostId ?? ""
    }

    var currentRootCwd: String {
        if let targetRootCwd, !targetRootCwd.isEmpty { return targetRootCwd }
        return currentHostId == store.selectedHostId ? store.activeCwd : "~"
    }

    var matchesStoreTarget: Bool {
        currentHostId == store.selectedHostId
            && OrbitPathLogic.areCanonicalPathsEqual(currentRootCwd, store.activeCwd)
    }

    func captureTargetScope() -> OrbitHostRequestScope? {
        store.captureHostScope(hostId: currentHostId.isEmpty ? nil : currentHostId)
    }

    var terminals: [FfiTerminalSummary] {
        store.detail(forHostId: currentHostId)?.terminals ?? []
    }

    var hostTerminalAttachment: HostTerminalAttachment? {
        guard let detail = store.detail(forHostId: currentHostId) else { return nil }
        return HostTerminalAttachment(slot: detail.activeTerminalSlot, terminalId: detail.activeTerminalId)
    }

    var activeTerminalId: String? {
        attachedTerminalId(for: activeSlot)
    }

    var repoTerminals: [FfiTerminalSummary] {
        guard targetRootCwd?.isEmpty == false else { return terminals }
        return terminals.filter { OrbitPathLogic.areCanonicalPathsEqual($0.cwd, currentRootCwd) }
    }

    func terminalMatchesCurrentRepo(_ terminalId: String) -> Bool {
        targetRootCwd?.isEmpty != false || terminals.contains {
            $0.terminalId == terminalId && OrbitPathLogic.areCanonicalPathsEqual($0.cwd, currentRootCwd)
        }
    }

    func attachedTerminalId(for slot: UInt8) -> String? {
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

    func canAccessSlot(_ slot: UInt8) -> Bool {
        guard !bindingSlots.contains(slot), pendingSpawn?.slot != slot else { return false }
        guard targetRootCwd?.isEmpty == false else { return true }
        guard let terminalId = attachedTerminalId(for: slot) else { return false }
        if let attachment = hostTerminalAttachment, attachment.slot == slot {
            return attachment.terminalId == terminalId
        }
        return true
    }

    var activeScreen: FfiTerminalScreen? {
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

    var activeScrollbackLines: [String] {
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

    func scrollbackScopeKey(for slot: UInt8) -> String {
        "\(currentHostId)::\(slot)::\(attachedTerminalId(for: slot) ?? "")"
    }

    private func formatPtyChipLabel(_ term: FfiTerminalSummary, index: Int) -> String {
        let cleanTitle = term.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let dirName = OrbitPathLogic.basename(term.cwd)
        if !cleanTitle.isEmpty && cleanTitle.lowercased() != "orbit pty" {
            return "#\(index + 1) · \(cleanTitle)"
        }
        return !dirName.isEmpty ? "#\(index + 1) · \(dirName)" : "PTY #\(index + 1)"
    }

    func activeRenderedRows(for screen: FfiTerminalScreen) -> [AttributedString] {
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
            scrollCoalesceTask?.cancel()
            scrollCoalesceTask = nil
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
            guard targetHostId == nil else { return }
            // Strict cross-host reset (H-47) + shell re-initialization
            let outgoingHostId = activeScope?.hostId ?? ""
            saveSlotLocalState(for: activeSlot, hostId: outgoingHostId)
            activeScope = captureTargetScope()
            killConfirmTarget = nil
            slotStates.removeAll()
            bindingSlots.removeAll()
            pendingSpawn = nil
            runtime.poll.clearRevisions()
            runtime.ansiCache.clearFallback()
            runtime.scrollbackTracker.clearAll()
            activeSlot = 1
            isScrolledUp = false
            restoreSlotLocalState(for: activeSlot)
            initializeOrReattachActiveHostTerminal(cols: currentGridCols, rows: currentGridRows)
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
        .task(id: "\(currentHostId)::\(store.hostSelectionEpoch)::\(activeSlot)::\(scenePhase == .active)") {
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
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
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
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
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
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Terminal slot %d", Int(slot)))
        .accessibilityValue(hasScreen ? OrbitL10n.tr("Active") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
