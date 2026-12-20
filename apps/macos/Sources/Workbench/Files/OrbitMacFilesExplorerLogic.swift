import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Preserved 120Hz Workspace Files Filter Logic (Unit Tested by `OrbitMacTests`)

public enum OrbitMacFilesExplorerLogic {
    /// Early-exit case-insensitive file filter capping matches at `limit` (stops scanning large
    /// 10,000-file repos the instant 250 unique matches are found instead of filtering the full array).
    public static func filterFiles(_ files: [String], query: String, limit: Int = 250) -> [String] {
        guard limit > 0, !files.isEmpty else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [String] = []
        out.reserveCapacity(min(limit, files.count))
        var seen: Set<String> = []
        seen.reserveCapacity(min(limit, files.count))

        if trimmed.isEmpty {
            for path in files {
                guard seen.insert(path).inserted else { continue }
                out.append(path)
                if out.count >= limit { break }
            }
            return out
        }

        for path in files {
            if path.range(of: trimmed, options: .caseInsensitive) != nil {
                guard seen.insert(path).inserted else { continue }
                out.append(path)
                if out.count >= limit { break }
            }
        }
        return out
    }
}

// MARK: - Hierarchical Workspace Files Explorer Logic (Pure, 120Hz, Equatable)

public enum OrbitFileIconTone: String, Equatable, Hashable, Sendable {
    case folder
    case swift
    case rust
    case typescript
    case json
    case markdown
    case image
    case pdf
    case media
    case terminal
    case config
    case generic

    /// *Orbital Quiet Precision* monochrome semantic ink hierarchy — reserves chromatic
    /// accents strictly for semantic git status signals and dirty indicators.
    public func color(in palette: OrbitPalette) -> Color {
        switch self {
        case .folder:
            return palette.fgSecondary
        case .swift, .rust, .typescript, .markdown:
            return palette.fgSecondary
        case .json, .image, .pdf, .media, .terminal:
            return palette.fgMuted
        case .config, .generic:
            return palette.fgMuted
        }
    }
}

public enum OrbitGitBadgeTone: String, Equatable, Hashable, Sendable {
    case modified
    case added
    case deleted
    case untracked
    case conflict
    case renamed

    public func color(in palette: OrbitPalette) -> Color {
        switch self {
        case .modified: return palette.warning
        case .added: return palette.added
        case .deleted: return palette.removed
        case .untracked: return palette.accentSky
        case .conflict: return palette.danger
        case .renamed: return palette.fgSecondary
        }
    }
}

public struct OrbitFileExplorerRow: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let parentPath: String
    public let depth: Int
    public let isDirectory: Bool
    public let isExpanded: Bool
    public let gitStatus: String?
    public let hasDirtyDescendants: Bool
    public let isDirtyDraft: Bool
    public let matchedIndices: [Int]

    public init(
        name: String,
        path: String,
        parentPath: String,
        depth: Int,
        isDirectory: Bool,
        isExpanded: Bool,
        gitStatus: String? = nil,
        hasDirtyDescendants: Bool = false,
        isDirtyDraft: Bool = false,
        matchedIndices: [Int] = []
    ) {
        self.name = name
        self.path = path
        self.parentPath = parentPath
        self.depth = depth
        self.isDirectory = isDirectory
        self.isExpanded = isExpanded
        self.gitStatus = gitStatus
        self.hasDirtyDescendants = hasDirtyDescendants
        self.isDirtyDraft = isDirtyDraft
        self.matchedIndices = matchedIndices
    }
}

public enum OrbitMacFilesExplorerTreeLogic {
    private static let nonPrefetchableExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tiff", "tif", "ico", "icns",
        "pdf", "mp4", "mov", "m4v", "webm", "mkv", "avi",
        "mp3", "wav", "m4a", "aac", "flac", "ogg", "opus",
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "dmg", "pkg", "iso",
        "sqlite", "sqlite3", "db", "wasm", "dylib", "a", "o", "so", "dll", "exe", "bin",
        "ttf", "otf", "woff", "woff2",
    ]

    /// Formats a safe, properly quoted `@mention` token so paths with spaces or special characters never break.
    public static func formatQuotedFileMention(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let needsQuotes = trimmed.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" })
        if needsQuotes {
            let escaped = trimmed
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "@\"\(escaped)\""
        }
        return "@\(trimmed)"
    }

    public static func semanticIcon(
        forPath path: String,
        isDirectory: Bool,
        isExpanded: Bool = false
    ) -> (symbol: String, tone: OrbitFileIconTone) {
        if isDirectory {
            return (isExpanded ? "folder.fill" : "folder", .folder)
        }
        let base = OrbitPathLogic.basename(path)
        let lower = base.lowercased()
        let ext = OrbitPathLogic.pathExtension(path).lowercased()

        if ext == "swift" {
            return ("swift", .swift)
        }
        if ext == "rs" || lower == "cargo.toml" || lower == "cargo.lock" {
            return (ext == "rs" ? "chevron.left.forwardslash.chevron.right" : "gearshape.2", .rust)
        }
        if ext == "ts" || ext == "tsx" || ext == "js" || ext == "jsx" || ext == "mjs" || ext == "cjs" {
            return ("chevron.left.forwardslash.chevron.right", .typescript)
        }
        if ext == "json" || ext == "jsonc" || ext == "jsonl" {
            return ("curlybraces", .json)
        }
        if ext == "md" || ext == "mdx" || ext == "markdown" {
            return ("doc.richtext", .markdown)
        }
        if ext == "pdf" {
            return ("doc.richtext.fill", .pdf)
        }
        if ext == "log" {
            return ("text.alignleft", .config)
        }

        let kind = OrbitFileTreeModel.semanticIconKind(forFilename: base)
        switch kind {
        case .image:
            return (kind.sfSymbolName, .image)
        case .video, .audio:
            return (kind.sfSymbolName, .media)
        case .terminal:
            return (kind.sfSymbolName, .terminal)
        case .config, .lock, .database:
            return (kind.sfSymbolName, .config)
        case .json:
            return (kind.sfSymbolName, .json)
        case .code:
            return (kind.sfSymbolName, .typescript)
        case .text:
            return (kind.sfSymbolName, .markdown)
        case .generic:
            return (kind.sfSymbolName, .generic)
        }
    }

    public static func gitStatusBadge(for raw: String?) -> (label: String, tone: OrbitGitBadgeTone)? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "??" || trimmed == "?" || trimmed.contains("UNTRACKED") {
            return ("?", .untracked)
        }
        if trimmed.contains("U") || trimmed.contains("CONFLICT") || trimmed == "AA" || trimmed == "DD" {
            return ("U", .conflict)
        }
        if trimmed.contains("A") || trimmed.contains("ADDED") {
            return ("A", .added)
        }
        if trimmed.contains("D") || trimmed.contains("DELETED") {
            return ("D", .deleted)
        }
        if trimmed.contains("R") || trimmed.contains("RENAMED") {
            return ("R", .renamed)
        }
        if trimmed.contains("M") || trimmed.contains("MODIFIED") {
            return ("M", .modified)
        }
        return (String(trimmed.prefix(1)), .modified)
    }

    public static func isPrefetchEligible(path: String) -> Bool {
        let ext = OrbitPathLogic.pathExtension(path).lowercased()
        guard !ext.isEmpty else { return true }
        return !nonPrefetchableExtensions.contains(ext)
    }

    public static func gitStatusMap(from review: FfiGitReview?) -> [String: String] {
        guard let review else { return [:] }
        var map: [String: String] = [:]
        map.reserveCapacity(review.changedFiles.count)
        for entry in review.changedFiles {
            var clean = entry.path.replacingOccurrences(of: "\\", with: "/")
            while clean.hasPrefix("/") { clean.removeFirst() }
            guard !clean.isEmpty else { continue }
            if entry.untracked {
                map[clean] = "?"
            } else if !entry.status.isEmpty {
                map[clean] = entry.status
            } else if entry.staged {
                map[clean] = "A"
            } else {
                map[clean] = "M"
            }
        }
        return map
    }

    public static func flattenVisibleTree(
        nodes: [OrbitFileTreeNode],
        expandedDirs: Set<String>,
        dirtyDraftPaths: Set<String>,
        limit: Int = 3_000
    ) -> [OrbitFileExplorerRow] {
        var rows: [OrbitFileExplorerRow] = []
        rows.reserveCapacity(min(256, limit))

        func visit(_ list: [OrbitFileTreeNode], depth: Int) {
            for node in list {
                if rows.count >= limit { return }
                let isExpanded = node.isDirectory && expandedDirs.contains(node.path)
                let parent = parentDirectory(of: node.path)
                let hasDirtyDraft = !node.isDirectory && dirtyDraftPaths.contains(node.path)
                rows.append(
                    OrbitFileExplorerRow(
                        name: node.name,
                        path: node.path,
                        parentPath: parent,
                        depth: depth,
                        isDirectory: node.isDirectory,
                        isExpanded: isExpanded,
                        gitStatus: node.gitStatus,
                        hasDirtyDescendants: node.hasDirtyDescendants,
                        isDirtyDraft: hasDirtyDraft,
                        matchedIndices: []
                    )
                )
                if isExpanded && !node.children.isEmpty {
                    visit(node.children, depth: depth + 1)
                }
            }
        }

        visit(nodes, depth: 0)
        return rows
    }

    public static func fuzzyFilterFiles(
        _ files: [String],
        query: String,
        gitStatusByPath: [String: String],
        dirtyDraftPaths: Set<String>,
        limit: Int = 250
    ) -> [OrbitFileExplorerRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0, !files.isEmpty else { return [] }

        var scored: [(row: OrbitFileExplorerRow, score: Int)] = []
        scored.reserveCapacity(min(limit, files.count))
        var seen: Set<String> = []
        seen.reserveCapacity(min(limit, files.count))

        for raw in files {
            var clean = raw.replacingOccurrences(of: "\\", with: "/")
            while clean.hasPrefix("/") { clean.removeFirst() }
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            guard let match = OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: clean) else {
                continue
            }
            let base = OrbitPathLogic.basename(clean)
            let parent = parentDirectory(of: clean)
            var finalScore = match.score
            if let baseMatch = OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: base) {
                finalScore += max(20, baseMatch.score / 2)
            }
            let status = gitStatusByPath[clean]
            if status != nil {
                finalScore += 24
            }
            let row = OrbitFileExplorerRow(
                name: base.isEmpty ? clean : base,
                path: clean,
                parentPath: parent,
                depth: 0,
                isDirectory: false,
                isExpanded: false,
                gitStatus: status,
                hasDirtyDescendants: false,
                isDirtyDraft: dirtyDraftPaths.contains(clean),
                matchedIndices: match.indices
            )
            scored.append((row, finalScore))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.row.path.count != rhs.row.path.count { return lhs.row.path.count < rhs.row.path.count }
            return lhs.row.path.localizedCompare(rhs.row.path) == .orderedAscending
        }
        return scored.prefix(limit).map(\.row)
    }

    public static func parentDirectory(of path: String) -> String {
        let clean = path.replacingOccurrences(of: "\\", with: "/")
        guard let slash = clean.lastIndex(of: "/") else { return "" }
        return String(clean[..<slash])
    }

    public static func absolutePath(for relativePath: String, cwd: String, expandTilde: Bool) -> String {
        let cleanRel = relativePath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        if cleanRel.hasPrefix("/") {
            return cleanRel
        }
        var base = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if expandTilde {
            if base == "~" {
                base = FileManager.default.homeDirectoryForCurrentUser.path
            } else if base.hasPrefix("~/") {
                base = (base as NSString).expandingTildeInPath
            }
        }
        while base.count > 1 && base.hasSuffix("/") {
            base.removeLast()
        }
        let strippedRel = cleanRel.hasPrefix("/") ? String(cleanRel.dropFirst()) : cleanRel
        if base.isEmpty { return strippedRel }
        if strippedRel.isEmpty { return base }
        return "\(base)/\(strippedRel)"
    }

    public static func validateRelativeEntryPath(_ raw: String) -> String? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard !trimmed.isEmpty else { return nil }
        if trimmed.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F }) {
            return nil
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            return nil
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.isEmpty else { return nil }
        for seg in segments {
            if seg.isEmpty || seg == "." || seg == ".." || seg.lowercased() == ".git" {
                return nil
            }
        }
        return segments.joined(separator: "/")
    }

    public static let dragPayloadPrefix = "orbit-file-drag::"

    public static func isHiddenWorkspacePath(_ path: String) -> Bool {
        let clean = path.replacingOccurrences(of: "\\", with: "/")
        for segment in clean.split(separator: "/", omittingEmptySubsequences: true) {
            if segment.hasPrefix(".") {
                return true
            }
        }
        return false
    }

    public static func filterHiddenPaths(_ paths: [String], showHidden: Bool) -> [String] {
        guard !showHidden else { return paths }
        return paths.filter { !isHiddenWorkspacePath($0) }
    }

    public static func ancestorDirectories(of path: String) -> [String] {
        var clean = path
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while clean.hasPrefix("/") { clean.removeFirst() }
        while clean.hasSuffix("/") { clean.removeLast() }
        let parts = clean.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count > 1 else { return [] }
        var out: [String] = []
        out.reserveCapacity(parts.count - 1)
        var acc = ""
        for idx in 0..<(parts.count - 1) {
            acc = acc.isEmpty ? parts[idx] : "\(acc)/\(parts[idx])"
            out.append(acc)
        }
        return out
    }

    public static func normalizeRelativeDirectoryPath(_ raw: String) -> String {
        var clean = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while clean.hasPrefix("/") { clean.removeFirst() }
        while clean.hasSuffix("/") { clean.removeLast() }
        return clean
    }

    public static func remapPathAfterRename(
        _ candidate: String,
        oldPath: String,
        newPath: String,
        isDirectory: Bool
    ) -> String? {
        if candidate == oldPath {
            return newPath
        }
        guard isDirectory else { return nil }
        let oldPrefix = "\(oldPath)/"
        if candidate.hasPrefix(oldPrefix) {
            return "\(newPath)/\(candidate.dropFirst(oldPrefix.count))"
        }
        return nil
    }

    public static func encodeDragPayload(path: String) -> String {
        "\(dragPayloadPrefix)\(path)"
    }

    public static func decodeDragPayload(_ payload: String) -> String? {
        guard payload.hasPrefix(dragPayloadPrefix) else { return nil }
        let raw = String(payload.dropFirst(dragPayloadPrefix.count))
        return validateRelativeEntryPath(raw)
    }

    public static func reparentDestination(sourcePath: String, targetFolderPath: String) -> String? {
        guard let cleanSource = validateRelativeEntryPath(sourcePath) else { return nil }
        let cleanTarget = normalizeRelativeDirectoryPath(targetFolderPath)
        if cleanTarget == cleanSource || cleanTarget.hasPrefix("\(cleanSource)/") {
            return nil
        }
        let base = OrbitPathLogic.basename(cleanSource)
        guard !base.isEmpty else { return nil }
        let candidate = cleanTarget.isEmpty ? base : "\(cleanTarget)/\(base)"
        guard candidate != cleanSource else { return nil }
        return validateRelativeEntryPath(candidate)
    }

    public static func uniqueDestinationFilename(desiredName: String, existingNames: Set<String>) -> String {
        guard existingNames.contains(desiredName) else { return desiredName }
        let ns = desiredName as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? desiredName : ns.deletingPathExtension
        var index = 2
        while index < 10_000 {
            let candidate = ext.isEmpty ? "\(stem) \(index)" : "\(stem) \(index).\(ext)"
            if !existingNames.contains(candidate) {
                return candidate
            }
            index += 1
        }
        return "\(stem)-\(UUID().uuidString.prefix(6))\(ext.isEmpty ? "" : ".\(ext)")"
    }

    public enum KeyboardCommand: Equatable, Sendable {
        case moveUp
        case moveDown
        case expandOrEnter
        case collapseOrParent
        case activate
        case quickOpen
    }

    public enum KeyboardEffect: Equatable, Sendable {
        case select(path: String)
        case expandDirectory(path: String)
        case collapseDirectory(path: String)
        case toggleDirectory(path: String)
        case openFile(path: String)
        case none
    }

    public static func resolveKeyboardNavigation(
        command: KeyboardCommand,
        rows: [OrbitFileExplorerRow],
        selectedPath: String?
    ) -> KeyboardEffect {
        guard !rows.isEmpty else { return .none }
        let currentIndex = selectedPath.flatMap { sel in rows.firstIndex(where: { $0.path == sel }) }

        switch command {
        case .moveUp:
            guard let idx = currentIndex else {
                return .select(path: rows[rows.count - 1].path)
            }
            let nextIdx = max(0, idx - 1)
            return .select(path: rows[nextIdx].path)

        case .moveDown:
            guard let idx = currentIndex else {
                return .select(path: rows[0].path)
            }
            let nextIdx = min(rows.count - 1, idx + 1)
            return .select(path: rows[nextIdx].path)

        case .expandOrEnter:
            guard let idx = currentIndex else {
                return .select(path: rows[0].path)
            }
            let row = rows[idx]
            guard row.isDirectory else { return .none }
            if !row.isExpanded {
                return .expandDirectory(path: row.path)
            }
            if idx + 1 < rows.count && rows[idx + 1].parentPath == row.path {
                return .select(path: rows[idx + 1].path)
            }
            return .none

        case .collapseOrParent:
            guard let idx = currentIndex else {
                return .select(path: rows[0].path)
            }
            let row = rows[idx]
            if row.isDirectory && row.isExpanded {
                return .collapseDirectory(path: row.path)
            }
            if !row.parentPath.isEmpty, rows.contains(where: { $0.path == row.parentPath }) {
                return .select(path: row.parentPath)
            }
            return .none

        case .activate, .quickOpen:
            guard let idx = currentIndex else { return .none }
            let row = rows[idx]
            return row.isDirectory ? .toggleDirectory(path: row.path) : .openFile(path: row.path)
        }
    }
}

// MARK: - Bounded Hover Prefetcher (70ms Dwell -> Populates `store.ui.cacheFilePreview`!)

@MainActor
final class OrbitMacFilePrefetcher {
    private var dwellTask: Task<Void, Never>?
    private var inFlightPaths: Set<String> = []
    private var prefetchedTimestamps: [String: Date] = [:]
    private let maxConcurrent = 3
    private let ttlSeconds: TimeInterval = 30

    func scheduleHover(
        path: String,
        hostId: String?,
        cwd: String?,
        store: OrbitMacAppStore
    ) {
        cancelPendingDwell()
        guard let core = store.session?.core,
              let hostId, !hostId.isEmpty,
              let validCwd = OrbitMacAppStore.validNonHomeCwd(cwd),
              !path.isEmpty else {
            return
        }
        guard OrbitMacFilesExplorerTreeLogic.isPrefetchEligible(path: path) else { return }
        let cacheKey = OrbitMacAppStore.filePreviewCacheKey(hostId: hostId, cwd: validCwd, path: path)
        if store.ui.filePreviewsByKey[cacheKey] != nil,
           let last = prefetchedTimestamps[cacheKey],
           Date().timeIntervalSince(last) < ttlSeconds {
            return
        }
        guard !inFlightPaths.contains(cacheKey), inFlightPaths.count < maxConcurrent else { return }

        dwellTask = Task { @MainActor [weak self, weak store] in
            do {
                try await Task.sleep(nanoseconds: 70_000_000)
            } catch {
                return
            }
            guard let self, let store, !Task.isCancelled else { return }
            guard !self.inFlightPaths.contains(cacheKey), self.inFlightPaths.count < self.maxConcurrent else { return }
            self.inFlightPaths.insert(cacheKey)
            let fetchedFile: FfiWorkspaceFile? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                try? core.readWorkspaceFile(hostId: hostId, cwd: validCwd, path: path)
            }
            self.inFlightPaths.remove(cacheKey)
            if let fetchedFile {
                store.ui.cacheFilePreview(fetchedFile, forKey: cacheKey)
                let returnedKey = OrbitMacAppStore.filePreviewCacheKey(
                    hostId: hostId,
                    cwd: validCwd,
                    path: fetchedFile.path
                )
                if returnedKey != cacheKey {
                    store.ui.cacheFilePreview(fetchedFile, forKey: returnedKey)
                }
                store.workbench.filePreviewErrorByKey.removeValue(forKey: cacheKey)
                if self.prefetchedTimestamps.count >= 64 {
                    self.prefetchedTimestamps.removeAll(keepingCapacity: true)
                }
                self.prefetchedTimestamps[cacheKey] = Date()
            }
        }
    }

    func cancelPendingDwell() {
        dwellTask?.cancel()
        dwellTask = nil
    }
}
