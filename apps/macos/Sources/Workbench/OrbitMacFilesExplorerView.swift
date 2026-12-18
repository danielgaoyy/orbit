import AppKit
import Foundation
import SwiftUI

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

    public func color(in palette: OrbitPalette) -> Color {
        switch self {
        case .folder:
            return palette.accentSky
        case .swift:
            return Color(hex: "#F05138")
        case .rust:
            return Color(hex: "#E57342")
        case .typescript:
            return palette.accentSky
        case .json:
            return palette.warning
        case .markdown:
            return palette.accentViolet
        case .image:
            return palette.added
        case .pdf:
            return palette.danger
        case .media:
            return palette.accentViolet
        case .terminal:
            return palette.added
        case .config:
            return palette.fgMuted
        case .generic:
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
        case .renamed: return palette.accentViolet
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

    /// Semantic SF Symbol + monochrome-calibrated accent tone for workspace entries.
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

    /// Normalizes raw git status strings into single-letter badges (`M`, `A`, `D`, `?`, `U`, `R`).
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

    /// Builds a git status lookup map from `FfiGitReview.changedFiles`.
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

    /// Flattens visible expanded tree nodes into a flat array for 120Hz `LazyVStack` virtualization.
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

    /// Fuzzy-filters workspace files using `OrbitFuzzyMatcher`, prioritizing basename matches and
    /// git-modified files while staying sub-millisecond on large repositories.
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

    /// Validates a user-entered relative workspace path or entry name before creating or renaming.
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
}

// MARK: - Bounded Hover Prefetcher (70ms Dwell, Max 3 Concurrent Off-Main Reads)

@MainActor
private final class OrbitMacFilePrefetcher {
    private var dwellTask: Task<Void, Never>?
    private var inFlightPaths: Set<String> = []
    private var prefetchedTimestamps: [String: Date] = [:]
    private let maxConcurrent = 3
    private let ttlSeconds: TimeInterval = 30

    func scheduleHover(path: String, hostId: String?, cwd: String, core: OrbitMobileCore?) {
        cancelPendingDwell()
        guard let core, let hostId, !hostId.isEmpty, !path.isEmpty else { return }
        guard OrbitMacFilesExplorerTreeLogic.isPrefetchEligible(path: path) else { return }
        let cacheKey = "\(hostId)::\(cwd)::\(path)"
        if let last = prefetchedTimestamps[cacheKey], Date().timeIntervalSince(last) < ttlSeconds {
            return
        }
        guard !inFlightPaths.contains(cacheKey), inFlightPaths.count < maxConcurrent else { return }

        dwellTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 70_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            guard !self.inFlightPaths.contains(cacheKey), self.inFlightPaths.count < self.maxConcurrent else { return }
            self.inFlightPaths.insert(cacheKey)
            let ok: Bool = await OrbitCoreExecutor.shared.run(lane: .utility) {
                do {
                    _ = try core.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                    return true
                } catch {
                    return false
                }
            }
            self.inFlightPaths.remove(cacheKey)
            if ok {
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

// MARK: - Native AppKit NSSearchField Bridge (Crisp macOS 26 Tahoe Filter Control)

private struct OrbitMacExplorerSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isDark: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: 11.5)
        field.controlSize = .small
        field.focusRingType = .none
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ nsView: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        let targetAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if nsView.appearance?.name != targetAppearance?.name {
            nsView.appearance = targetAppearance
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: OrbitMacExplorerSearchField

        init(parent: OrbitMacExplorerSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            let next = field.stringValue
            if parent.text != next {
                parent.text = next
            }
        }
    }
}

// MARK: - Inline Entry Editor Mode (New File / New Folder / Rename)

private enum OrbitExplorerInlineAction: Equatable {
    case createFile(parentDir: String)
    case createFolder(parentDir: String)
    case rename(oldPath: String, isDirectory: Bool)

    var title: String {
        switch self {
        case .createFile: return OrbitL10n.tr("New File")
        case .createFolder: return OrbitL10n.tr("New Folder")
        case .rename: return OrbitL10n.tr("Rename")
        }
    }

    var placeholder: String {
        switch self {
        case .createFile: return OrbitL10n.tr("path/to/file.swift")
        case .createFolder: return OrbitL10n.tr("folder-name")
        case .rename: return OrbitL10n.tr("New path or name")
        }
    }

    var systemImage: String {
        switch self {
        case .createFile: return "doc.badge.plus"
        case .createFolder: return "folder.badge.plus"
        case .rename: return "pencil"
        }
    }
}

// MARK: - Equatable Leaf Row View (Zero Parent Re-renders at 120Hz)

private struct OrbitMacFileExplorerRowView: View, Equatable {
    let row: OrbitFileExplorerRow
    let isSelectedDirectory: Bool
    let isActiveOpenFile: Bool
    let isSearchMode: Bool
    let isLocalHost: Bool
    let palette: OrbitPalette
    let onTap: () -> Void
    let onHoverChanged: (Bool) -> Void
    let onOpenInEditor: () -> Void
    let onInsertMention: () -> Void
    let onStartRename: () -> Void
    let onStartCreateChild: (Bool) -> Void
    let onCopyRelativePath: () -> Void
    let onCopyAbsolutePath: () -> Void
    let onOpenExternal: () -> Void
    let onRevealInFinder: () -> Void
    let onRequestDelete: () -> Void

    @State private var isHovered = false

    static func == (lhs: OrbitMacFileExplorerRowView, rhs: OrbitMacFileExplorerRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.isSelectedDirectory == rhs.isSelectedDirectory
            && lhs.isActiveOpenFile == rhs.isActiveOpenFile
            && lhs.isSearchMode == rhs.isSearchMode
            && lhs.isLocalHost == rhs.isLocalHost
            && lhs.palette.isDark == rhs.palette.isDark
    }

    var body: some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(
            forPath: row.path,
            isDirectory: row.isDirectory,
            isExpanded: row.isExpanded
        )
        let gitBadge = OrbitMacFilesExplorerTreeLogic.gitStatusBadge(for: row.gitStatus)

        HStack(spacing: 5) {
            if !isSearchMode && row.depth > 0 {
                Spacer()
                    .frame(width: CGFloat(row.depth) * 13)
            }

            if !isSearchMode {
                if row.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                        .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .frame(width: 12, height: 12)
                } else {
                    Spacer().frame(width: 12)
                }
            }

            Image(systemName: iconInfo.symbol)
                .font(.system(size: 11.5, weight: row.isDirectory ? .medium : .regular))
                .foregroundStyle(iconInfo.tone.color(in: palette))
                .frame(width: 15)

            if isSearchMode {
                highlightedPathLabel
            } else {
                Text(row.name)
                    .font(.system(size: 12, weight: row.isDirectory ? .medium : .regular))
                    .foregroundStyle(isActiveOpenFile ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if row.isDirtyDraft {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 5.5, height: 5.5)
                    .help(OrbitL10n.tr("Unsaved changes"))
            } else if row.isDirectory && !row.isExpanded && row.hasDirtyDescendants {
                Circle()
                    .fill(palette.warning.opacity(0.85))
                    .frame(width: 5, height: 5)
                    .help(OrbitL10n.tr("Contains modified files"))
            }

            Spacer(minLength: 4)

            if isHovered {
                HStack(spacing: 2) {
                    Button(action: onInsertMention) {
                        Image(systemName: "at")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Insert @ Mention in Composer"))

                    Button(action: onCopyRelativePath) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Copy Relative Path"))
                }
            }

            if let gitBadge {
                Text(gitBadge.label)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(gitBadge.tone.color(in: palette))
                    .frame(minWidth: 14, alignment: .trailing)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 25)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { hovering in
            if isHovered != hovering {
                isHovered = hovering
            }
            onHoverChanged(hovering)
        }
        .contextMenu {
            if row.isDirectory {
                Button {
                    onStartCreateChild(false)
                } label: {
                    Label(OrbitL10n.tr("New File Here…"), systemImage: "doc.badge.plus")
                }
                Button {
                    onStartCreateChild(true)
                } label: {
                    Label(OrbitL10n.tr("New Folder Here…"), systemImage: "folder.badge.plus")
                }
                Button(action: onInsertMention) {
                    Label(OrbitL10n.tr("Insert @ Mention in Composer"), systemImage: "at")
                }
            } else {
                Button(action: onOpenInEditor) {
                    Label(OrbitL10n.tr("Open in Editor"), systemImage: "doc.text")
                }
                Button(action: onInsertMention) {
                    Label(OrbitL10n.tr("Insert @ Mention in Composer"), systemImage: "at")
                }
            }

            Divider()

            Button(action: onStartRename) {
                Label(OrbitL10n.tr("Rename…"), systemImage: "pencil")
            }
            Button(action: onCopyRelativePath) {
                Label(OrbitL10n.tr("Copy Relative Path"), systemImage: "doc.on.doc")
            }
            Button(action: onCopyAbsolutePath) {
                Label(OrbitL10n.tr("Copy Absolute Path"), systemImage: "folder")
            }

            Divider()

            if !row.isDirectory {
                Button(action: onOpenExternal) {
                    Label(OrbitL10n.tr("Open in External Editor"), systemImage: "arrow.up.right.square")
                }
            }
            if isLocalHost {
                Button(action: onRevealInFinder) {
                    Label(OrbitL10n.tr("Reveal in Finder"), systemImage: "magnifyingglass.circle")
                }
            }

            Divider()

            Button(role: .destructive, action: onRequestDelete) {
                Label(OrbitL10n.tr("Delete…"), systemImage: "trash")
            }
        }
    }

    private var rowBackground: Color {
        if isActiveOpenFile {
            return palette.activeRowFill
        }
        if isSelectedDirectory {
            return palette.subtleFill.opacity(0.85)
        }
        if isHovered {
            return palette.subtleFill.opacity(0.65)
        }
        return Color.clear
    }

    private var highlightedPathLabel: some View {
        let segments = OrbitFuzzyMatcher.splitHighlightSegments(row.path, indices: row.matchedIndices)
        var out = AttributedString()
        for seg in segments where !seg.text.isEmpty {
            var piece = AttributedString(seg.text)
            if seg.matched {
                piece.swiftUI.foregroundColor = palette.fgPrimary
                piece.swiftUI.font = .system(size: 11.5, weight: .semibold, design: .monospaced)
                piece.swiftUI.backgroundColor = palette.accentSky.opacity(palette.isDark ? 0.22 : 0.14)
            } else {
                piece.swiftUI.foregroundColor = palette.fgMuted
                piece.swiftUI.font = .system(size: 11.5, design: .monospaced)
            }
            out.append(piece)
        }
        return Text(out)
            .lineLimit(1)
            .truncationMode(.head)
    }
}

// MARK: - Main Hierarchical Files Explorer View

public struct OrbitMacFilesExplorerView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchQuery: String = ""
    @State private var expandedDirs: Set<String> = []
    @State private var selectedDirectoryPath: String? = nil
    @State private var createdEmptyDirs: Set<String> = []
    @State private var cachedTreeNodes: [OrbitFileTreeNode] = []
    @State private var visibleRows: [OrbitFileExplorerRow] = []
    @State private var inlineAction: OrbitExplorerInlineAction? = nil
    @State private var inlineDraftText: String = ""
    @State private var inlineErrorText: String? = nil
    @State private var isMutatingEntry: Bool = false
    @State private var isRefreshing: Bool = false
    @State private var prefetcher = OrbitMacFilePrefetcher()
    @FocusState private var inlineFieldFocused: Bool

    public init(store: OrbitMacAppStore, preferences: OrbitMacWindowPreferences) {
        self.store = store
        self.preferences = preferences
    }

    private var activeHostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var isLocalHost: Bool {
        store.fleet.activeHost?.isLocal ?? true
    }

    private var dirtyDraftPaths: Set<String> {
        let prefix = "\(activeHostId)::\(store.activeCwd)::"
        var out: Set<String> = []
        for key in store.ui.dirtyFileDraftsByKey.keys where key.hasPrefix(prefix) {
            out.insert(String(key.dropFirst(prefix.count)))
        }
        return out
    }

    private var gitStatusByPath: [String: String] {
        OrbitMacFilesExplorerTreeLogic.gitStatusMap(from: store.activeGitReview)
    }

    private var activeOpenFilePath: String? {
        guard let tab = store.sidePanel.activeTab, tab.kind == .fileViewer else { return nil }
        return tab.targetId
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let isSearchMode = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(spacing: 0) {
            toolbarHeader(palette: palette)
            OrbitMacHairline()

            if let inlineAction {
                inlineEntryEditor(action: inlineAction, palette: palette)
                OrbitMacHairline()
            }

            if visibleRows.isEmpty {
                emptyStateView(isSearchMode: isSearchMode, palette: palette)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(visibleRows) { row in
                            OrbitMacFileExplorerRowView(
                                row: row,
                                isSelectedDirectory: row.isDirectory && selectedDirectoryPath == row.path,
                                isActiveOpenFile: !row.isDirectory && activeOpenFilePath == row.path,
                                isSearchMode: isSearchMode,
                                isLocalHost: isLocalHost,
                                palette: palette,
                                onTap: { handleRowTap(row) },
                                onHoverChanged: { hovering in
                                    if hovering && !row.isDirectory {
                                        prefetcher.scheduleHover(
                                            path: row.path,
                                            hostId: store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId,
                                            cwd: store.activeCwd,
                                            core: store.session?.core
                                        )
                                    } else if !hovering {
                                        prefetcher.cancelPendingDwell()
                                    }
                                },
                                onOpenInEditor: { openFileInEditor(row.path) },
                                onInsertMention: { insertMentionInComposer(row.path) },
                                onStartRename: { beginInlineAction(.rename(oldPath: row.path, isDirectory: row.isDirectory)) },
                                onStartCreateChild: { isDir in
                                    beginInlineAction(isDir ? .createFolder(parentDir: row.path) : .createFile(parentDir: row.path))
                                },
                                onCopyRelativePath: { copyToPasteboard(row.path, label: OrbitL10n.tr("Copied relative path")) },
                                onCopyAbsolutePath: {
                                    let abs = OrbitMacFilesExplorerTreeLogic.absolutePath(
                                        for: row.path,
                                        cwd: store.activeCwd,
                                        expandTilde: isLocalHost
                                    )
                                    copyToPasteboard(abs, label: OrbitL10n.tr("Copied absolute path"))
                                },
                                onOpenExternal: { openInExternalEditor(relativePath: row.path) },
                                onRevealInFinder: { revealInFinder(relativePath: row.path) },
                                onRequestDelete: { confirmAndDelete(row) }
                            )
                            .equatable()
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                }
            }

            OrbitMacHairline()
            footerStatusBar(isSearchMode: isSearchMode, palette: palette)
        }
        .background(palette.drawer)
        .onAppear {
            store.ensureWorkspaceFilesLoaded()
            rebuildTreeAndRows(autoExpandTopLevel: expandedDirs.isEmpty)
        }
        .onDisappear {
            prefetcher.cancelPendingDwell()
        }
        .onChange(of: store.workspaceFilesVersion) { _, _ in
            rebuildTreeAndRows(autoExpandTopLevel: expandedDirs.isEmpty)
        }
        .onChange(of: store.activeGitReview?.revision) { _, _ in
            rebuildTreeAndRows(autoExpandTopLevel: false)
        }
        .onChange(of: store.ui.dirtyFileDraftsVersion) { _, _ in
            recomputeVisibleRowsOnly()
        }
        .onChange(of: searchQuery) { _, _ in
            recomputeVisibleRowsOnly()
        }
        .onChange(of: store.activeCwd) { _, _ in
            expandedDirs.removeAll()
            selectedDirectoryPath = nil
            createdEmptyDirs.removeAll()
            store.ensureWorkspaceFilesLoaded()
            rebuildTreeAndRows(autoExpandTopLevel: true)
        }
        .onChange(of: store.fleet.selectedHostId) { _, _ in
            expandedDirs.removeAll()
            selectedDirectoryPath = nil
            createdEmptyDirs.removeAll()
            store.ensureWorkspaceFilesLoaded()
            rebuildTreeAndRows(autoExpandTopLevel: true)
        }
    }

    // MARK: - Toolbar & Inline Bar

    @ViewBuilder
    private func toolbarHeader(palette: OrbitPalette) -> some View {
        HStack(spacing: 6) {
            OrbitMacExplorerSearchField(
                text: $searchQuery,
                placeholder: OrbitL10n.tr("Filter files…"),
                isDark: palette.isDark
            )
            .frame(maxWidth: .infinity)

            HStack(spacing: 2) {
                toolbarIconButton(
                    systemImage: "doc.badge.plus",
                    help: OrbitL10n.tr("New File"),
                    palette: palette
                ) {
                    beginInlineAction(.createFile(parentDir: selectedDirectoryPath ?? ""))
                }

                toolbarIconButton(
                    systemImage: "folder.badge.plus",
                    help: OrbitL10n.tr("New Folder"),
                    palette: palette
                ) {
                    beginInlineAction(.createFolder(parentDir: selectedDirectoryPath ?? ""))
                }

                toolbarIconButton(
                    systemImage: "rectangle.compress.vertical",
                    help: OrbitL10n.tr("Collapse All"),
                    palette: palette
                ) {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        expandedDirs.removeAll()
                        recomputeVisibleRowsOnly()
                    }
                }
                .disabled(expandedDirs.isEmpty)

                toolbarIconButton(
                    systemImage: "arrow.clockwise",
                    help: OrbitL10n.tr("Refresh Files"),
                    palette: palette
                ) {
                    refreshWorkspaceFiles()
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(palette.drawer)
    }

    private func toolbarIconButton(
        systemImage: String,
        help: String,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    @ViewBuilder
    private func inlineEntryEditor(action: OrbitExplorerInlineAction, palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: action.systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(action.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    cancelInlineAction()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                TextField(action.placeholder, text: $inlineDraftText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                    .focused($inlineFieldFocused)
                    .onSubmit { commitInlineAction() }
                    .onExitCommand { cancelInlineAction() }
                    .disabled(isMutatingEntry)

                Button(action.title) {
                    commitInlineAction()
                }
                .controlSize(.small)
                .disabled(isMutatingEntry || inlineDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let inlineErrorText {
                Text(inlineErrorText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.danger)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.elevated)
        .onAppear {
            inlineFieldFocused = true
        }
    }

    @ViewBuilder
    private func emptyStateView(isSearchMode: Bool, palette: OrbitPalette) -> some View {
        VStack(spacing: 8) {
            Image(systemName: isSearchMode ? "magnifyingglass" : "folder")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(palette.fgFaint)
            Text(
                isSearchMode
                    ? OrbitL10n.tr("No matching workspace files")
                    : OrbitL10n.tr("No workspace files loaded")
            )
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(palette.fgMuted)
            if !isSearchMode {
                OrbitMacPillButton(title: OrbitL10n.tr("Refresh"), systemImage: "arrow.clockwise") {
                    refreshWorkspaceFiles()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
    }

    @ViewBuilder
    private func footerStatusBar(isSearchMode: Bool, palette: OrbitPalette) -> some View {
        let modifiedCount = gitStatusByPath.count
        HStack(spacing: 8) {
            if isSearchMode {
                Text("\(visibleRows.count) \(OrbitL10n.tr("matches"))")
                    .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
            } else {
                Text("\(store.activeWorkspaceFiles.count) \(OrbitL10n.tr("files"))")
                    .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
            }
            if modifiedCount > 0 {
                Text("· \(modifiedCount) git")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.warning)
            }
            Spacer(minLength: 4)
            Text(OrbitPathLogic.shortPath(store.activeCwd))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(palette.fgFaint)
                .lineLimit(1)
                .truncationMode(.head)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(palette.drawer)
    }

    // MARK: - Actions & Tree Mutations

    private func rebuildTreeAndRows(autoExpandTopLevel: Bool) {
        let nodes = OrbitFileTreeModel.buildFileTree(
            paths: store.activeWorkspaceFiles,
            emptyDirs: Array(createdEmptyDirs),
            gitStatusByPath: gitStatusByPath
        )
        cachedTreeNodes = nodes
        if autoExpandTopLevel && nodes.count <= 6 {
            for node in nodes where node.isDirectory {
                expandedDirs.insert(node.path)
            }
        }
        recomputeVisibleRowsOnly()
    }

    private func recomputeVisibleRowsOnly() {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let next: [OrbitFileExplorerRow]
        if trimmed.isEmpty {
            next = OrbitMacFilesExplorerTreeLogic.flattenVisibleTree(
                nodes: cachedTreeNodes,
                expandedDirs: expandedDirs,
                dirtyDraftPaths: dirtyDraftPaths
            )
        } else {
            next = OrbitMacFilesExplorerTreeLogic.fuzzyFilterFiles(
                store.activeWorkspaceFiles,
                query: trimmed,
                gitStatusByPath: gitStatusByPath,
                dirtyDraftPaths: dirtyDraftPaths,
                limit: 250
            )
        }
        if visibleRows != next {
            visibleRows = next
        }
    }

    private func handleRowTap(_ row: OrbitFileExplorerRow) {
        if row.isDirectory {
            selectedDirectoryPath = row.path
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                if expandedDirs.contains(row.path) {
                    expandedDirs.remove(row.path)
                } else {
                    expandedDirs.insert(row.path)
                }
                recomputeVisibleRowsOnly()
            }
        } else {
            let parent = OrbitMacFilesExplorerTreeLogic.parentDirectory(of: row.path)
            selectedDirectoryPath = parent.isEmpty ? nil : parent
            openFileInEditor(row.path)
        }
    }

    private func openFileInEditor(_ path: String) {
        let title = OrbitPathLogic.basename(path)
        store.openInspectorTab(
            .fileViewer,
            title: title.isEmpty ? path : title,
            targetId: path
        )
    }

    private func insertMentionInComposer(_ path: String) {
        let token = "@\(path)"
        let existing = store.composer.text
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.composer.text = "\(token) "
        } else if existing.last?.isWhitespace == true {
            store.composer.text = "\(existing)\(token) "
        } else {
            store.composer.text = "\(existing) \(token) "
        }
        store.scheduleComposerDraftPersist()
        store.showToast(OrbitL10n.fmt("Mentioned %@ in composer", OrbitPathLogic.basename(path)), style: .info)
    }

    private func copyToPasteboard(_ value: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        store.showToast(label, style: .info)
    }

    private func openInExternalEditor(relativePath: String) {
        if isLocalHost {
            let absPath = OrbitMacFilesExplorerTreeLogic.absolutePath(
                for: relativePath,
                cwd: store.activeCwd,
                expandTilde: true
            )
            let preferred = preferences.preferredExternalEditor
            if OrbitExternalEditorService.open(path: absPath, preferredEditorId: preferred.isEmpty ? nil : preferred) {
                return
            }
            if OrbitExternalEditorService.openLocalFileExternally(absPath) {
                return
            }
        }
        guard let desktop = store.desktopBridge,
              let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else {
            store.showToast(OrbitL10n.tr("Unable to open file in external editor"), style: .warning)
            return
        }
        let cwd = store.activeCwd
        Task { @MainActor in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.openLocalFileExternally(hostId: hostId, cwd: cwd, rawPath: relativePath)
                }
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func revealInFinder(relativePath: String) {
        guard isLocalHost else { return }
        let absPath = OrbitMacFilesExplorerTreeLogic.absolutePath(
            for: relativePath,
            cwd: store.activeCwd,
            expandTilde: true
        )
        if !OrbitExternalEditorService.revealInFinder(absPath) {
            store.showToast(OrbitL10n.tr("File not found on local disk"), style: .warning)
        }
    }

    private func refreshWorkspaceFiles() {
        guard !isRefreshing else { return }
        isRefreshing = true
        store.ensureWorkspaceFilesLoaded(force: true)
        Task { @MainActor in
            await store.refreshGitReview(staged: false)
            isRefreshing = false
            rebuildTreeAndRows(autoExpandTopLevel: false)
        }
    }

    private func beginInlineAction(_ action: OrbitExplorerInlineAction) {
        inlineErrorText = nil
        inlineAction = action
        switch action {
        case let .createFile(parentDir):
            inlineDraftText = parentDir.isEmpty ? "" : "\(parentDir)/"
        case let .createFolder(parentDir):
            inlineDraftText = parentDir.isEmpty ? "" : "\(parentDir)/"
        case let .rename(oldPath, _):
            inlineDraftText = oldPath
        }
        inlineFieldFocused = true
    }

    private func cancelInlineAction() {
        inlineAction = nil
        inlineDraftText = ""
        inlineErrorText = nil
    }

    private func commitInlineAction() {
        guard let action = inlineAction, !isMutatingEntry else { return }
        guard let validated = OrbitMacFilesExplorerTreeLogic.validateRelativeEntryPath(inlineDraftText) else {
            inlineErrorText = OrbitL10n.tr("Invalid relative path (cannot be empty, absolute, or contain .. / .git)")
            return
        }
        isMutatingEntry = true
        inlineErrorText = nil

        Task { @MainActor in
            defer { isMutatingEntry = false }
            switch action {
            case .createFile:
                let ok = await store.createWorkspaceFileOrFolder(relativePath: validated, isDirectory: false)
                if ok {
                    expandAncestors(of: validated)
                    cancelInlineAction()
                    openFileInEditor(validated)
                } else {
                    inlineErrorText = OrbitL10n.tr("Could not create file")
                }

            case .createFolder:
                let ok = await store.createWorkspaceFileOrFolder(relativePath: validated, isDirectory: true)
                if ok {
                    createdEmptyDirs.insert(validated)
                    expandAncestors(of: validated)
                    expandedDirs.insert(validated)
                    selectedDirectoryPath = validated
                    rebuildTreeAndRows(autoExpandTopLevel: false)
                    cancelInlineAction()
                } else {
                    inlineErrorText = OrbitL10n.tr("Could not create folder")
                }

            case let .rename(oldPath, isDirectory):
                guard validated != oldPath else {
                    cancelInlineAction()
                    return
                }
                let ok = await store.renameWorkspaceEntry(oldPath: oldPath, newPath: validated)
                if ok {
                    remapStateAfterRename(oldPath: oldPath, newPath: validated, isDirectory: isDirectory)
                    rebuildTreeAndRows(autoExpandTopLevel: false)
                    cancelInlineAction()
                } else {
                    inlineErrorText = OrbitL10n.tr("Could not rename entry")
                }
            }
        }
    }

    private func expandAncestors(of path: String) {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count > 1 else { return }
        var acc = ""
        for idx in 0..<(parts.count - 1) {
            acc = acc.isEmpty ? parts[idx] : "\(acc)/\(parts[idx])"
            expandedDirs.insert(acc)
        }
    }

    private func remapStateAfterRename(oldPath: String, newPath: String, isDirectory: Bool) {
        let keyPrefix = "\(activeHostId)::\(store.activeCwd)::"
        if isDirectory {
            let oldDirPrefix = "\(oldPath)/"
            let newDirPrefix = "\(newPath)/"

            func remapDescendantPath(_ candidate: String) -> String? {
                if candidate == oldPath {
                    return newPath
                }
                if candidate.hasPrefix(oldDirPrefix) {
                    return "\(newDirPrefix)\(candidate.dropFirst(oldDirPrefix.count))"
                }
                return nil
            }

            createdEmptyDirs = Set(createdEmptyDirs.map { remapDescendantPath($0) ?? $0 })
            expandedDirs = Set(expandedDirs.map { remapDescendantPath($0) ?? $0 })
            expandAncestors(of: newPath)
            if let sel = selectedDirectoryPath, let mappedSel = remapDescendantPath(sel) {
                selectedDirectoryPath = mappedSel
            }

            let oldDraftPrefix = "\(keyPrefix)\(oldDirPrefix)"
            let newDraftPrefix = "\(keyPrefix)\(newDirPrefix)"
            for key in Array(store.ui.dirtyFileDraftsByKey.keys) where key.hasPrefix(oldDraftPrefix) {
                if let draft = store.ui.dirtyFileDraftsByKey.removeValue(forKey: key) {
                    let remappedKey = "\(newDraftPrefix)\(key.dropFirst(oldDraftPrefix.count))"
                    store.ui.dirtyFileDraftsByKey[remappedKey] = draft
                }
            }
            for key in Array(store.ui.staleFileKeys) where key.hasPrefix(oldDraftPrefix) {
                store.ui.staleFileKeys.remove(key)
                store.ui.staleFileKeys.insert("\(newDraftPrefix)\(key.dropFirst(oldDraftPrefix.count))")
            }

            let previousActiveTabId = store.sidePanel.activeTab?.id
            let affectedTabs = store.sidePanel.tabs.filter { tab in
                tab.kind == .fileViewer && (tab.targetId?.hasPrefix(oldDirPrefix) == true)
            }
            for tab in affectedTabs {
                guard let oldTarget = tab.targetId else { continue }
                let newTarget = "\(newDirPrefix)\(oldTarget.dropFirst(oldDirPrefix.count))"
                let wasActive = tab.id == previousActiveTabId
                store.sidePanel.closeTab(id: tab.id)
                let title = OrbitPathLogic.basename(newTarget)
                let remappedTab = OrbitSidePanelTab(
                    id: "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(newTarget)",
                    kind: .fileViewer,
                    title: title.isEmpty ? newTarget : title,
                    targetId: newTarget,
                    focusLine: tab.focusLine,
                    focusEndLine: tab.focusEndLine,
                    focusColumn: tab.focusColumn,
                    focusNonce: tab.focusNonce
                )
                store.sidePanel.openTab(remappedTab, activate: wasActive)
            }
        } else {
            let oldKey = "\(keyPrefix)\(oldPath)"
            let newKey = "\(keyPrefix)\(newPath)"
            if let draft = store.ui.dirtyFileDraftsByKey.removeValue(forKey: oldKey) {
                store.ui.dirtyFileDraftsByKey[newKey] = draft
            }
            let oldTabId = "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(oldPath)"
            if let existing = store.sidePanel.tabs.first(where: { $0.id == oldTabId }) {
                let wasActive = store.sidePanel.activeTab?.id == oldTabId
                store.sidePanel.closeTab(id: oldTabId)
                let title = OrbitPathLogic.basename(newPath)
                let remappedTab = OrbitSidePanelTab(
                    id: "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(newPath)",
                    kind: .fileViewer,
                    title: title.isEmpty ? newPath : title,
                    targetId: newPath,
                    focusLine: existing.focusLine,
                    focusEndLine: existing.focusEndLine,
                    focusColumn: existing.focusColumn,
                    focusNonce: existing.focusNonce
                )
                store.sidePanel.openTab(remappedTab, activate: wasActive)
            }
        }
    }

    private func confirmAndDelete(_ row: OrbitFileExplorerRow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = row.isDirectory
            ? OrbitL10n.fmt("Delete folder \"%@\"?", row.name)
            : OrbitL10n.fmt("Delete \"%@\"?", row.name)

        if row.isDirtyDraft {
            alert.informativeText = OrbitL10n.tr("This file has unsaved edits in Orbit. Deleting it permanently removes the file and discards unsaved changes.")
        } else {
            alert.informativeText = OrbitL10n.fmt("This will permanently remove %@ from the workspace.", row.path)
        }

        alert.addButton(withTitle: OrbitL10n.tr("Delete"))
        alert.addButton(withTitle: OrbitL10n.tr("Cancel"))
        if let destructive = alert.buttons.first {
            destructive.hasDestructiveAction = true
        }

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }

        Task { @MainActor in
            let ok = await store.deleteWorkspaceEntry(relativePath: row.path)
            guard ok else { return }

            let keyPrefix = "\(activeHostId)::\(store.activeCwd)::"
            if row.isDirectory {
                let deletedDirPrefix = "\(row.path)/"
                createdEmptyDirs = createdEmptyDirs.filter { $0 != row.path && !$0.hasPrefix(deletedDirPrefix) }
                expandedDirs = expandedDirs.filter { $0 != row.path && !$0.hasPrefix(deletedDirPrefix) }
                if let sel = selectedDirectoryPath, sel == row.path || sel.hasPrefix(deletedDirPrefix) {
                    selectedDirectoryPath = nil
                }
                let dirPrefix = "\(keyPrefix)\(deletedDirPrefix)"
                for key in Array(store.ui.dirtyFileDraftsByKey.keys) where key.hasPrefix(dirPrefix) {
                    store.ui.dirtyFileDraftsByKey.removeValue(forKey: key)
                }
                for tab in store.sidePanel.tabs where tab.kind == .fileViewer && (tab.targetId?.hasPrefix(deletedDirPrefix) == true) {
                    store.sidePanel.closeTab(id: tab.id)
                }
            } else {
                store.ui.dirtyFileDraftsByKey.removeValue(forKey: "\(keyPrefix)\(row.path)")
                let tabId = "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(row.path)"
                if store.sidePanel.tabs.contains(where: { $0.id == tabId }) {
                    store.sidePanel.closeTab(id: tabId)
                }
            }

            await store.refreshGitReview(staged: false)
            rebuildTreeAndRows(autoExpandTopLevel: false)
        }
    }
}
