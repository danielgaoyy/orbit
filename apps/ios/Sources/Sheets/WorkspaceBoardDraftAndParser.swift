import Foundation
import UIKit

// MARK: - Persistent Scoped Board Draft Store with LRU Eviction (H-43)

struct OrbitBoardDraft: Equatable {
    let content: String
    let baseRevision: UInt64
}

/// Persists unsaved `{ content, baseRevision }` drafts strictly scoped by `(hostId, workspaceId)`
/// across sheet dismiss/reopen and inspector tab switches with LRU eviction so remote edits made
/// while away still trigger optimistic CAS conflict detection instead of silent clobbering (H-43).
@MainActor
final class OrbitBoardDraftStore {
    static let shared = OrbitBoardDraftStore()
    private static let maxEntries = 64
    private static let memoryWarningRetainedCount = 8

    private var drafts: [String: OrbitBoardDraft] = [:]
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

    private func key(hostId: String, workspaceId: String) -> String {
        "\(hostId)::\(workspaceId)"
    }

    private func touch(_ k: String) {
        if let idx = accessOrder.firstIndex(of: k) {
            accessOrder.remove(at: idx)
        }
        accessOrder.append(k)
    }

    func draft(hostId: String, workspaceId: String) -> OrbitBoardDraft? {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return nil }
        let k = key(hostId: hostId, workspaceId: workspaceId)
        guard let hit = drafts[k] else { return nil }
        touch(k)
        return hit
    }

    func save(hostId: String, workspaceId: String, content: String, baseRevision: UInt64) {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return }
        let k = key(hostId: hostId, workspaceId: workspaceId)
        drafts[k] = OrbitBoardDraft(
            content: content,
            baseRevision: baseRevision
        )
        touch(k)
        while drafts.count > Self.maxEntries, !accessOrder.isEmpty {
            let evicted = accessOrder.removeFirst()
            drafts.removeValue(forKey: evicted)
        }
    }

    func clear(hostId: String, workspaceId: String) {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return }
        let k = key(hostId: hostId, workspaceId: workspaceId)
        drafts.removeValue(forKey: k)
        if let idx = accessOrder.firstIndex(of: k) {
            accessOrder.remove(at: idx)
        }
    }

    func purgeHost(_ hostId: String) {
        guard !hostId.isEmpty else { return }
        let prefix = "\(hostId)::"
        drafts = drafts.filter { !$0.key.hasPrefix(prefix) }
        accessOrder.removeAll { $0.hasPrefix(prefix) }
    }

    func pruneOnMemoryWarning() {
        guard drafts.count > Self.memoryWarningRetainedCount else { return }
        let retainedKeys = Array(accessOrder.suffix(Self.memoryWarningRetainedCount))
        let retainedSet = Set(retainedKeys)
        drafts = drafts.filter { retainedSet.contains($0.key) }
        accessOrder = retainedKeys.filter { drafts[$0] != nil }
    }

    static func mergeConflictDraft(remoteContent: String, localDraft: String) -> String {
        if remoteContent == localDraft {
            return remoteContent
        }
        return "<<<<<<< Local Draft\n\(localDraft)\n=======\n\(remoteContent)\n>>>>>>> Remote BOARD.md"
    }
}

// MARK: - Board Cache Keys & Off-Main Markdown Section Parser

struct BoardScope: Equatable, Hashable, Sendable {
    let hostId: String
    let workspaceId: String
}

struct BoardEventsSyncKey: Equatable, Hashable {
    let hostId: String
    let workspaceId: String
    let detailCount: Int
    let detailFirstSeq: UInt64
    let detailLastSeq: UInt64
    let fallbackCount: Int
    let fallbackFirstSeq: UInt64
    let fallbackLastSeq: UInt64
    let allPeersIdle: Bool
}

struct BoardParseKey: Equatable, Hashable, Sendable {
    let hostId: String
    let workspaceId: String
    let hasBoard: Bool
    let revision: UInt64
    let contentHash: Int
    let contentByteCount: Int
}

struct BoardEditPreviewKey: Equatable, Hashable, Sendable {
    let active: Bool
    let contentHash: Int
    let contentByteCount: Int
}

struct ParsedBoardSection: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let displayTitle: String
    let body: String
    let blocks: [FfiRichBlock]
}

struct ParsedBoardRenderCache: Equatable, Sendable {
    let cacheKey: BoardParseKey
    let rawContent: String
    let sections: [ParsedBoardSection]
    let fallbackRaw: String
    let fallbackBlocks: [FfiRichBlock]
}

struct BoardEditPreviewRenderCache: Equatable, Sendable {
    let key: BoardEditPreviewKey
    let rawContent: String
    let blocks: [FfiRichBlock]
}

enum WorkspaceBoardParser {
    @MainActor
    static func computeConflictEvents(
        _ source: [FfiWorkspaceEvent],
        allPeersIdle: Bool = false
    ) -> [FfiWorkspaceEvent] {
        OrbitIosStore.activeWorkspaceConflicts(from: source, allPeersIdle: allPeersIdle)
    }

    static func computeTouchedFiles(_ source: [FfiWorkspaceEvent]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for ev in source.reversed() where ev.kind == .fileEdited {
            if let fp = ev.filePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !fp.isEmpty,
               seen.insert(fp).inserted {
                result.append(fp)
            }
        }
        return result
    }

    nonisolated static func parseBoardContentOffMain(
        content: String,
        key: BoardParseKey
    ) -> ParsedBoardRenderCache {
        let trimmedRaw = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else {
            return ParsedBoardRenderCache(
                cacheKey: key,
                rawContent: content,
                sections: [],
                fallbackRaw: "",
                fallbackBlocks: []
            )
        }

        let lines = content.components(separatedBy: .newlines)
        var rawSections: [(heading: String, lines: [String])] = []
        var currentHeading: String? = nil
        var currentLines: [String] = []

        for line in lines {
            if line.hasPrefix("## ") {
                if let h = currentHeading {
                    rawSections.append((h, currentLines))
                }
                currentHeading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                currentLines = []
            } else if currentHeading != nil {
                currentLines.append(line)
            }
        }
        if let h = currentHeading {
            rawSections.append((h, currentLines))
        }

        var parsed: [ParsedBoardSection] = []
        parsed.reserveCapacity(rawSections.count)
        for (idx, sec) in rawSections.enumerated() {
            if Task.isCancelled { break }
            let cleaned = sec.lines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty || isBoilerplateSectionBody(cleaned) {
                continue
            }
            let blocks = parseMarkdownPreview(markdown: cleaned, streaming: false)
            parsed.append(
                ParsedBoardSection(
                    id: "\(idx)::\(sec.heading)",
                    title: sec.heading,
                    displayTitle: OrbitBoardLogic.englishSectionTitle(sec.heading),
                    body: cleaned,
                    blocks: blocks
                )
            )
        }

        if parsed.isEmpty && !Task.isCancelled {
            let fallbackBlocks = parseMarkdownPreview(markdown: trimmedRaw, streaming: false)
            return ParsedBoardRenderCache(
                cacheKey: key,
                rawContent: content,
                sections: [],
                fallbackRaw: trimmedRaw,
                fallbackBlocks: fallbackBlocks
            )
        }

        return ParsedBoardRenderCache(
            cacheKey: key,
            rawContent: content,
            sections: parsed,
            fallbackRaw: trimmedRaw,
            fallbackBlocks: []
        )
    }

    nonisolated static func stripHtmlComments(_ text: String) -> String {
        guard text.contains("<!--") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard let open = text.range(of: "<!--", range: cursor..<text.endIndex) else {
                out.append(contentsOf: text[cursor..<text.endIndex])
                break
            }
            out.append(contentsOf: text[cursor..<open.lowerBound])
            if let close = text.range(of: "-->", range: open.upperBound..<text.endIndex) {
                cursor = close.upperBound
            } else {
                out.append(contentsOf: text[open.lowerBound..<text.endIndex])
                break
            }
        }
        return out
    }

    nonisolated static func isBoilerplateSectionBody(_ text: String) -> Bool {
        let stripped = stripHtmlComments(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.isEmpty { return true }
        let lower = stripped.lowercased()
        return lower == "_none yet._"
            || lower == "none yet."
            || lower == "- tbd"
            || lower == "tbd"
            || lower == "(none)"
    }
}
