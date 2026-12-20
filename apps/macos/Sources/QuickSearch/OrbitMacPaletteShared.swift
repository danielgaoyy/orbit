import AppKit
import Foundation
import SwiftUI

// MARK: - Shared Command Palette (`⌘K`) & Quick Open (`⌘P`) Actions, Helpers & Search Field

public enum OrbitMacPaletteAction: Equatable, Sendable {
    case newSession
    case toggleSidebar
    case toggleInspector
    case openSettings
    case refreshFleet
    case selectSession(hostId: String, agentId: String)
    case selectHost(hostId: String)
}

enum OrbitMacPaletteHelpers {
    private static let quickOpenRecentsKey = "orbit.macos.quickOpenRecents.v1"

    /// Boosts exact, prefix, and word-boundary prefix matches so typing `"settings"`, `"terminal"`,
    /// or a filename immediately promotes the matching target above weaker substring matches.
    static func titleExactOrPrefixBoost(query: String, title: String, isCommand: Bool) -> Int {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty, !t.isEmpty else { return 0 }

        let cmdBonus = isCommand ? 130 : 0
        if t == q {
            return 340 + cmdBonus
        }
        if t.hasPrefix(q) {
            return 230 + cmdBonus
        }
        let words = t.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains(where: { $0 == q }) {
            return 210 + cmdBonus
        }
        if words.contains(where: { $0.hasPrefix(q) }) {
            return 145 + (isCommand ? 85 : 0)
        }
        return 0
    }

    /// Extracts a fuzzy search needle and optional 1-based line number from queries like
    /// `#OrbitMacAppStore.swift:120`, `src/main.rs:42:8`, or `README.md#L15`.
    static func parseFileQueryAndLine(_ raw: String) -> (query: String, line: Int?) {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while working.hasPrefix("#") {
            working.removeFirst()
        }
        working = working.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return ("", nil) }

        if let hashIdx = working.lastIndex(of: "#") {
            let tail = String(working[working.index(after: hashIdx)...]).uppercased()
            let base = String(working[..<hashIdx])
            if tail.hasPrefix("L"), let num = Int(tail.dropFirst()), num > 0 {
                return (base, num)
            }
        }

        let parts = working.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 2, let lastNum = Int(parts[parts.count - 1]), lastNum > 0 {
            if parts.count >= 3, let prevNum = Int(parts[parts.count - 2]), prevNum > 0 {
                let prefix = parts.dropLast(2).joined(separator: ":")
                if !prefix.isEmpty {
                    return (prefix, prevNum)
                }
            } else {
                let prefix = parts.dropLast(1).joined(separator: ":")
                if !prefix.isEmpty {
                    return (prefix, lastNum)
                }
            }
        }
        return (working, nil)
    }

    /// Selects the top `limit` workspace files for an empty query in O(N) without sorting 10k+ paths
    /// on `@MainActor`: prioritizes MRU Quick Open recents, then git-modified paths, then prefix order.
    static func selectTopEmptyQueryFiles(
        files: [String],
        recents: [String],
        gitStatus: [String: String],
        limit: Int
    ) -> [String] {
        guard limit > 0, !files.isEmpty else { return [] }
        var picked: [String] = []
        picked.reserveCapacity(min(limit, files.count))
        var pickedSet = Set<String>()

        if !recents.isEmpty {
            let fileSet = Set(files)
            for recent in recents where fileSet.contains(recent) {
                if pickedSet.insert(recent).inserted {
                    picked.append(recent)
                    if picked.count >= limit {
                        return picked
                    }
                }
            }
        }

        if !gitStatus.isEmpty {
            for path in files where gitStatus[path] != nil {
                if pickedSet.insert(path).inserted {
                    picked.append(path)
                    if picked.count >= limit {
                        return picked
                    }
                }
            }
        }

        for path in files {
            if pickedSet.insert(path).inserted {
                picked.append(path)
                if picked.count >= limit {
                    return picked
                }
            }
        }
        return picked
    }

    /// Resolves scoped workspace files for the current active host & cwd (working in both conversation
    /// and Draft modes), falling back to `store.activeWorkspaceFiles`.
    @MainActor
    static func resolvedWorkspaceFiles(store: OrbitMacAppStore) -> [String] {
        let hostId = store.activeInspectorScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
        let scoped = store.workspaceFiles(hostId: hostId, cwd: store.activeCwd)
        return scoped.isEmpty ? store.activeWorkspaceFiles : scoped
    }

    /// Requests scoped workspace file indexing for the current active host & cwd.
    @MainActor
    static func requestActiveWorkspaceFiles(store: OrbitMacAppStore) {
        let hostId = store.activeInspectorScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
        store.requestWorkspaceFiles(hostId: hostId, cwd: store.activeCwd)
        store.ensureWorkspaceFilesLoaded()
    }

    static func fileSymbol(for path: String) -> String {
        let ext = OrbitPathLogic.pathExtension(path).lowercased()
        switch ext {
        case "swift":
            return "swift"
        case "rs", "c", "cc", "cpp", "h", "hpp", "m", "mm", "go", "java", "kt", "zig":
            return "chevron.left.forwardslash.chevron.right"
        case "ts", "tsx", "js", "jsx", "mjs", "cjs", "vue", "svelte":
            return "curlybraces"
        case "py", "rb", "lua", "php":
            return "terminal"
        case "sh", "bash", "zsh", "fish":
            return "apple.terminal"
        case "json", "toml", "yaml", "yml", "plist", "xml", "env", "ini":
            return "doc.badge.gearshape"
        case "md", "mdx", "txt", "rst":
            return "doc.richtext"
        case "css", "scss", "less", "html", "htm":
            return "globe"
        case "sql", "sqlite", "db":
            return "cylinder.split.1x2"
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "icns", "heic":
            return "photo"
        case "pdf":
            return "doc.text.fill"
        case "lock":
            return "lock.doc"
        default:
            let base = OrbitPathLogic.basename(path).lowercased()
            if base == "dockerfile" || base.hasPrefix("dockerfile.") {
                return "shippingbox"
            }
            if base == "makefile" || base == "justfile" {
                return "hammer"
            }
            return "doc.text"
        }
    }

    static func attributedFuzzyText(
        _ text: String,
        indices: [Int]?,
        palette: OrbitPalette,
        baseColor: Color,
        baseWeight: Font.Weight,
        fontSize: CGFloat,
        monospaced: Bool = false
    ) -> AttributedString {
        let segments = OrbitFuzzyMatcher.splitHighlightSegments(text, indices: indices)
        let design: Font.Design = monospaced ? .monospaced : .default
        var out = AttributedString()
        for segment in segments where !segment.text.isEmpty {
            var piece = AttributedString(segment.text)
            if segment.matched {
                piece.swiftUI.foregroundColor = palette.fgPrimary
                piece.swiftUI.font = .system(size: fontSize, weight: .bold, design: design)
                piece.swiftUI.backgroundColor = palette.accentSky.opacity(palette.isDark ? 0.24 : 0.16)
            } else {
                piece.swiftUI.foregroundColor = baseColor
                piece.swiftUI.font = .system(size: fontSize, weight: baseWeight, design: design)
            }
            out.append(piece)
        }
        return out
    }

    /// Parses SQLite FTS5 `<mark>...</mark>` snippets into styled SwiftUI `AttributedString`.
    static func attributedMarkedSnippet(
        _ rawSnippet: String,
        palette: OrbitPalette,
        fontSize: CGFloat = 11
    ) -> AttributedString {
        let cleaned = rawSnippet
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return AttributedString() }

        var result = AttributedString()
        var cursor = cleaned.startIndex
        let openTag = "<mark>"
        let closeTag = "</mark>"

        while cursor < cleaned.endIndex {
            guard let openRange = cleaned.range(of: openTag, options: .caseInsensitive, range: cursor..<cleaned.endIndex) else {
                let tail = String(cleaned[cursor...])
                var piece = AttributedString(tail)
                piece.swiftUI.foregroundColor = palette.fgMuted
                piece.swiftUI.font = .system(size: fontSize, weight: .regular)
                result.append(piece)
                break
            }

            if openRange.lowerBound > cursor {
                let before = String(cleaned[cursor..<openRange.lowerBound])
                var piece = AttributedString(before)
                piece.swiftUI.foregroundColor = palette.fgMuted
                piece.swiftUI.font = .system(size: fontSize, weight: .regular)
                result.append(piece)
            }

            let contentStart = openRange.upperBound
            if let closeRange = cleaned.range(of: closeTag, options: .caseInsensitive, range: contentStart..<cleaned.endIndex) {
                let marked = String(cleaned[contentStart..<closeRange.lowerBound])
                var piece = AttributedString(marked)
                piece.swiftUI.foregroundColor = palette.fgPrimary
                piece.swiftUI.font = .system(size: fontSize, weight: .semibold)
                piece.swiftUI.backgroundColor = palette.warning.opacity(palette.isDark ? 0.28 : 0.20)
                result.append(piece)
                cursor = closeRange.upperBound
            } else {
                let rest = String(cleaned[contentStart...])
                var piece = AttributedString(rest)
                piece.swiftUI.foregroundColor = palette.fgPrimary
                piece.swiftUI.font = .system(size: fontSize, weight: .semibold)
                result.append(piece)
                break
            }
        }
        return result
    }

    static func relativeTimestamp(from rfc3339: String) -> String? {
        guard let epochSec = OrbitMacSidebarPresentation.parseRfc3339EpochSec(rfc3339) else {
            return nil
        }
        let formatted = OrbitMacSidebarPresentation.formatCompactRelativeTime(
            epochSec: epochSec,
            nowEpochSec: Date().timeIntervalSince1970
        )
        return formatted.isEmpty ? nil : formatted
    }

    static func loadPaletteRecents() -> [String] {
        UserDefaults.standard.stringArray(forKey: OrbitFuzzyMatcher.paletteRecentsStorageKey) ?? []
    }

    static func recordPaletteRecent(id: String) -> [String] {
        let updated = OrbitFuzzyMatcher.recordPaletteRecent(id: id, existing: loadPaletteRecents())
        UserDefaults.standard.set(updated, forKey: OrbitFuzzyMatcher.paletteRecentsStorageKey)
        return updated
    }

    static func loadQuickOpenRecents() -> [String] {
        UserDefaults.standard.stringArray(forKey: quickOpenRecentsKey) ?? []
    }

    static func recordQuickOpenRecent(path: String) -> [String] {
        let updated = OrbitFuzzyMatcher.recordPaletteRecent(
            id: path,
            existing: loadQuickOpenRecents(),
            maxEntries: 16
        )
        UserDefaults.standard.set(updated, forKey: quickOpenRecentsKey)
        return updated
    }

    static func gitStatusMap(from review: FfiGitReview?) -> [String: String] {
        guard let files = review?.changedFiles, !files.isEmpty else { return [:] }
        var map: [String: String] = Dictionary(minimumCapacity: files.count)
        for entry in files {
            let trimmed = entry.status.trimmingCharacters(in: .whitespacesAndNewlines)
            map[entry.path] = entry.untracked ? "?" : (trimmed.isEmpty ? "M" : trimmed)
        }
        return map
    }

    static func gitStatusColor(_ badge: String, palette: OrbitPalette) -> Color {
        switch badge.uppercased() {
        case "A", "?", "??": return palette.added
        case "D": return palette.removed
        case "M", "R": return palette.warning
        default: return palette.fgMuted
        }
    }

    static func anchoredOrigin(for panelSize: NSSize, in parentWindow: NSWindow?) -> NSPoint {
        if let parent = parentWindow, let screen = parent.screen ?? NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let parentFrame = parent.frame
            let rawX = parentFrame.midX - panelSize.width * 0.5
            let rawY = parentFrame.minY + parentFrame.height * 0.66 - panelSize.height * 0.5
            let clampedX = min(max(rawX, visible.minX + 16), visible.maxX - panelSize.width - 16)
            let clampedY = min(max(rawY, visible.minY + 24), visible.maxY - panelSize.height - 24)
            return NSPoint(x: clampedX, y: clampedY)
        }
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let x = visible.midX - panelSize.width * 0.5
            let y = visible.minY + visible.height * 0.62 - panelSize.height * 0.5
            return NSPoint(x: x, y: y)
        }
        return .zero
    }

    /// Opens a workspace file in the Inspector File Viewer (working seamlessly across active
    /// conversations and Draft mode while clearing `isLaunchpadActive`), falling back to the
    /// external editor only when no Inspector scope is active (e.g., Automations panel).
    @MainActor
    static func openFileInInspector(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences? = nil,
        path: String,
        line: Int?
    ) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let scope = store.activeInspectorScope {
            let linkTarget: String = {
                if let line, line > 0 {
                    return "\(trimmed)#L\(line)"
                }
                return trimmed
            }()
            store.openStageLink(linkTarget, in: scope, cwd: store.activeCwd)
            return
        }

        if store.isActiveHostLocal {
            let resolvedPath: String = {
                if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
                    return (trimmed as NSString).expandingTildeInPath
                }
                let cwd = (store.activeCwd as NSString).expandingTildeInPath
                return (cwd as NSString).appendingPathComponent(trimmed)
            }()
            if OrbitExternalEditorService.open(
                path: resolvedPath,
                line: line,
                preferredEditorId: preferences?.preferredExternalEditor
            ) {
                return
            }
        }

        store.showToast(OrbitL10n.tr("Select a conversation to open files in the Inspector"), style: .info)
    }
}

// MARK: - AppKit NSTextField Bridge (`↑` / `↓` / `↵` / `Esc` with CJK IME Safety)

struct OrbitMacPaletteSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isDark: Bool
    let focusNonce: Int
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15, weight: .regular)
        field.placeholderString = placeholder
        field.textColor = NSColor((isDark ? OrbitPalette.raycastObsidian : OrbitPalette.light).fgPrimary)
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        field.textColor = NSColor((isDark ? OrbitPalette.raycastObsidian : OrbitPalette.light).fgPrimary)
        if field.stringValue != text {
            field.stringValue = text
            if let editor = field.currentEditor() {
                editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            }
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
                if let editor = field.currentEditor() {
                    editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: OrbitMacPaletteSearchField
        weak var field: NSTextField?
        var lastFocusNonce: Int = 0

        init(parent: OrbitMacPaletteSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onMoveUp()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onMoveDown()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}
