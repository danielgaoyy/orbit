import Foundation
import UIKit

// MARK: - Native PTY Terminal

extension OrbitIosStore {

    public func openTerminal(inCwd cwd: String? = nil, hostId: String? = nil) {
        let targetHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (targetHost?.isEmpty == false) ? targetHost : selectedHostId
        guard let hid = resolvedHost else {
            presentSheetSafely(.qrPair)
            return
        }
        let switchedHost = hid != selectedHostId
        if switchedHost {
            switchSelectedHostAtomicallyForNavigation(hid, targetCwd: cwd)
        }
        isDrawerOpen = false
        if let cwd = cwd, !cwd.isEmpty {
            let changedCwd = switchedHost || !OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd)
            updateActiveWorkspaceCwd(cwd)
            if changedCwd {
                terminalState.setTerminalScreen(nil)
            }
        }
        hapticLight()
        presentSheetSafely(.pty(hostId: hid, rootCwd: activeCwd == "~" ? nil : activeCwd))
    }

    public func ensureTerminalReady(cols: UInt16, rows: UInt16) {
        guard let hid = selectedHostId, let core else { return }
        lastTerminalDimensions = (cols, rows)
        let targetCwd = activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = selectedHostDetail
        coreWriteQueue.async { [weak self] in
            if let detail = detail, !detail.terminals.isEmpty {
                let matchedTid: String? = {
                    if !targetCwd.isEmpty && targetCwd != "~" {
                        if let activeTid = detail.activeTerminalId,
                           let activeTerm = detail.terminals.first(where: { $0.terminalId == activeTid }),
                           OrbitPathLogic.areCanonicalPathsEqual(activeTerm.cwd, targetCwd) {
                            return activeTid
                        }
                        return detail.terminals.first(where: {
                            OrbitPathLogic.areCanonicalPathsEqual($0.cwd, targetCwd)
                        })?.terminalId
                    } else {
                        return detail.activeTerminalId ?? detail.terminals.first?.terminalId
                    }
                }()
                if let tid = matchedTid {
                    core.attachTerminal(hostId: hid, terminalId: tid, slot: 1)
                    core.resizeTerminal(hostId: hid, cols: cols, rows: rows)
                } else {
                    core.startTerminal(hostId: hid, cwd: targetCwd.isEmpty ? "~" : targetCwd, cols: cols, rows: rows)
                }
            } else {
                core.startTerminal(hostId: hid, cwd: targetCwd.isEmpty ? "~" : targetCwd, cols: cols, rows: rows)
            }
            guard let tid = core.hostDetail(hostId: hid)?.activeTerminalId else { return }
            let screen = core.terminalScreen(hostId: hid)
            let scrollback = core.terminalScrollback(hostId: hid)
            Task { @MainActor [weak self] in
                guard let self, self.core === core, self.selectedHostId == hid else { return }
                self.terminalState.setTerminalScreen(screen, terminalId: tid, hostId: hid, coreScrollback: scrollback)
            }
        }

        dispatchPendingLaunchPtyCommand()
    }

    func dispatchPendingLaunchPtyCommand(in slot: UInt8? = nil) {
        #if DEBUG
        if let cmd = pendingLaunchPtyCommand, !ptyLaunchCmdDispatched, let core {
            ptyLaunchCmdDispatched = true
            if let slot {
                sendTerminalBytes(Data((cmd + "\n").utf8), slot: slot)
                pendingLaunchPtyCommand = nil
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard let self, self.core === core else { return }
                if let hid = self.selectedHostId {
                    self.reloadHostDetail(hid)
                    if let detail = self.selectedHostDetail,
                       let targetTid = detail.activeTerminalId ?? detail.terminals.first?.terminalId {
                        self.coreWriteQueue.async {
                            core.attachTerminal(hostId: hid, terminalId: targetTid, slot: 1)
                        }
                    }
                }
                if (self.selectedHostDetail?.terminals.isEmpty ?? true) && self.terminalScreen == nil {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard self.core === core else { return }
                    if let hid = self.selectedHostId {
                        self.reloadHostDetail(hid)
                        if let detail = self.selectedHostDetail,
                           let targetTid = detail.activeTerminalId ?? detail.terminals.first?.terminalId {
                            self.coreWriteQueue.async {
                                core.attachTerminal(hostId: hid, terminalId: targetTid, slot: 1)
                            }
                        }
                    }
                }
                self.sendTerminalKeys(cmd + "\n")
                self.pendingLaunchPtyCommand = nil
            }
        }
        #endif
    }

    public func startNewTerminal() {
        guard let hid = selectedHostId, let core else { return }
        let dims = lastTerminalDimensions
        let cwd = activeCwd
        coreWriteQueue.async { [weak self] in
            core.startTerminal(hostId: hid, cwd: cwd, cols: dims.cols, rows: dims.rows)
            let tid = core.hostDetail(hostId: hid)?.activeTerminalId
            let nextScreen = tid == nil ? nil : core.terminalScreen(hostId: hid)
            let scrollback = tid == nil ? [] : core.terminalScrollback(hostId: hid)
            Task { @MainActor [weak self] in
                guard let self, self.core === core, self.selectedHostId == hid else { return }
                self.reloadHostDetail(hid)
                self.terminalState.setTerminalScreen(nextScreen, terminalId: tid, hostId: hid, coreScrollback: scrollback)
            }
        }
        hapticLight()
    }

    public func attachTerminal(_ terminalId: String) {
        guard let hid = selectedHostId, let core else { return }
        let dims = lastTerminalDimensions
        coreWriteQueue.async { [weak self] in
            core.attachTerminal(hostId: hid, terminalId: terminalId, slot: 1)
            core.resizeTerminal(hostId: hid, cols: dims.cols, rows: dims.rows)
            let nextScreen = core.terminalScreen(hostId: hid)
            let scrollback = core.terminalScrollback(hostId: hid)
            Task { @MainActor [weak self] in
                guard let self, self.core === core, self.selectedHostId == hid else { return }
                self.reloadHostDetail(hid)
                self.terminalState.setTerminalScreen(nextScreen, terminalId: terminalId, hostId: hid, coreScrollback: scrollback)
            }
        }
        hapticLight()
    }

    public func killTerminal(_ terminalId: String) {
        guard let hid = selectedHostId, let core else { return }
        let detail = selectedHostDetail
        let activeTid = detail?.activeTerminalId ?? detail?.terminals.first?.terminalId
        terminalState.clearScrollback(for: terminalId, hostId: hid)
        if activeTid == terminalId {
            terminalState.setTerminalScreen(nil, terminalId: nil)
        }
        let nextLiveId = detail?.terminals.first(where: { $0.terminalId != terminalId })?.terminalId
        let dims = lastTerminalDimensions
        coreWriteQueue.async { [weak self] in
            core.killTerminal(hostId: hid, terminalId: terminalId)
            if let nextLiveId {
                core.attachTerminal(hostId: hid, terminalId: nextLiveId, slot: 1)
                core.resizeTerminal(hostId: hid, cols: dims.cols, rows: dims.rows)
            }
            let nextScreen = nextLiveId != nil ? core.terminalScreen(hostId: hid) : nil
            let scrollback = nextLiveId != nil ? core.terminalScrollback(hostId: hid) : []
            Task { @MainActor [weak self] in
                guard let self, self.core === core, self.selectedHostId == hid else { return }
                self.reloadHostDetail(hid)
                self.terminalState.setTerminalScreen(nextScreen, terminalId: nextLiveId, hostId: hid, coreScrollback: scrollback)
            }
        }
        hapticMedium()
    }

    public func resizeTerminalIfNeeded(cols: UInt16, rows: UInt16) {
        let clampedCols = max(24, min(220, cols))
        let clampedRows = max(6, min(100, rows))
        guard clampedCols != lastTerminalDimensions.cols || clampedRows != lastTerminalDimensions.rows else {
            return
        }
        lastTerminalDimensions = (clampedCols, clampedRows)
        guard let hid = selectedHostId, let core else { return }
        let cachedTid = selectedHostDetail?.activeTerminalId ?? selectedHostDetail?.terminals.first?.terminalId
        coreWriteQueue.async { [weak self] in
            core.resizeTerminal(hostId: hid, cols: clampedCols, rows: clampedRows)
            guard let tid = cachedTid ?? core.hostDetail(hostId: hid)?.activeTerminalId else { return }
            let nextScreen = core.terminalScreen(hostId: hid)
            let scrollback = core.terminalScrollback(hostId: hid)
            Task { @MainActor [weak self] in
                guard let self, self.core === core, self.selectedHostId == hid else { return }
                self.terminalState.setTerminalScreen(nextScreen, terminalId: tid, hostId: hid, coreScrollback: scrollback)
            }
        }
    }

    public func sendTerminalKeys(_ keys: String) {
        guard let hid = selectedHostId, !keys.isEmpty, let core else { return }
        coreWriteQueue.async {
            core.sendTerminalKeys(hostId: hid, keys: keys)
        }
    }

    public func sendTerminalBytes(_ bytes: Data, slot: UInt8 = 1) {
        guard let hid = selectedHostId, !bytes.isEmpty, let core else { return }
        coreWriteQueue.async {
            core.sendTerminalBytes(hostId: hid, slot: slot, bytes: bytes)
        }
    }

    public func captureTerminalSnapshotText() -> String? {
        if let activeTid = selectedHostDetail?.activeTerminalId ?? selectedHostDetail?.terminals.first?.terminalId {
            let fullScrollback = terminalState.scrollbackLines(for: activeTid, hostId: selectedHostId)
            if !fullScrollback.isEmpty {
                let text = fullScrollback.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        guard let screen = terminalScreen, !screen.rowsData.isEmpty else { return nil }
        let lines = screen.rowsData.map { row in
            row.spans.map(\.text).joined().replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        let nonEmpty = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return nonEmpty.isEmpty ? nil : nonEmpty
    }

    @discardableResult
    public func copyTerminalOutput() -> Bool {
        guard let snapshot = captureTerminalSnapshotText(), !snapshot.isEmpty else {
            hapticWarning()
            showToast(OrbitL10n.tr("Terminal output is empty"))
            return false
        }
        UIPasteboard.general.string = snapshot
        refreshPasteboardAvailability()
        hapticLight()
        showToast(OrbitL10n.tr("Copied terminal output"))
        return true
    }

    public func quoteTerminalOutputToComposer() {
        let rawSnapshot = captureTerminalSnapshotText() ?? ""
        let nonEmptyLines = rawSnapshot
            .components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let tailLines = Array(nonEmptyLines.suffix(35))
        let content = tailLines.isEmpty
            ? "Inspect active terminal output."
            : tailLines.joined(separator: "\n")

        attachedContexts.removeAll { item in
            if case .terminalOutput = item { return true }
            return false
        }
        attachedContexts.append(.terminalOutput(label: "@terminal", content: content))
        hapticLight()
        showToast(OrbitL10n.tr("Attached @terminal to composer"))
    }
}
