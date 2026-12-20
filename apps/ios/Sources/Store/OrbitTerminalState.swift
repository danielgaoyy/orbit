import Foundation
import SwiftUI

/// Isolated high-frequency observable slice for interactive PTY frames and scrollback history.
@MainActor
public final class OrbitTerminalState: ObservableObject {
    @Published public private(set) var terminalScreen: FfiTerminalScreen? = nil
    /// Rolling scrollback keyed by host and terminal identity.
    /// Updated atomically alongside `terminalScreen` to emit at most one `objectWillChange` per PTY frame.
    public private(set) var scrollbackByTerminalId: [String: [String]] = [:]

    private let maxScrollbackLines = 5000
    private var terminalRecency: [String] = []
    private(set) var terminalScreenHostId: String?
    private(set) var terminalScreenTerminalId: String?
    private var screenDelta: (slot: UInt8, terminalId: String?, revision: UInt64)?
    private(set) var screenGeneration: UInt64 = 0

    public init() {}

    private func scrollbackKey(_ terminalId: String, hostId: String?) -> String {
        "\(hostId ?? "")::\(terminalId)"
    }

    public func scrollbackLines(for terminalId: String?, hostId: String? = nil) -> [String] {
        guard let tid = terminalId, !tid.isEmpty else { return [] }
        let key = scrollbackKey(tid, hostId: hostId ?? terminalScreenHostId)
        return scrollbackByTerminalId[key] ?? []
    }

    func clearScrollback(for terminalId: String, hostId: String? = nil) {
        let key = scrollbackKey(terminalId, hostId: hostId ?? terminalScreenHostId)
        terminalRecency.removeAll { $0 == key }
        if scrollbackByTerminalId[key] != nil {
            objectWillChange.send()
            scrollbackByTerminalId.removeValue(forKey: key)
        }
    }

    func purge(hostId: String) {
        let prefix = "\(hostId)::"
        terminalRecency.removeAll { $0.hasPrefix(prefix) }
        let hadScrollback = scrollbackByTerminalId.keys.contains { $0.hasPrefix(prefix) }
        let willClearScreen = terminalScreenHostId == hostId
        if hadScrollback {
            if !willClearScreen {
                objectWillChange.send()
            }
            scrollbackByTerminalId = scrollbackByTerminalId.filter { !$0.key.hasPrefix(prefix) }
        }
        if willClearScreen { setTerminalScreen(nil) }
    }

    func deltaRevision(hostId: String, slot: UInt8, terminalId: String?) -> UInt64 {
        guard terminalScreenHostId == hostId, let screenDelta, screenDelta.slot == slot,
              screenDelta.terminalId == terminalId else { return 0 }
        return screenDelta.revision
    }

    func applyDelta(_ delta: FfiTerminalScreenDelta, hostId: String, terminalId: String?) {
        let revision = deltaRevision(hostId: hostId, slot: delta.slot, terminalId: terminalId)
        guard delta.reset || revision != 0 else { return }
        guard delta.reset || revision != delta.revision else { return }

        let didChangeRows = delta.reset || !delta.changedRows.isEmpty
        let didChangeScrollback = delta.reset || delta.scrollbackLines != nil
        if !didChangeRows, !didChangeScrollback, let current = terminalScreen,
           terminalScreenHostId == hostId, terminalScreenTerminalId == terminalId,
           current.cols == delta.cols, current.rows == delta.rows,
           current.cursorRow == delta.cursorRow, current.cursorCol == delta.cursorCol {
            screenDelta = (delta.slot, terminalId, delta.revision)
            return
        }

        var rows = delta.reset ? [] : terminalScreen?.rowsData ?? []
        if delta.reset {
            rows = delta.changedRows.sorted { $0.rowIndex < $1.rowIndex }
        } else {
            for row in delta.changedRows {
                let index = Int(row.rowIndex)
                if rows.indices.contains(index) { rows[index] = row }
            }
        }
        let scrollback = delta.scrollbackLines ?? (delta.reset ? [] : terminalScreen?.scrollbackLines ?? [])
        let screen = FfiTerminalScreen(
            cols: delta.cols, rows: delta.rows, cursorRow: delta.cursorRow, cursorCol: delta.cursorCol,
            rowsData: rows, scrollbackLines: scrollback
        )
        setTerminalScreen(
            screen,
            terminalId: terminalId,
            hostId: hostId,
            coreScrollback: scrollback,
            skipScrollbackIngest: !didChangeRows && !didChangeScrollback,
            knownScreenChanged: true
        )
        screenDelta = (delta.slot, terminalId, delta.revision)
    }

    func setTerminalScreen(
        _ next: FfiTerminalScreen?,
        terminalId: String? = nil,
        hostId: String? = nil,
        coreScrollback: [String]? = nil,
        skipScrollbackIngest: Bool = false,
        knownScreenChanged: Bool = false
    ) {
        screenGeneration &+= 1
        screenDelta = nil
        let nextHostId = next == nil ? nil : hostId
        let nextTerminalId = next == nil ? nil : terminalId
        let identityChanged = terminalScreenHostId != nextHostId || terminalScreenTerminalId != nextTerminalId
        let screenChanged = knownScreenChanged || terminalScreen != next

        var evictKey: String? = nil
        var updatedScrollback: (key: String, lines: [String])? = nil
        if let screen = next, let tid = terminalId, !tid.isEmpty {
            let key = scrollbackKey(tid, hostId: hostId)
            terminalRecency.removeAll { $0 == key }
            terminalRecency.append(key)
            if terminalRecency.count > 8 {
                let candidate = terminalRecency.removeFirst()
                if scrollbackByTerminalId[candidate] != nil {
                    evictKey = candidate
                }
            }
            if !skipScrollbackIngest {
                if let coreScrollback {
                    if let combined = computeCoreScrollback(coreScrollback, screen: screen, terminalId: key) {
                        updatedScrollback = (key, combined)
                    }
                } else if let merged = computeMergedScrollback(screen, terminalId: key) {
                    updatedScrollback = (key, merged)
                }
            }
        }

        if !screenChanged && (identityChanged || evictKey != nil || updatedScrollback != nil) {
            objectWillChange.send()
        }
        terminalScreenHostId = nextHostId
        terminalScreenTerminalId = nextTerminalId
        if let evictKey {
            scrollbackByTerminalId.removeValue(forKey: evictKey)
        }
        if let updatedScrollback {
            scrollbackByTerminalId[updatedScrollback.key] = updatedScrollback.lines
        }
        if screenChanged {
            terminalScreen = next
        }
    }

    private static func trimTrailingWhitespace(_ line: String) -> String {
        var end = line.endIndex
        while end > line.startIndex {
            let prev = line.index(before: end)
            let ch = line[prev]
            if ch.isWhitespace || ch.isNewline {
                end = prev
            } else {
                break
            }
        }
        return end == line.endIndex ? line : String(line[..<end])
    }

    private static func extractVisibleLines(from screen: FfiTerminalScreen) -> [String] {
        var visibleLines: [String] = []
        visibleLines.reserveCapacity(screen.rowsData.count)
        for row in screen.rowsData {
            if row.spans.isEmpty {
                visibleLines.append("")
                continue
            }
            if row.spans.count == 1 {
                visibleLines.append(trimTrailingWhitespace(row.spans[0].text))
                continue
            }
            var raw = ""
            for span in row.spans {
                raw.append(span.text)
            }
            visibleLines.append(trimTrailingWhitespace(raw))
        }
        while let last = visibleLines.last, last.isEmpty {
            visibleLines.removeLast()
        }
        return visibleLines
    }

    private func computeCoreScrollback(_ coreScrollback: [String], screen: FfiTerminalScreen, terminalId tid: String) -> [String]? {
        let visibleLines = Self.extractVisibleLines(from: screen)
        let total = coreScrollback.count + visibleLines.count
        var combined: [String] = []
        if total > maxScrollbackLines {
            let dropCount = total - maxScrollbackLines
            combined.reserveCapacity(maxScrollbackLines)
            if dropCount < coreScrollback.count {
                combined.append(contentsOf: coreScrollback[dropCount...])
                combined.append(contentsOf: visibleLines)
            } else {
                combined.append(contentsOf: visibleLines.suffix(maxScrollbackLines))
            }
        } else {
            combined.reserveCapacity(total)
            combined.append(contentsOf: coreScrollback)
            combined.append(contentsOf: visibleLines)
        }
        return scrollbackByTerminalId[tid] == combined ? nil : combined
    }

    /// Extract visible screen lines (trimmed trailing whitespace) and append any scrolled-off prefix
    /// or novel tail lines to a bounded ring buffer so users can scroll back and copy full history.
    private func computeMergedScrollback(_ screen: FfiTerminalScreen, terminalId tid: String) -> [String]? {
        guard !tid.isEmpty, !screen.rowsData.isEmpty else { return nil }
        let visibleLines = Self.extractVisibleLines(from: screen)
        guard !visibleLines.isEmpty else { return nil }

        let prior = scrollbackByTerminalId[tid] ?? []
        let updated = OrbitTerminalScrollbackLogic.merge(
            history: prior,
            visibleLines: visibleLines,
            windowRows: Int(screen.rows),
            maxLines: maxScrollbackLines
        )
        return scrollbackByTerminalId[tid] == updated ? nil : updated
    }
}
