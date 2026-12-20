import SwiftUI
import UIKit

// MARK: - Multi-Slot Lifecycle, Raw/Line Draft Survival, Delta Sync & Input Routing (H-42, H-47)

extension NativePtySheet {
    func switchInputMode(to nextMode: OrbitPtyInputMode) {
        guard nextMode != inputMode else { return }
        OrbitHaptics.trigger(.selection)
        let hostId = currentHostId

        if nextMode == .raw {
            // Preserve pending line-mode draft before entering Raw mode (H-42)
            OrbitPtyDraftStore.shared.setDraft(commandBuffer, hostId: hostId, slot: activeSlot)
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                inputMode = .raw
            }
            isInputFocused = false
            isRawKeyboardFocused = true
        } else {
            // Restore preserved line-mode draft cleanly when returning to Line mode (H-42)
            let restored = OrbitPtyDraftStore.shared.draft(hostId: hostId, slot: activeSlot)
            commandBuffer = restored
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                inputMode = .line
            }
            isRawKeyboardFocused = false
            isInputFocused = true
        }
        saveSlotLocalState(for: activeSlot)
    }

    func persistLineDraftIfInLineMode(_ text: String) {
        guard inputMode == .line, let hostId = activeScope?.hostId else { return }
        OrbitPtyDraftStore.shared.setDraft(text, hostId: hostId, slot: activeSlot)
    }

    func saveSlotLocalState(for slot: UInt8, hostId: String? = nil) {
        var state = slotStates[slot] ?? SlotViewState()
        state.inputMode = inputMode
        state.isCtrlArmed = isCtrlArmed
        state.isAltArmed = isAltArmed
        slotStates[slot] = state
        if inputMode == .line {
            OrbitPtyDraftStore.shared.setDraft(commandBuffer, hostId: hostId ?? activeScope?.hostId ?? "", slot: slot)
        }
    }

    func restoreSlotLocalState(for slot: UInt8) {
        let state = slotStates[slot] ?? SlotViewState()
        inputMode = state.inputMode
        isCtrlArmed = state.isCtrlArmed
        isAltArmed = state.isAltArmed
        let restored = (state.inputMode == .line)
            ? OrbitPtyDraftStore.shared.draft(hostId: currentHostId, slot: slot)
            : ""
        commandBuffer = restored
    }

    func selectSlot(_ slot: UInt8) {
        guard slot != activeSlot else { return }
        OrbitHaptics.trigger(.selection)
        saveSlotLocalState(for: activeSlot)
        activeSlot = slot
        isScrolledUp = false
        restoreSlotLocalState(for: slot)
        resizeActiveSlot(cols: currentGridCols, rows: currentGridRows)
        runtime.poll.wake()
    }

    func initializeOrReattachActiveHostTerminal(cols: UInt16, rows: UInt16) {
        if targetRootCwd?.isEmpty != false && matchesStoreTarget {
            store.ensureTerminalReady(cols: cols, rows: rows)
            resizeActiveSlot(cols: cols, rows: rows)
        } else if let terminalId = attachedTerminalId(for: activeSlot) ?? repoTerminals.first?.terminalId {
            attachTerminalToActiveSlot(terminalId)
        } else {
            spawnNewShellInActiveSlot()
        }
        runtime.poll.wake(forceReset: true)
    }

    func spawnNewShellInActiveSlot() {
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

    func attachNewlyCreatedTerminal() {
        guard let pendingSpawn, !bindingSlots.contains(pendingSpawn.slot) else { return }
        let candidates = repoTerminals.filter { !pendingSpawn.existingIds.contains($0.terminalId) }
        guard !candidates.isEmpty, let terminalId = candidates.last?.terminalId else { return }
        // Slot creation can preserve the host's active slot. Explicitly bind the
        // newest terminal before allowing this slot to consume output.
        attachTerminal(terminalId, to: pendingSpawn.slot)
    }

    func killTerminalOnTargetHost(_ terminalId: String) {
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

    func attachTerminalToActiveSlot(_ terminalId: String) {
        OrbitHaptics.trigger(.selection)
        attachTerminal(terminalId, to: activeSlot)
    }

    func resetSlotScreen(_ slot: UInt8, terminalId: String?) {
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
        runtime.scrollbackTracker.clear(scopeKey: scrollbackScopeKey(for: slot))
    }

    func attachTerminal(_ terminalId: String, to slot: UInt8) {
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

    func resizeActiveSlot(cols: UInt16, rows: UInt16) {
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

    func runScopedDeltaPollLoop() async {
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
    func pollActiveSlotDelta(forceReset: Bool) async -> Bool {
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

    func sendBytesToActiveSlot(_ bytes: Data) {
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

    func sendKeysToActiveSlot(_ keys: String) {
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
    func copyActiveSlotOutput() -> Bool {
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
    func quoteActiveSlotOutputToComposer() -> Bool {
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
