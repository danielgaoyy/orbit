import AppKit
import Foundation
import SwiftUI

// MARK: - Raycast-Inspired Floating Glass Command Palette (`⌘K`) & Quick Open (`⌘P`)

public enum OrbitMacPaletteAction: Equatable, Sendable {
    case newSession
    case toggleSidebar
    case toggleInspector
    case openSettings
    case refreshFleet
    case selectSession(hostId: String, agentId: String)
    case selectHost(hostId: String)
}

// MARK: - Shared Palette Helpers (File Symbols, Highlighting, `:line` Parsing, Relative Time)

enum OrbitMacPaletteHelpers {
    private static let quickOpenRecentsKey = "orbit.macos.quickOpenRecents.v1"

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

    @MainActor
    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    @MainActor
    private static let isoFormatterPlain: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt
    }()

    @MainActor
    static func relativeTimestamp(from rfc3339: String) -> String? {
        guard !rfc3339.isEmpty else { return nil }
        let date = isoFormatterWithFractional.date(from: rfc3339) ?? isoFormatterPlain.date(from: rfc3339)
        guard let date else { return nil }
        let delta = max(0, Int(Date().timeIntervalSince(date)))
        if delta < 60 { return OrbitL10n.tr("now") }
        if delta < 3600 { return "\(delta / 60)m" }
        if delta < 86_400 { return "\(delta / 3600)h" }
        if delta < 86_400 * 30 { return "\(delta / 86_400)d" }
        return "\(delta / (86_400 * 30))mo"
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

    @MainActor
    static func openFileInInspector(store: OrbitMacAppStore, path: String, line: Int?) {
        guard !path.isEmpty else { return }
        if let scope = store.activeScope {
            let tabId = "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(path)"
            let nonce = UInt64(max(1, Int64(Date().timeIntervalSince1970 * 1000)))
            store.sidePanel.openTab(
                OrbitSidePanelTab(
                    id: tabId,
                    kind: .fileViewer,
                    title: OrbitPathLogic.basename(path),
                    targetId: path,
                    focusLine: line,
                    focusNonce: nonce
                ),
                in: scope
            )
            Task { @MainActor in
                await store.refreshActiveInspectorContent(targetKind: .fileViewer)
            }
        } else {
            store.showToast(OrbitL10n.tr("Select a conversation to open files in the Inspector"), style: .info)
        }
    }
}

// MARK: - Command Palette Panel (`⌘K`)

@MainActor
public final class OrbitMacCommandPalettePanel: NSPanel {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onAction: (OrbitMacPaletteAction) -> Void
    private var openNonce: Int = 0
    private var initialPrefix: String = ""
    private weak var lastParentWindow: NSWindow?
    private var quickOpenPanel: OrbitMacQuickOpenPanel?
    private let visualEffectView: NSVisualEffectView
    private var hostingView: NSHostingView<OrbitMacCommandPaletteContentView>?
    private var isOrderingOut: Bool = false

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onAction: @escaping (OrbitMacPaletteAction) -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.onAction = onAction

        let panelRect = NSRect(x: 0, y: 0, width: 660, height: 470)
        let visualEffect = NSVisualEffectView(frame: panelRect)
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        // Start `.inactive` while hidden and toggle `.active` on present so hidden panels cost zero blur.
        visualEffect.state = .inactive
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 16
        visualEffect.layer?.masksToBounds = true
        self.visualEffectView = visualEffect

        super.init(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = visualEffect
    }

    public func presentCentered() {
        present(in: NSApp.keyWindow ?? NSApp.mainWindow, initialPrefix: "")
    }

    public func present(in parentWindow: NSWindow?, initialPrefix: String = "") {
        self.lastParentWindow = parentWindow
        self.initialPrefix = initialPrefix
        openNonce &+= 1
        visualEffectView.state = .active
        mountHostingViewIfNeeded()
        let origin = OrbitMacPaletteHelpers.anchoredOrigin(for: frame.size, in: parentWindow)
        if origin != .zero {
            setFrameOrigin(origin)
        } else {
            center()
        }
        makeKeyAndOrderFront(nil)
    }

    public func dismiss() {
        orderOut(nil)
    }

    public override func orderOut(_ sender: Any?) {
        guard !isOrderingOut else { return }
        isOrderingOut = true
        defer { isOrderingOut = false }
        // End NSTextField editing BEFORE ordering out so `resignKey()` never tears down re-entrantly.
        if firstResponder != nil {
            makeFirstResponder(nil)
        }
        visualEffectView.state = .inactive
        super.orderOut(sender)
        // Tear down SwiftUI hierarchy while hidden so background fleet updates cost 0 CPU/RAM.
        hostingView?.removeFromSuperview()
        hostingView = nil
    }

    private func mountHostingViewIfNeeded() {
        if let existing = hostingView {
            existing.removeFromSuperview()
            hostingView = nil
        }
        let content = NSHostingView(rootView: makeContentView())
        content.sizingOptions = []
        content.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
            content.topAnchor.constraint(equalTo: visualEffectView.topAnchor),
            content.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor),
        ])
        hostingView = content
    }

    public override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    public override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }

    private func openQuickOpenPanelFromPalette() {
        let parent = lastParentWindow ?? NSApp.mainWindow
        orderOut(nil)
        let panel = quickOpenPanel ?? OrbitMacQuickOpenPanel(store: store) { [weak self] path, line in
            guard let self else { return }
            OrbitMacPaletteHelpers.openFileInInspector(store: self.store, path: path, line: line)
        }
        quickOpenPanel = panel
        panel.present(in: parent)
    }

    private func makeContentView() -> OrbitMacCommandPaletteContentView {
        OrbitMacCommandPaletteContentView(
            store: store,
            preferences: preferences,
            openNonce: openNonce,
            initialPrefix: initialPrefix,
            onPaletteAction: { [weak self] action in
                self?.orderOut(nil)
                self?.onAction(action)
            },
            onOpenQuickOpen: { [weak self] in
                self?.openQuickOpenPanelFromPalette()
            },
            onDismiss: { [weak self] in
                self?.orderOut(nil)
            }
        )
    }
}

// MARK: - AppKit NSTextField Bridge (`↑` / `↓` / `↵` / `Esc`)

private struct OrbitMacPaletteSearchField: NSViewRepresentable {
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
        field.textColor = isDark ? .orbitHex("#F3F4F8") : .orbitHex("#14161D")
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        field.textColor = isDark ? .orbitHex("#F3F4F8") : .orbitHex("#14161D")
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

// MARK: - Command Palette Models & Sections

private enum OrbitMacPaletteMode: String, CaseIterable, Equatable {
    case all
    case commands
    case sessions
    case files

    var prefix: String {
        switch self {
        case .all: return ""
        case .commands: return ">"
        case .sessions: return "@"
        case .files: return "#"
        }
    }

    var pillLabel: String {
        switch self {
        case .all: return OrbitL10n.tr("All")
        case .commands: return "> " + OrbitL10n.tr("Commands")
        case .sessions: return "@ " + OrbitL10n.tr("Sessions")
        case .files: return "# " + OrbitL10n.tr("Files")
        }
    }

    var placeholder: String {
        switch self {
        case .all: return OrbitL10n.tr("Search conversations, files, messages, or commands…")
        case .commands: return OrbitL10n.tr("Run a command, script, or external editor…")
        case .sessions: return OrbitL10n.tr("Jump to a conversation, archived thread, or host…")
        case .files: return OrbitL10n.tr("Open workspace file (supports path:line)…")
        }
    }

    static func parse(_ raw: String) -> (mode: OrbitMacPaletteMode, body: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(">") {
            return (.commands, String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        if trimmed.hasPrefix("@") {
            return (.sessions, String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        if trimmed.hasPrefix("#") {
            return (.files, String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        return (.all, trimmed)
    }
}

private enum OrbitMacPaletteSectionKind: String, Hashable {
    case recent
    case needsApproval
    case conversations
    case workspaceFiles
    case messages
    case commands
    case hosts
    case archived

    var title: String {
        switch self {
        case .recent: return OrbitL10n.tr("Recent")
        case .needsApproval: return OrbitL10n.tr("Needs Approval")
        case .conversations: return OrbitL10n.tr("Conversations")
        case .workspaceFiles: return OrbitL10n.tr("Workspace Files")
        case .messages: return OrbitL10n.tr("Messages")
        case .commands: return OrbitL10n.tr("Commands")
        case .hosts: return OrbitL10n.tr("Hosts")
        case .archived: return OrbitL10n.tr("Archived")
        }
    }
}

private enum OrbitMacPaletteExecution: Equatable {
    case delegateAction(OrbitMacPaletteAction)
    case toggleOverview
    case openWorkspaceDirectory
    case nextAttention
    case quickOpenFile
    case openInspectorTab(OrbitSidePanelTabKind, String)
    case openWorktreeHandoff
    case openExportTranscript
    case openCopyCodeBlocks
    case openPairingQr
    case openArchivedSheet
    case restartLocalDaemon
    case openSettingsSection(OrbitMacSettingsSection)
    case openAutomations
    case openPersonalAgent
    case switchTheme(OrbitAppearanceMode)
    case forkConversation(worktree: Bool)
    case cyclePermissionMode
    case toggleFastMode
    case stepWorkspaceSession(Int)
    case reopenClosedInspectorTab
    case addProjectFolder
    case toggleEnterToSend
    case reconnectActiveHost
    case openOnboarding
    case checkForUpdates
    case undoLastArchive
    case openExternalEditor(FfiExternalEditorKind?, String?, URL?, String)
    case toggleWorkspaceScript(name: String, isRunning: Bool)
    case openWorkspaceFile(path: String, line: Int?)
    case jumpToMessage(hostId: String, agentId: String, seq: UInt64)
    case unarchiveAndOpen(hostId: String, agentId: String)
}

private struct OrbitMacPaletteRow: Identifiable, Equatable {
    let id: String
    let section: OrbitMacPaletteSectionKind
    let title: String
    let subtitle: String
    let keywords: String
    let icon: String
    let provider: FfiProviderKind?
    let shortcutHint: String?
    let badgeText: String?
    let badgeTone: BadgeTone
    let isAttention: Bool
    let markedSnippet: String?
    let execution: OrbitMacPaletteExecution
    var titleMatchIndices: [Int]? = nil
    var subtitleMatchIndices: [Int]? = nil
    var score: Int = 0

    enum BadgeTone: Equatable {
        case neutral
        case warning
        case success
        case danger
        case info
    }
}

private struct OrbitMacPaletteSectionGroup: Identifiable, Equatable {
    let kind: OrbitMacPaletteSectionKind
    let rows: [OrbitMacPaletteRow]
    var id: String { kind.rawValue }
}

private struct OrbitMacDetectedExternalEditor: Equatable, Sendable {
    let id: String
    let label: String
    let ffiKind: FfiExternalEditorKind?
    let bundleId: String?
    let appURL: URL?
}

@MainActor
private enum OrbitMacPaletteEditorCache {
    private static var cached: [OrbitMacDetectedExternalEditor] = []
    private static var lastLoadedAt: Date?
    private static let ttlSeconds: TimeInterval = 60

    static var snapshot: [OrbitMacDetectedExternalEditor] { cached }

    static var isFresh: Bool {
        guard let lastLoadedAt, !cached.isEmpty else { return false }
        return Date().timeIntervalSince(lastLoadedAt) < ttlSeconds
    }

    static func update(_ editors: [OrbitMacDetectedExternalEditor]) {
        cached = editors
        lastLoadedAt = Date()
    }
}

// MARK: - Command Palette Content View

private struct OrbitMacCommandPaletteContentView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let openNonce: Int
    let initialPrefix: String
    let onPaletteAction: (OrbitMacPaletteAction) -> Void
    let onOpenQuickOpen: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String
    @State private var selectedIndex: Int = 0
    @State private var recents: [String] = OrbitMacPaletteHelpers.loadPaletteRecents()
    @State private var externalEditors: [OrbitMacDetectedExternalEditor] = OrbitMacPaletteEditorCache.snapshot
    @State private var messageHits: [FfiConversationSearchHit] = []
    @State private var isSearchingMessages: Bool = false
    @State private var ftsSearchTask: Task<Void, Never>?
    @State private var editorLoadTask: Task<Void, Never>?
    @State private var sections: [OrbitMacPaletteSectionGroup] = []
    @State private var flatRows: [OrbitMacPaletteRow] = []

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        openNonce: Int,
        initialPrefix: String,
        onPaletteAction: @escaping (OrbitMacPaletteAction) -> Void,
        onOpenQuickOpen: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.openNonce = openNonce
        self.initialPrefix = initialPrefix
        self.onPaletteAction = onPaletteAction
        self.onOpenQuickOpen = onOpenQuickOpen
        self.onDismiss = onDismiss
        self._query = State(initialValue: initialPrefix)
    }

    private var parsedQuery: (mode: OrbitMacPaletteMode, body: String) {
        OrbitMacPaletteMode.parse(query)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let parsed = parsedQuery
        let rows = flatRows
        let selectedRowId = rows.indices.contains(selectedIndex) ? rows[selectedIndex].id : nil

        VStack(spacing: 0) {
            // Search input header
            HStack(spacing: 10) {
                Image(systemName: leadingSearchIcon(for: parsed.mode))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(parsed.mode == .all ? palette.fgMuted : palette.accentSky)
                    .frame(width: 18)

                OrbitMacPaletteSearchField(
                    text: $query,
                    placeholder: parsed.mode.placeholder,
                    isDark: palette.isDark,
                    focusNonce: openNonce,
                    onMoveUp: {
                        guard !rows.isEmpty else { return }
                        selectedIndex = (selectedIndex - 1 + rows.count) % rows.count
                    },
                    onMoveDown: {
                        guard !rows.isEmpty else { return }
                        selectedIndex = (selectedIndex + 1) % rows.count
                    },
                    onSubmit: {
                        if rows.indices.contains(selectedIndex) {
                            execute(rows[selectedIndex])
                        }
                    },
                    onCancel: onDismiss
                )
                .frame(height: 24)

                if isSearchingMessages {
                    ProgressView()
                        .controlSize(.mini)
                }

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                    .help(OrbitL10n.tr("Clear search"))
                }

                OrbitMacKbdBadge("Esc", compact: true)
            }
            .padding(.horizontal, 16)
            .frame(height: 50)

            OrbitMacHairline()

            // Grouped results list
            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: isSearchingMessages ? "magnifyingglass" : "tray")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(
                        isSearchingMessages
                            ? OrbitL10n.tr("Searching conversations and messages…")
                            : OrbitL10n.tr("No matching results")
                    )
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(sections) { group in
                                sectionHeader(group.kind, count: group.rows.count, palette: palette)
                                VStack(spacing: 2) {
                                    ForEach(group.rows) { row in
                                        let isSelected = row.id == selectedRowId
                                        OrbitMacPaletteRowView(
                                            row: row,
                                            isSelected: isSelected,
                                            palette: palette,
                                            onSelect: { execute(row) }
                                        )
                                        .id(row.id)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: selectedIndex) { _, nextIdx in
                        if rows.indices.contains(nextIdx) {
                            proxy.scrollTo(rows[nextIdx].id, anchor: .center)
                        }
                    }
                }
            }

            OrbitMacHairline()

            // Footer with interactive prefix mode pills + keyboard hints
            HStack(spacing: 6) {
                ForEach(OrbitMacPaletteMode.allCases, id: \.rawValue) { mode in
                    let active = parsed.mode == mode
                    Button {
                        switchMode(to: mode)
                    } label: {
                        Text(mode.pillLabel)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? palette.fgPrimary : palette.fgMuted)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(active ? palette.activeRowFill : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(active ? palette.borderDefault : Color.clear, lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                }

                Spacer(minLength: 8)

                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge(keys: ["↑", "↓"], compact: true)
                        Text(OrbitL10n.tr("Navigate"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge("↵", compact: true)
                        Text(OrbitL10n.tr("Open"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    HStack(spacing: 4) {
                        OrbitMacKbdBadge("Esc", compact: true)
                        Text(OrbitL10n.tr("Close"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .environment(\.orbitPalette, palette)
        .onAppear {
            prepareOnOpen()
        }
        .onDisappear {
            ftsSearchTask?.cancel()
            ftsSearchTask = nil
            editorLoadTask?.cancel()
            editorLoadTask = nil
        }
        .onChange(of: openNonce) { _, _ in
            query = initialPrefix
            prepareOnOpen()
        }
        .onChange(of: query) { _, nextQuery in
            selectedIndex = 0
            let parsed = OrbitMacPaletteMode.parse(nextQuery)
            if parsed.mode == .files {
                store.ensureWorkspaceFilesLoaded()
            }
            scheduleMessageSearchIfNeeded(mode: parsed.mode, body: parsed.body)
            rebuildResults()
        }
        .onChange(of: store.fleet.sidebarSnapshotVersion) { _, _ in
            rebuildResults()
        }
        .onChange(of: store.fleet.hostsVersion) { _, _ in
            rebuildResults()
        }
        .onChange(of: store.workspaceFilesVersion) { _, _ in
            rebuildResults()
        }
        .onChange(of: store.activeWorkspaceScripts) { _, _ in
            rebuildResults()
        }
        .onChange(of: messageHits) { _, _ in
            rebuildResults()
        }
        .onChange(of: externalEditors) { _, _ in
            rebuildResults()
        }
    }

    private func leadingSearchIcon(for mode: OrbitMacPaletteMode) -> String {
        switch mode {
        case .all: return "magnifyingglass"
        case .commands: return "chevron.right"
        case .sessions: return "at"
        case .files: return "number"
        }
    }

    private func switchMode(to target: OrbitMacPaletteMode) {
        let current = parsedQuery
        if target == .all {
            query = current.body
        } else {
            query = current.body.isEmpty ? target.prefix : "\(target.prefix)\(current.body)"
        }
        if target == .files {
            store.ensureWorkspaceFilesLoaded()
        }
    }

    @ViewBuilder
    private func sectionHeader(_ kind: OrbitMacPaletteSectionKind, count: Int, palette: OrbitPalette) -> some View {
        HStack(spacing: 6) {
            if kind == .needsApproval {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
            }
            Text(kind.title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(kind == .needsApproval ? palette.warning : palette.fgFaint)
            Text("\(count)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgFaint)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 1)
    }

    private func prepareOnOpen() {
        recents = OrbitMacPaletteHelpers.loadPaletteRecents()
        selectedIndex = 0
        messageHits = []
        isSearchingMessages = false
        store.ensureWorkspaceFilesLoaded()
        rebuildResults()

        editorLoadTask?.cancel()
        editorLoadTask = Task { @MainActor in
            await loadExternalEditors()
        }
        if store.activeWorkspaceId != nil {
            Task { @MainActor in
                await store.refreshWorkspaceScripts()
            }
        }
        let parsed = OrbitMacPaletteMode.parse(query)
        scheduleMessageSearchIfNeeded(mode: parsed.mode, body: parsed.body)
    }

    private func loadExternalEditors() async {
        if OrbitMacPaletteEditorCache.isFresh {
            let cached = OrbitMacPaletteEditorCache.snapshot
            if externalEditors != cached {
                externalEditors = cached
            }
            return
        }

        let staleCached = OrbitMacPaletteEditorCache.snapshot
        if !staleCached.isEmpty && externalEditors.isEmpty {
            externalEditors = staleCached
        }

        let desktop = store.session?.desktop
        let ffiEditors: [FfiExternalEditorInfo] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            guard let desktop else { return [] }
            return (try? desktop.listExternalEditors()) ?? []
        }
        guard !Task.isCancelled else { return }

        let nativeBundleCandidates: [(label: String, bundleId: String)] = [
            ("Cursor", "com.todesktop.230313mzl4w4u92"),
            ("Visual Studio Code", "com.microsoft.VSCode"),
            ("Zed", "dev.zed.Zed"),
            ("Xcode", "com.apple.dt.Xcode"),
            ("Windsurf", "com.exafunction.windsurf"),
            ("Ghostty", "com.mitchellh.ghostty"),
            ("Finder", "com.apple.finder"),
        ]

        // Run LaunchServices app resolution off @MainActor so Command Palette open never blocks UI.
        let resolvedNative: [(label: String, bundleId: String, appURL: URL)] = await Task.detached(priority: .utility) {
            var found: [(label: String, bundleId: String, appURL: URL)] = []
            for candidate in nativeBundleCandidates {
                if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate.bundleId) {
                    found.append((candidate.label, candidate.bundleId, appURL))
                }
            }
            return found
        }.value
        guard !Task.isCancelled else { return }

        var result: [OrbitMacDetectedExternalEditor] = []
        var seenLabels = Set<String>()
        for editor in ffiEditors where editor.installed {
            let key = editor.label.lowercased()
            guard seenLabels.insert(key).inserted else { continue }
            result.append(
                OrbitMacDetectedExternalEditor(
                    id: "editor.ffi.\(key)",
                    label: editor.label,
                    ffiKind: editor.kind,
                    bundleId: nil,
                    appURL: nil
                )
            )
        }
        for native in resolvedNative {
            let key = native.label.lowercased()
            if seenLabels.contains(key) { continue }
            seenLabels.insert(key)
            result.append(
                OrbitMacDetectedExternalEditor(
                    id: "editor.mac.\(native.bundleId)",
                    label: native.label,
                    ffiKind: nil,
                    bundleId: native.bundleId,
                    appURL: native.appURL
                )
            )
        }

        OrbitMacPaletteEditorCache.update(result)
        if externalEditors != result {
            externalEditors = result
        }
    }

    private func scheduleMessageSearchIfNeeded(mode: OrbitMacPaletteMode, body: String) {
        ftsSearchTask?.cancel()
        ftsSearchTask = nil

        guard mode == .all || mode == .sessions else {
            messageHits = []
            isSearchingMessages = false
            return
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            messageHits = []
            isSearchingMessages = false
            return
        }

        isSearchingMessages = true
        ftsSearchTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let hits = await store.searchMessagesCombined(query: trimmed, limit: 16)
            guard !Task.isCancelled else { return }
            messageHits = hits
            isSearchingMessages = false
        }
    }

    // MARK: - Catalog Construction & Fuzzy Ranking

    private func shortcut(_ action: OrbitShortcutActionId) -> String {
        store.shortcuts.effectiveChord(for: action).macDisplayString
    }

    private func buildCommandRows() -> [OrbitMacPaletteRow] {
        let hasActiveScope = store.activeScope != nil
        var rows: [OrbitMacPaletteRow] = [
            OrbitMacPaletteRow(
                id: "cmd.new_conversation",
                section: .commands,
                title: OrbitL10n.tr("New Conversation"),
                subtitle: OrbitL10n.tr("Start a fresh agent conversation"),
                keywords: "new session thread draft create",
                icon: "square.and.pencil",
                provider: nil,
                shortcutHint: shortcut(.newConversation),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.newSession)
            ),
            OrbitMacPaletteRow(
                id: "cmd.toggle_sidebar",
                section: .commands,
                title: OrbitL10n.tr("Toggle Sidebar"),
                subtitle: OrbitL10n.tr("Show or hide the fleet navigation sidebar"),
                keywords: "sidebar left panel navigation",
                icon: "sidebar.left",
                provider: nil,
                shortcutHint: shortcut(.toggleSidebar),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.toggleSidebar)
            ),
            OrbitMacPaletteRow(
                id: "cmd.toggle_inspector",
                section: .commands,
                title: OrbitL10n.tr("Toggle Inspector"),
                subtitle: OrbitL10n.tr("Show or hide the right workbench side panel"),
                keywords: "inspector side panel right workbench",
                icon: "sidebar.right",
                provider: nil,
                shortcutHint: shortcut(.toggleSidePanel),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.toggleInspector)
            ),
            OrbitMacPaletteRow(
                id: "cmd.toggle_overview",
                section: .commands,
                title: OrbitL10n.tr("Toggle Overview"),
                subtitle: OrbitL10n.tr("Show or hide the live session Overview rail"),
                keywords: "overview hud subagents goals touched files",
                icon: "list.bullet.rectangle",
                provider: nil,
                shortcutHint: shortcut(.toggleOverviewHud),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .toggleOverview
            ),
            OrbitMacPaletteRow(
                id: "cmd.workspace_directory",
                section: .commands,
                title: OrbitL10n.tr("Open Workspace Directory"),
                subtitle: OrbitL10n.tr("Switch workspace peers or spawn a collaborator"),
                keywords: "directory peers workspace switcher collaborators",
                icon: "rectangle.stack",
                provider: nil,
                shortcutHint: shortcut(.openWorkspaceDirectory),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openWorkspaceDirectory
            ),
            OrbitMacPaletteRow(
                id: "cmd.next_attention",
                section: .commands,
                title: OrbitL10n.tr("Jump to Next Attention"),
                subtitle: OrbitL10n.tr("Focus the next conversation awaiting approval"),
                keywords: "approval attention permission triage next",
                icon: "exclamationmark.circle",
                provider: nil,
                shortcutHint: shortcut(.nextAttention),
                badgeText: store.fleet.totalPendingApprovals > 0 ? "\(store.fleet.totalPendingApprovals)" : nil,
                badgeTone: .warning,
                isAttention: store.fleet.totalPendingApprovals > 0,
                markedSnippet: nil,
                execution: .nextAttention
            ),
            OrbitMacPaletteRow(
                id: "cmd.quick_open_file",
                section: .commands,
                title: OrbitL10n.tr("Quick Open File"),
                subtitle: OrbitL10n.tr("Fuzzy-find any workspace file with path:line"),
                keywords: "file open quick jump line",
                icon: "doc.text.magnifyingglass",
                provider: nil,
                shortcutHint: shortcut(.quickOpenFile),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .quickOpenFile
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_review",
                section: .commands,
                title: OrbitL10n.tr("Open Review / Git Diff"),
                subtitle: OrbitL10n.tr("Inspect staged and unstaged changes in the Inspector"),
                keywords: "git diff review changes commit stage",
                icon: "arrow.left.arrow.right.square",
                provider: nil,
                shortcutHint: shortcut(.toggleDiff),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.review, OrbitL10n.tr("Review"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_files",
                section: .commands,
                title: OrbitL10n.tr("Open Files Explorer"),
                subtitle: OrbitL10n.tr("Browse workspace files in the right Inspector"),
                keywords: "files tree explorer directory workspace",
                icon: "folder",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.files, OrbitL10n.tr("Files"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_terminal",
                section: .commands,
                title: OrbitL10n.tr("Open Terminal"),
                subtitle: OrbitL10n.tr("Open interactive PTY terminal for this workspace"),
                keywords: "terminal shell pty ghostty console",
                icon: "terminal",
                provider: nil,
                shortcutHint: shortcut(.toggleTerminal),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.terminal, OrbitL10n.tr("Terminal"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_board",
                section: .commands,
                title: OrbitL10n.tr("Open Workspace Board"),
                subtitle: OrbitL10n.tr("View and edit shared BOARD.md mission status"),
                keywords: "board.md mission workspace collaboration notes",
                icon: "list.clipboard",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.board, OrbitL10n.tr("Board"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_scripts",
                section: .commands,
                title: OrbitL10n.tr("Open Workspace Scripts"),
                subtitle: OrbitL10n.tr("Manage orbit.json dev servers and tasks"),
                keywords: "scripts orbit.json services dev server run",
                icon: "play.rectangle",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.scripts, OrbitL10n.tr("Scripts"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_artifacts",
                section: .commands,
                title: OrbitL10n.tr("Open Artifacts"),
                subtitle: OrbitL10n.tr("Inspect generated documents, reports, and previews"),
                keywords: "artifacts preview reports html outputs",
                icon: "cube",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.artifacts, OrbitL10n.tr("Artifacts"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_browser",
                section: .commands,
                title: OrbitL10n.tr("Open Browser Preview"),
                subtitle: OrbitL10n.tr("Preview local web servers inside the Inspector"),
                keywords: "browser web preview localhost url",
                icon: "globe",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.browser, OrbitL10n.tr("Browser"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.open_side_question",
                section: .commands,
                title: OrbitL10n.tr("Ask Side Question (/btw)"),
                subtitle: OrbitL10n.tr("Ask a quick side question without interrupting the active agent"),
                keywords: "btw side question qa ask context",
                icon: "bubble.left.and.exclamationmark.bubble.right",
                provider: nil,
                shortcutHint: shortcut(.toggleSideQuestion),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openInspectorTab(.sideQuestion, OrbitL10n.tr("Side Q&A"))
            ),
            OrbitMacPaletteRow(
                id: "cmd.worktree_handoff",
                section: .commands,
                title: OrbitL10n.tr("Worktree Handoff…"),
                subtitle: OrbitL10n.tr("Apply or move changes between git worktree and local checkout"),
                keywords: "worktree handoff apply move git branch patch",
                icon: "arrow.triangle.merge",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openWorktreeHandoff
            ),
            OrbitMacPaletteRow(
                id: "cmd.export_transcript",
                section: .commands,
                title: OrbitL10n.tr("Export Transcript…"),
                subtitle: OrbitL10n.tr("Export active conversation as Markdown, HTML, or JSON"),
                keywords: "export transcript markdown html json save share",
                icon: "square.and.arrow.up",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openExportTranscript
            ),
            OrbitMacPaletteRow(
                id: "cmd.copy_code_blocks",
                section: .commands,
                title: OrbitL10n.tr("Copy Code Blocks…"),
                subtitle: OrbitL10n.tr("Pick and copy fenced code snippets from this conversation"),
                keywords: "copy code blocks snippet clipboard fenced",
                icon: "doc.on.clipboard",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openCopyCodeBlocks
            ),
            OrbitMacPaletteRow(
                id: "cmd.pairing_qr",
                section: .commands,
                title: OrbitL10n.tr("Pairing QR Code…"),
                subtitle: OrbitL10n.tr("Pair Orbit iOS or Android with end-to-end encryption"),
                keywords: "qr pair mobile phone ios android e2ee",
                icon: "qrcode",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openPairingQr
            ),
            OrbitMacPaletteRow(
                id: "cmd.archived_conversations",
                section: .commands,
                title: OrbitL10n.tr("Archived Conversations…"),
                subtitle: OrbitL10n.tr("Search, restore, or permanently delete archived sessions"),
                keywords: "archived restore unarchive history trash",
                icon: "archivebox",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openArchivedSheet
            ),
            OrbitMacPaletteRow(
                id: "cmd.restart_local_daemon",
                section: .commands,
                title: OrbitL10n.tr("Restart Local Daemon"),
                subtitle: OrbitL10n.tr("Hot-restart local orbit daemon without killing running shims"),
                keywords: "daemon restart sync local sidecar socket",
                icon: "bolt.horizontal.circle",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .restartLocalDaemon
            ),
            OrbitMacPaletteRow(
                id: "cmd.refresh_fleet",
                section: .commands,
                title: OrbitL10n.tr("Refresh Fleet"),
                subtitle: OrbitL10n.tr("Reload hosts, sidebar, and active timeline"),
                keywords: "refresh reload sync fleet",
                icon: "arrow.clockwise",
                provider: nil,
                shortcutHint: "⌘R",
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.refreshFleet)
            ),
            OrbitMacPaletteRow(
                id: "cmd.settings",
                section: .commands,
                title: OrbitL10n.tr("Settings"),
                subtitle: OrbitL10n.tr("Open native Orbit preferences"),
                keywords: "settings preferences config",
                icon: "gearshape",
                provider: nil,
                shortcutHint: shortcut(.openSettings),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .delegateAction(.openSettings)
            ),
            OrbitMacPaletteRow(
                id: "cmd.settings.hosts",
                section: .commands,
                title: OrbitL10n.tr("Settings: Hosts & Pairing"),
                subtitle: OrbitL10n.tr("Manage local and remote SSH / relay hosts"),
                keywords: "settings hosts ssh pair remote fleet",
                icon: OrbitMacSettingsSection.hosts.systemImage,
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openSettingsSection(.hosts)
            ),
            OrbitMacPaletteRow(
                id: "cmd.settings.shortcuts",
                section: .commands,
                title: OrbitL10n.tr("Settings: Keyboard Shortcuts"),
                subtitle: OrbitL10n.tr("Customize keybindings and global Quick Dispatch hotkey"),
                keywords: "settings shortcuts keybindings hotkey",
                icon: OrbitMacSettingsSection.shortcuts.systemImage,
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openSettingsSection(.shortcuts)
            ),
            OrbitMacPaletteRow(
                id: "cmd.settings.cloud_sync",
                section: .commands,
                title: OrbitL10n.tr("Settings: Cloud Sync"),
                subtitle: OrbitL10n.tr("Configure zero-knowledge encrypted fleet vault sync"),
                keywords: "settings cloud sync vault passphrase",
                icon: OrbitMacSettingsSection.cloudSync.systemImage,
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openSettingsSection(.cloudSync)
            ),
            OrbitMacPaletteRow(
                id: "cmd.automations",
                section: .commands,
                title: OrbitL10n.tr("Automations"),
                subtitle: OrbitL10n.tr("View autonomous goals, cron schedules, and monitors"),
                keywords: "automations goals schedules cron workflows",
                icon: OrbitMacSettingsSection.automations.systemImage,
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openAutomations
            ),
            OrbitMacPaletteRow(
                id: "cmd.personal_agent",
                section: .commands,
                title: OrbitL10n.tr("Personal Agent"),
                subtitle: OrbitL10n.tr("Open Personal Agent router and fleet briefing"),
                keywords: "personal agent router briefing overview",
                icon: "sparkles",
                provider: nil,
                shortcutHint: shortcut(.openGlobalOverview),
                badgeText: store.personalAgentNeedsYouCount > 0 ? "\(store.personalAgentNeedsYouCount)" : nil,
                badgeTone: .info,
                isAttention: false,
                markedSnippet: nil,
                execution: .openPersonalAgent
            ),
            OrbitMacPaletteRow(
                id: "cmd.theme.light",
                section: .commands,
                title: OrbitL10n.tr("Switch Theme: Light"),
                subtitle: OrbitL10n.tr("Alabaster Paper monochrome light surface"),
                keywords: "theme appearance light mode alabaster",
                icon: "sun.max",
                provider: nil,
                shortcutHint: nil,
                badgeText: preferences.appearanceMode == .light ? OrbitL10n.tr("Active") : nil,
                badgeTone: .info,
                isAttention: false,
                markedSnippet: nil,
                execution: .switchTheme(.light)
            ),
            OrbitMacPaletteRow(
                id: "cmd.theme.dark",
                section: .commands,
                title: OrbitL10n.tr("Switch Theme: Dark"),
                subtitle: OrbitL10n.tr("Obsidian Graphite native macOS dark surface"),
                keywords: "theme appearance dark mode obsidian",
                icon: "moon",
                provider: nil,
                shortcutHint: nil,
                badgeText: preferences.appearanceMode == .dark ? OrbitL10n.tr("Active") : nil,
                badgeTone: .info,
                isAttention: false,
                markedSnippet: nil,
                execution: .switchTheme(.dark)
            ),
            OrbitMacPaletteRow(
                id: "cmd.theme.system",
                section: .commands,
                title: OrbitL10n.tr("Switch Theme: System"),
                subtitle: OrbitL10n.tr("Follow macOS system appearance automatically"),
                keywords: "theme appearance system auto",
                icon: "circle.lefthalf.filled",
                provider: nil,
                shortcutHint: nil,
                badgeText: preferences.appearanceMode == .system ? OrbitL10n.tr("Active") : nil,
                badgeTone: .info,
                isAttention: false,
                markedSnippet: nil,
                execution: .switchTheme(.system)
            ),
            OrbitMacPaletteRow(
                id: "cmd.cycle_permission_mode",
                section: .commands,
                title: OrbitL10n.tr("Cycle Permission Mode"),
                subtitle: OrbitL10n.fmt("Current: %@", OrbitMacComposerLogic.permissionModeLabel(store.effectiveComposerMode)),
                keywords: "permission mode ask auto accept edits full access",
                icon: OrbitMacComposerLogic.permissionModeSymbol(store.effectiveComposerMode),
                provider: nil,
                shortcutHint: shortcut(.cycleMode),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .cyclePermissionMode
            ),
            OrbitMacPaletteRow(
                id: "cmd.add_project_folder",
                section: .commands,
                title: OrbitL10n.tr("Add Project Folder…"),
                subtitle: OrbitL10n.tr("Pin a local repository folder to the fleet sidebar"),
                keywords: "add project folder open directory repo",
                icon: "folder.badge.plus",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .addProjectFolder
            ),
            OrbitMacPaletteRow(
                id: "cmd.toggle_enter_to_send",
                section: .commands,
                title: OrbitL10n.tr("Toggle Enter to Send"),
                subtitle: preferences.sendOnEnter
                    ? OrbitL10n.tr("Currently: Enter sends · Shift+Enter newline")
                    : OrbitL10n.tr("Currently: ⌘Enter sends · Enter newline"),
                keywords: "enter send newline composer keyboard",
                icon: "return",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .toggleEnterToSend
            ),
            OrbitMacPaletteRow(
                id: "cmd.reopen_closed_tab",
                section: .commands,
                title: OrbitL10n.tr("Reopen Closed Inspector Tab"),
                subtitle: OrbitL10n.tr("Restore the most recently closed right-panel tab"),
                keywords: "reopen closed tab undo inspector",
                icon: "arrow.uturn.backward.square",
                provider: nil,
                shortcutHint: shortcut(.reopenClosedSideTab),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .reopenClosedInspectorTab
            ),
            OrbitMacPaletteRow(
                id: "cmd.prev_workspace_session",
                section: .commands,
                title: OrbitL10n.tr("Previous Workspace Session"),
                subtitle: OrbitL10n.tr("Switch to the previous peer thread in this workspace"),
                keywords: "previous peer workspace session tab",
                icon: "chevron.left.circle",
                provider: nil,
                shortcutHint: shortcut(.prevWorkspaceSession),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .stepWorkspaceSession(-1)
            ),
            OrbitMacPaletteRow(
                id: "cmd.next_workspace_session",
                section: .commands,
                title: OrbitL10n.tr("Next Workspace Session"),
                subtitle: OrbitL10n.tr("Switch to the next peer thread in this workspace"),
                keywords: "next peer workspace session tab",
                icon: "chevron.right.circle",
                provider: nil,
                shortcutHint: shortcut(.nextWorkspaceSession),
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .stepWorkspaceSession(1)
            ),
            OrbitMacPaletteRow(
                id: "cmd.onboarding",
                section: .commands,
                title: OrbitL10n.tr("Setup Guide"),
                subtitle: OrbitL10n.tr("Open the Orbit macOS welcome and CLI readiness guide"),
                keywords: "onboarding setup welcome guide cli readiness",
                icon: "sparkles.rectangle.stack",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .openOnboarding
            ),
            OrbitMacPaletteRow(
                id: "cmd.check_updates",
                section: .commands,
                title: OrbitL10n.tr("Check for Updates…"),
                subtitle: OrbitL10n.tr("Check Sparkle 2 appcast for newer Orbit builds"),
                keywords: "update upgrade sparkle version check",
                icon: "arrow.down.circle",
                provider: nil,
                shortcutHint: nil,
                badgeText: nil,
                badgeTone: .neutral,
                isAttention: false,
                markedSnippet: nil,
                execution: .checkForUpdates
            ),
        ]

        if hasActiveScope {
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.fork_conversation",
                    section: .commands,
                    title: OrbitL10n.tr("Fork Conversation"),
                    subtitle: OrbitL10n.tr("Branch a copy of this conversation in the same directory"),
                    keywords: "fork branch duplicate conversation",
                    icon: "tuningfork",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: nil,
                    badgeTone: .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .forkConversation(worktree: false)
                )
            )
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.fork_worktree",
                    section: .commands,
                    title: OrbitL10n.tr("Fork Conversation in Worktree"),
                    subtitle: OrbitL10n.tr("Branch this session inside an isolated git worktree"),
                    keywords: "fork worktree isolated git branch",
                    icon: "arrow.triangle.branch",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: nil,
                    badgeTone: .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .forkConversation(worktree: true)
                )
            )
        }

        if store.effectiveComposerSupportsFastMode {
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.toggle_fast_mode",
                    section: .commands,
                    title: OrbitL10n.tr("Toggle Fast Mode"),
                    subtitle: store.effectiveComposerFastMode
                        ? OrbitL10n.tr("Fast mode is currently enabled")
                        : OrbitL10n.tr("Enable faster low-latency generation"),
                    keywords: "fast mode speed turbo",
                    icon: "hare",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: store.effectiveComposerFastMode ? OrbitL10n.tr("On") : nil,
                    badgeTone: .success,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .toggleFastMode
                )
            )
        }

        if let host = store.fleet.activeHost {
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.reconnect_host",
                    section: .commands,
                    title: OrbitL10n.fmt("Reconnect %@", host.displayName),
                    subtitle: OrbitL10n.tr("Re-establish direct or relay connection to active host"),
                    keywords: "reconnect host daemon offline network",
                    icon: "antenna.radiowaves.left.and.right",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: nil,
                    badgeTone: .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .reconnectActiveHost
                )
            )
        }

        if let undo = store.ui.lastArchivedUndo {
            rows.append(
                OrbitMacPaletteRow(
                    id: "cmd.undo_archive",
                    section: .commands,
                    title: OrbitL10n.fmt("Undo Archive: %@", undo.title),
                    subtitle: OrbitL10n.tr("Restore the most recently archived conversation"),
                    keywords: "undo archive restore",
                    icon: "arrow.uturn.backward",
                    provider: nil,
                    shortcutHint: "⌘Z",
                    badgeText: nil,
                    badgeTone: .info,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .undoLastArchive
                )
            )
        }

        // Dynamic Workspace Scripts (`orbit.json`)
        for script in store.activeWorkspaceScripts {
            let isRunning = script.status == .running
            let verb = isRunning ? OrbitL10n.tr("Stop Script") : OrbitL10n.tr("Run Script")
            rows.append(
                OrbitMacPaletteRow(
                    id: "script:\(script.workspaceId):\(script.name)",
                    section: .commands,
                    title: "\(verb): \(script.name)",
                    subtitle: script.command,
                    keywords: "script service run stop orbit.json \(script.name) \(script.command)",
                    icon: isRunning ? "stop.circle.fill" : "play.circle",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: isRunning ? OrbitL10n.tr("Running") : nil,
                    badgeTone: isRunning ? .success : .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .toggleWorkspaceScript(name: script.name, isRunning: isRunning)
                )
            )
        }

        // Dynamic External Editors
        let shortCwd = OrbitPathLogic.shortPath(store.activeCwd)
        for editor in externalEditors {
            rows.append(
                OrbitMacPaletteRow(
                    id: editor.id,
                    section: .commands,
                    title: OrbitL10n.fmt("Open in %@", editor.label),
                    subtitle: shortCwd,
                    keywords: "open external editor ide \(editor.label) \(shortCwd)",
                    icon: editor.ffiKind == .fileManager || editor.bundleId == "com.apple.finder"
                        ? "folder"
                        : "arrow.up.forward.app",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: nil,
                    badgeTone: .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .openExternalEditor(editor.ffiKind, editor.bundleId, editor.appURL, editor.label)
                )
            )
        }

        return rows
    }

    private func buildSessionAndHostRows() -> (
        attention: [OrbitMacPaletteRow],
        conversations: [OrbitMacPaletteRow],
        hosts: [OrbitMacPaletteRow],
        archived: [OrbitMacPaletteRow]
    ) {
        let hosts = store.fleet.hosts
        var hostNameById: [String: String] = Dictionary(minimumCapacity: hosts.count)
        var hostRows: [OrbitMacPaletteRow] = []
        for host in hosts {
            hostNameById[host.hostId] = host.displayName
            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
            let stateText: String = {
                switch host.connectionState {
                case .onlineDirect: return OrbitL10n.tr("Direct")
                case .onlineRelay: return OrbitL10n.tr("Relay")
                case .connectingDirect, .connectingRelay: return OrbitL10n.tr("Connecting")
                case .disconnected: return OrbitL10n.tr("Offline")
                }
            }()
            hostRows.append(
                OrbitMacPaletteRow(
                    id: "host:\(host.hostId)",
                    section: .hosts,
                    title: host.displayName,
                    subtitle: "\(host.hostname) · \(host.agentCount) \(OrbitL10n.tr("sessions"))",
                    keywords: "\(host.hostname) \(host.sshAlias ?? "") host",
                    icon: "desktopcomputer",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: stateText,
                    badgeTone: isOnline ? (host.connectionState == .onlineRelay ? .info : .success) : .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .delegateAction(.selectHost(hostId: host.hostId))
                )
            )
        }

        var attentionRows: [OrbitMacPaletteRow] = []
        var conversationRows: [OrbitMacPaletteRow] = []
        var seenSessions: Set<String> = []

        func appendConversation(_ conv: FfiSidebarConversation, isNeedsAttention: Bool) {
            let agent = conv.agent
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(agent) else { return }
            let dedupKey = "\(conv.hostId)::\(agent.agentId)"
            guard seenSessions.insert(dedupKey).inserted else { return }

            let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: agent.title,
                handle: agent.handle,
                fallback: agent.agentId
            )
            let hostName = hostNameById[conv.hostId] ?? conv.hostId
            let path = OrbitPathLogic.shortPath(agent.cwd)
            let branchSuffix = (agent.worktreeBranch?.isEmpty == false) ? " · \(agent.worktreeBranch ?? "")" : ""
            let subtitle = "\(hostName) · \(path)\(branchSuffix)"
            let badge: String? = {
                if isNeedsAttention || agent.isAwaitingPermission {
                    return agent.attentionLabel ?? OrbitL10n.tr("Approval")
                }
                if agent.isForegroundRunning || agent.isRunning {
                    return OrbitL10n.tr("Running")
                }
                return OrbitMacPaletteHelpers.relativeTimestamp(from: agent.updatedAtRfc3339)
            }()
            let tone: OrbitMacPaletteRow.BadgeTone = {
                if isNeedsAttention || agent.isAwaitingPermission { return .warning }
                if agent.isForegroundRunning || agent.isRunning { return .success }
                return .neutral
            }()
            let targetSection: OrbitMacPaletteSectionKind = (isNeedsAttention || agent.isAwaitingPermission)
                ? .needsApproval
                : .conversations
            let row = OrbitMacPaletteRow(
                id: "session:\(dedupKey)",
                section: targetSection,
                title: title,
                subtitle: subtitle,
                keywords: "\(hostName) \(agent.cwd) \(agent.handle ?? "") \(agent.providerLabel) \(agent.worktreeBranch ?? "")",
                icon: "bubble.left.and.text.bubble.right",
                provider: agent.provider,
                shortcutHint: nil,
                badgeText: badge,
                badgeTone: tone,
                isAttention: targetSection == .needsApproval,
                markedSnippet: nil,
                execution: .delegateAction(.selectSession(hostId: conv.hostId, agentId: agent.agentId))
            )
            if targetSection == .needsApproval {
                attentionRows.append(row)
            } else {
                conversationRows.append(row)
            }
        }

        if let sidebar = store.fleet.sidebar {
            for conv in sidebar.needsAttention {
                appendConversation(conv, isNeedsAttention: true)
            }
            for conv in sidebar.pinnedConversations {
                appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
            }
            for project in sidebar.projects {
                for conv in project.conversations {
                    appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                }
                for ws in project.workspaces {
                    for conv in ws.conversations {
                        appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                    }
                }
                for conv in project.unclassifiedConversations {
                    appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                }
            }
        }

        // Archived sessions across all hosts
        var archivedRows: [OrbitMacPaletteRow] = []
        var seenArchived: Set<String> = []
        for (hostId, detail) in store.fleet.hostDetailsById {
            let hostName = hostNameById[hostId] ?? detail.host.displayName
            for agent in detail.archivedAgents {
                guard OrbitMacSidebarPresentation.isVisibleArchivedCard(agent) else { continue }
                let key = "\(hostId)::\(agent.agentId)"
                guard seenArchived.insert(key).inserted else { continue }
                let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                    title: agent.title,
                    handle: agent.handle,
                    fallback: agent.agentId
                )
                archivedRows.append(
                    OrbitMacPaletteRow(
                        id: "archived:\(key)",
                        section: .archived,
                        title: title,
                        subtitle: "\(hostName) · \(OrbitPathLogic.shortPath(agent.cwd))",
                        keywords: "archived \(hostName) \(agent.cwd) \(agent.providerLabel)",
                        icon: "archivebox",
                        provider: agent.provider,
                        shortcutHint: nil,
                        badgeText: OrbitL10n.tr("Restore"),
                        badgeTone: .neutral,
                        isAttention: false,
                        markedSnippet: nil,
                        execution: .unarchiveAndOpen(hostId: hostId, agentId: agent.agentId)
                    )
                )
            }
        }

        return (attentionRows, conversationRows, hostRows, archivedRows)
    }

    private func buildWorkspaceFileRows(queryBody: String, limit: Int) -> [OrbitMacPaletteRow] {
        let files = store.activeWorkspaceFiles
        guard !files.isEmpty else { return [] }
        let parsed = OrbitMacPaletteHelpers.parseFileQueryAndLine(queryBody)
        let gitStatus = OrbitMacPaletteHelpers.gitStatusMap(from: store.activeGitReview)
        let quickRecents = OrbitMacPaletteHelpers.loadQuickOpenRecents()

        var scored: [OrbitMacPaletteRow] = []
        scored.reserveCapacity(min(files.count, limit * 2))

        for path in files {
            let base = OrbitPathLogic.basename(path)
            let dirHint: String = {
                let dir = (path as NSString).deletingLastPathComponent
                return (dir.isEmpty || dir == ".") ? OrbitPathLogic.shortPath(store.activeCwd) : dir
            }()
            let gitBadge = gitStatus[path]
            let lineBadge = parsed.line.map { "L\($0)" }
            let combinedBadge: String? = {
                if let lineBadge, let gitBadge { return "\(lineBadge) · \(gitBadge)" }
                return lineBadge ?? gitBadge
            }()
            let badgeTone: OrbitMacPaletteRow.BadgeTone = {
                if let gitBadge {
                    switch gitBadge.uppercased() {
                    case "A", "?", "??": return .success
                    case "D": return .danger
                    case "M", "R": return .warning
                    default: break
                    }
                }
                return parsed.line != nil ? .info : .neutral
            }()

            if parsed.query.isEmpty {
                let recentBonus = OrbitFuzzyMatcher.paletteRecencyBonus(id: path, recents: quickRecents)
                scored.append(
                    OrbitMacPaletteRow(
                        id: "file:\(path)",
                        section: .workspaceFiles,
                        title: base,
                        subtitle: dirHint,
                        keywords: path,
                        icon: OrbitMacPaletteHelpers.fileSymbol(for: path),
                        provider: nil,
                        shortcutHint: nil,
                        badgeText: combinedBadge,
                        badgeTone: badgeTone,
                        isAttention: false,
                        markedSnippet: nil,
                        execution: .openWorkspaceFile(path: path, line: parsed.line),
                        score: recentBonus + (gitBadge != nil ? 10 : 0)
                    )
                )
                continue
            }

            let baseMatch = OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: base)
            let fullMatch = OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: path)
            guard baseMatch != nil || fullMatch != nil else { continue }
            let dirMatchIndices: [Int]? = {
                guard baseMatch == nil, !dirHint.isEmpty else { return nil }
                return OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: dirHint)?.indices
            }()
            let bestScore = max((baseMatch?.score ?? -10_000) + 40, fullMatch?.score ?? -10_000)
                + OrbitFuzzyMatcher.paletteRecencyBonus(id: path, recents: quickRecents)
            scored.append(
                OrbitMacPaletteRow(
                    id: "file:\(path)",
                    section: .workspaceFiles,
                    title: base,
                    subtitle: dirHint,
                    keywords: path,
                    icon: OrbitMacPaletteHelpers.fileSymbol(for: path),
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: combinedBadge,
                    badgeTone: badgeTone,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .openWorkspaceFile(path: path, line: parsed.line),
                    titleMatchIndices: baseMatch?.indices,
                    subtitleMatchIndices: dirMatchIndices,
                    score: bestScore
                )
            )
        }

        if !parsed.query.isEmpty || scored.contains(where: { $0.score > 0 }) {
            scored.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }
        return Array(scored.prefix(limit))
    }

    private func buildMessageRows() -> [OrbitMacPaletteRow] {
        messageHits.prefix(12).map { hit in
            let rolePrefix: String = {
                switch hit.role.lowercased() {
                case "user": return OrbitL10n.tr("You")
                case "tool": return OrbitL10n.tr("Tool")
                default: return OrbitL10n.tr("Agent")
                }
            }()
            let title = hit.title.isEmpty ? hit.agentId : hit.title
            let metaParts = [rolePrefix, hit.hostName, hit.projectName].filter { !$0.isEmpty }
            return OrbitMacPaletteRow(
                id: "msg:\(hit.hostId)::\(hit.agentId)::\(hit.seq)",
                section: .messages,
                title: title,
                subtitle: metaParts.joined(separator: " · "),
                keywords: "",
                icon: "text.magnifyingglass",
                provider: nil,
                shortcutHint: nil,
                badgeText: OrbitMacPaletteHelpers.relativeTimestamp(from: hit.updatedAtRfc3339) ?? "#\(hit.seq)",
                badgeTone: .info,
                isAttention: false,
                markedSnippet: hit.snippet,
                execution: .jumpToMessage(hostId: hit.hostId, agentId: hit.agentId, seq: hit.seq)
            )
        }
    }

    private func rankRows(_ rows: [OrbitMacPaletteRow], query: String, limit: Int) -> [OrbitMacPaletteRow] {
        guard !query.isEmpty else {
            return Array(rows.prefix(limit))
        }
        var out: [OrbitMacPaletteRow] = []
        out.reserveCapacity(min(rows.count, limit))
        for var row in rows {
            let titleMatch = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.title)
            let subtitleMatch = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.subtitle)
            let keywordMatch = row.keywords.isEmpty ? nil : OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.keywords)
            guard titleMatch != nil || subtitleMatch != nil || keywordMatch != nil else { continue }

            let baseScore = max(
                (titleMatch?.score ?? -10_000) + 60,
                max(
                    (subtitleMatch?.score ?? -10_000) + 12,
                    (keywordMatch?.score ?? -10_000)
                )
            )
            row.titleMatchIndices = titleMatch?.indices
            row.subtitleMatchIndices = subtitleMatch?.indices
            row.score = baseScore + OrbitFuzzyMatcher.paletteRecencyBonus(id: row.id, recents: recents)
            out.append(row)
        }
        out.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        return Array(out.prefix(limit))
    }

    private func rebuildResults() {
        let parsed = OrbitMacPaletteMode.parse(query)
        let mode = parsed.mode
        let body = parsed.body

        let commandRows = buildCommandRows()
        let sessionData = buildSessionAndHostRows()

        var nextSections: [OrbitMacPaletteSectionGroup] = []

        switch mode {
        case .commands:
            let ranked = rankRows(commandRows, query: body, limit: 60)
            if !ranked.isEmpty {
                nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: ranked))
            }

        case .sessions:
            let attn = rankRows(sessionData.attention, query: body, limit: 12)
            let convs = rankRows(sessionData.conversations, query: body, limit: 30)
            let msgs = buildMessageRows()
            let hosts = rankRows(sessionData.hosts, query: body, limit: 12)
            let archived = rankRows(sessionData.archived, query: body, limit: 15)

            if !attn.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn)) }
            if !convs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs)) }
            if !msgs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .messages, rows: msgs)) }
            if !hosts.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts)) }
            if !archived.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .archived, rows: archived)) }

        case .files:
            let files = buildWorkspaceFileRows(queryBody: body, limit: 60)
            if !files.isEmpty {
                nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files))
            }

        case .all:
            if body.isEmpty {
                var byId: [String: OrbitMacPaletteRow] = [:]
                for row in commandRows + sessionData.attention + sessionData.conversations + sessionData.hosts {
                    byId[row.id] = row
                }
                var recentRows: [OrbitMacPaletteRow] = []
                var recentIds: Set<String> = []
                for rid in recents {
                    if let matched = byId[rid] {
                        recentRows.append(
                            OrbitMacPaletteRow(
                                id: "recent:\(matched.id)",
                                section: .recent,
                                title: matched.title,
                                subtitle: matched.subtitle,
                                keywords: matched.keywords,
                                icon: matched.icon,
                                provider: matched.provider,
                                shortcutHint: matched.shortcutHint,
                                badgeText: matched.badgeText,
                                badgeTone: matched.badgeTone,
                                isAttention: matched.isAttention,
                                markedSnippet: nil,
                                execution: matched.execution
                            )
                        )
                        recentIds.insert(matched.id)
                        if recentRows.count >= 6 { break }
                    }
                }
                if !recentRows.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .recent, rows: recentRows))
                }
                let attn = Array(sessionData.attention.prefix(6))
                if !attn.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn))
                }
                let convs = Array(sessionData.conversations.filter { !recentIds.contains($0.id) }.prefix(8))
                if !convs.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs))
                }
                let cmds = Array(commandRows.filter { !recentIds.contains($0.id) }.prefix(12))
                if !cmds.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: cmds))
                }
                let files = buildWorkspaceFileRows(queryBody: "", limit: 5)
                if !files.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files))
                }
                let hosts = Array(sessionData.hosts.filter { !recentIds.contains($0.id) }.prefix(5))
                if !hosts.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts))
                }
            } else {
                let attn = rankRows(sessionData.attention, query: body, limit: 6)
                let convs = rankRows(sessionData.conversations, query: body, limit: 10)
                let files = buildWorkspaceFileRows(queryBody: body, limit: 10)
                let msgs = buildMessageRows()
                let cmds = rankRows(commandRows, query: body, limit: 14)
                let hosts = rankRows(sessionData.hosts, query: body, limit: 6)
                let archived = rankRows(sessionData.archived, query: body, limit: 6)

                if !attn.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn)) }
                if !convs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs)) }
                if !files.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files)) }
                if !msgs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .messages, rows: msgs)) }
                if !cmds.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: cmds)) }
                if !hosts.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts)) }
                if !archived.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .archived, rows: archived)) }
            }
        }

        let flattened = nextSections.flatMap(\.rows)
        sections = nextSections
        flatRows = flattened
        selectedIndex = flattened.isEmpty ? 0 : min(selectedIndex, flattened.count - 1)
    }

    // MARK: - Execution

    private func execute(_ row: OrbitMacPaletteRow) {
        let canonicalRecentId = row.id.hasPrefix("recent:")
            ? String(row.id.dropFirst("recent:".count))
            : row.id
        if !canonicalRecentId.hasPrefix("msg:") {
            recents = OrbitMacPaletteHelpers.recordPaletteRecent(id: canonicalRecentId)
        }

        switch row.execution {
        case let .delegateAction(action):
            onPaletteAction(action)

        case .toggleOverview:
            onDismiss()
            store.toggleOverviewPanel(preferences: preferences)

        case .openWorkspaceDirectory:
            onDismiss()
            store.ui.isWorkspaceDirectoryOpen = true
            store.ui.workspaceDirectoryFocusNonce &+= 1

        case .nextAttention:
            onDismiss()
            _ = store.jumpToNextAttentionItem()

        case .quickOpenFile:
            onOpenQuickOpen()

        case let .openInspectorTab(kind, title):
            onDismiss()
            store.openInspectorTab(kind, title: title)

        case .openWorktreeHandoff:
            onDismiss()
            if let scope = store.activeScope {
                store.openWorktreeHandoffSheet(hostId: scope.hostId, agentId: scope.agentId)
            } else {
                store.showToast(OrbitL10n.tr("Select a conversation first"), style: .info)
            }

        case .openExportTranscript:
            onDismiss()
            store.openExportTranscriptSheet()

        case .openCopyCodeBlocks:
            onDismiss()
            store.openCopyCodeBlocksSheet()

        case .openPairingQr:
            onDismiss()
            store.openPairingQrSheet()

        case .openArchivedSheet:
            onDismiss()
            store.ui.isArchivedSheetPresented = true

        case .restartLocalDaemon:
            onDismiss()
            Task { @MainActor in
                await store.restartLocalDaemon()
            }

        case let .openSettingsSection(section):
            store.requestedSettingsSection = section
            onPaletteAction(.openSettings)

        case .openAutomations:
            onDismiss()
            store.openAutomations()

        case .openPersonalAgent:
            onDismiss()
            store.openPersonalAgent()

        case let .switchTheme(mode):
            onDismiss()
            store.persistThemeMode(mode)

        case let .forkConversation(worktree):
            onDismiss()
            store.forkActiveSession(upToSeq: nil, worktree: worktree)

        case .cyclePermissionMode:
            onDismiss()
            let modes = OrbitMacComposerLogic.standardPermissionModes
            let current = store.effectiveComposerMode
            if let idx = modes.firstIndex(of: current) {
                let next = modes[(idx + 1) % modes.count]
                store.selectComposerMode(next)
                store.showToast(
                    OrbitL10n.fmt("Permission mode: %@", OrbitMacComposerLogic.permissionModeLabel(next)),
                    style: .info
                )
            }

        case .toggleFastMode:
            onDismiss()
            store.setComposerFastMode(!store.effectiveComposerFastMode)

        case let .stepWorkspaceSession(delta):
            onDismiss()
            _ = store.stepWorkspaceSession(delta: delta)

        case .reopenClosedInspectorTab:
            onDismiss()
            if store.sidePanel.reopenLastClosedTab() != nil,
               !store.sidePanel.isOpen,
               let scope = store.activeScope {
                store.sidePanel.setOpen(true, in: scope)
            }

        case .addProjectFolder:
            onDismiss()
            presentAddProjectOpenPanel()

        case .toggleEnterToSend:
            onDismiss()
            store.persistEnterToSend(!preferences.sendOnEnter)

        case .reconnectActiveHost:
            onDismiss()
            if let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId {
                store.reconnectHost(hostId: hostId)
            }

        case .openOnboarding:
            onDismiss()
            store.ui.isOnboardingPresented = true

        case .checkForUpdates:
            onDismiss()
            store.updater.checkForUpdates()
            if case let .unavailable(detail) = store.updater.status {
                store.showToast(detail, style: .info)
            }

        case .undoLastArchive:
            onDismiss()
            _ = store.undoLastArchive()

        case let .openExternalEditor(ffiKind, bundleId, appURL, label):
            onDismiss()
            openActiveWorkspaceInEditor(ffiKind: ffiKind, bundleId: bundleId, appURL: appURL, label: label)

        case let .toggleWorkspaceScript(name, isRunning):
            onDismiss()
            if isRunning {
                store.stopWorkspaceScript(name: name)
            } else {
                store.startWorkspaceScript(name: name)
            }

        case let .openWorkspaceFile(path, line):
            onDismiss()
            _ = OrbitMacPaletteHelpers.recordQuickOpenRecent(path: path)
            OrbitMacPaletteHelpers.openFileInInspector(store: store, path: path, line: line)

        case let .jumpToMessage(hostId, agentId, seq):
            onDismiss()
            store.selectSession(hostId: hostId, agentId: agentId, jumpToSeq: seq)

        case let .unarchiveAndOpen(hostId, agentId):
            onDismiss()
            store.unarchiveConversation(hostId: hostId, agentId: agentId)
        }
    }

    private func presentAddProjectOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = OrbitL10n.tr("Add Project")
        panel.message = OrbitL10n.tr("Choose a project folder to add to Orbit")

        guard panel.runModal() == .OK, let selectedURL = panel.url else { return }
        let targetHostId = store.fleet.hosts.first(where: { $0.isLocal })?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
        guard let targetHostId else {
            store.showToast(OrbitL10n.tr("Connect a host before adding a project"), style: .warning)
            return
        }
        Task { @MainActor in
            await store.addProjectDirectory(hostId: targetHostId, directory: selectedURL.path)
        }
    }

    private func openActiveWorkspaceInEditor(
        ffiKind: FfiExternalEditorKind?,
        bundleId: String?,
        appURL cachedAppURL: URL?,
        label: String
    ) {
        let cwd = store.activeCwd
        let expandedCwd = (cwd as NSString).expandingTildeInPath
        let activeHost = store.fleet.activeHost
        let sshTarget: String? = (activeHost?.isLocal == false) ? activeHost?.sshAlias : nil

        if let ffiKind, let desktop = store.session?.desktop {
            Task { @MainActor in
                do {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.openInEditor(editor: ffiKind, cwd: cwd, sshTarget: sshTarget)
                    }
                    store.showToast(OrbitL10n.fmt("Opened in %@", label), style: .success)
                } catch {
                    store.lastActionError = error.localizedDescription
                    store.showToast(error.localizedDescription, style: .error)
                }
            }
            return
        }

        guard let bundleId else {
            store.showToast(OrbitL10n.fmt("%@ is not installed on this Mac", label), style: .warning)
            return
        }
        if bundleId == "com.apple.finder" {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expandedCwd)
            return
        }
        Task { @MainActor in
            let resolvedAppURL: URL?
            if let cachedAppURL {
                resolvedAppURL = cachedAppURL
            } else {
                resolvedAppURL = await Task.detached(priority: .userInitiated) {
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
                }.value
            }
            guard let appURL = resolvedAppURL else {
                store.showToast(OrbitL10n.fmt("%@ is not installed on this Mac", label), style: .warning)
                return
            }
            let folderURL = URL(fileURLWithPath: expandedCwd, isDirectory: true)
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([folderURL], withApplicationAt: appURL, configuration: config) { _, error in
                Task { @MainActor in
                    if let error {
                        store.lastActionError = error.localizedDescription
                        store.showToast(error.localizedDescription, style: .error)
                    } else {
                        store.showToast(OrbitL10n.fmt("Opened in %@", label), style: .success)
                    }
                }
            }
        }
    }
}

// MARK: - Equatable Command Palette Row View (120Hz Leaf)

private struct OrbitMacPaletteRowView: View, Equatable {
    let row: OrbitMacPaletteRow
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isSelected == rhs.isSelected && lhs.palette == rhs.palette
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                leadingGraphic
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        OrbitMacPaletteHelpers.attributedFuzzyText(
                            row.title,
                            indices: row.titleMatchIndices,
                            palette: palette,
                            baseColor: palette.fgPrimary,
                            baseWeight: isSelected ? .semibold : .medium,
                            fontSize: 13
                        )
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)

                    if let snippet = row.markedSnippet, !snippet.isEmpty {
                        Text(OrbitMacPaletteHelpers.attributedMarkedSnippet(snippet, palette: palette, fontSize: 11))
                            .lineLimit(2)
                            .truncationMode(.tail)
                    } else if !row.subtitle.isEmpty {
                        Text(
                            OrbitMacPaletteHelpers.attributedFuzzyText(
                                row.subtitle,
                                indices: row.subtitleMatchIndices,
                                palette: palette,
                                baseColor: palette.fgMuted,
                                baseWeight: .regular,
                                fontSize: 11,
                                monospaced: row.section == .workspaceFiles
                            )
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                if let badge = row.badgeText, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(badgeForeground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeBackground, in: Capsule())
                        .lineLimit(1)
                }

                if let hint = row.shortcutHint, !hint.isEmpty {
                    OrbitMacKbdBadge(hint, compact: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, row.markedSnippet == nil ? 7 : 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? (row.isAttention ? palette.warning.opacity(0.48) : palette.link.opacity(palette.isDark ? 0.28 : 0.22))
                            : Color.clear,
                        lineWidth: 0.75
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
    }

    @ViewBuilder
    private var leadingGraphic: some View {
        if let provider = row.provider {
            OrbitProviderIcon(provider: provider, size: 15)
        } else {
            Image(systemName: row.icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    row.isAttention
                        ? palette.warning
                        : (isSelected ? palette.fgPrimary : palette.fgMuted)
                )
        }
    }

    private var badgeForeground: Color {
        switch row.badgeTone {
        case .neutral: return palette.fgMuted
        case .warning: return palette.warning
        case .success: return palette.direct
        case .danger: return palette.danger
        case .info: return palette.accentSky
        }
    }

    private var badgeBackground: Color {
        switch row.badgeTone {
        case .neutral: return palette.subtleFill
        case .warning: return palette.warning.opacity(palette.isDark ? 0.18 : 0.12)
        case .success: return palette.direct.opacity(palette.isDark ? 0.18 : 0.12)
        case .danger: return palette.danger.opacity(palette.isDark ? 0.18 : 0.12)
        case .info: return palette.accentSky.opacity(palette.isDark ? 0.18 : 0.12)
        }
    }
}

// MARK: - Dedicated Spotlight-Style Quick Open File Panel (`⌘P`)

@MainActor
public final class OrbitMacQuickOpenPanel: NSPanel {
    private let store: OrbitMacAppStore
    private let onOpenFile: (_ path: String, _ line: Int?) -> Void
    private var openNonce: Int = 0
    private let visualEffectView: NSVisualEffectView
    private var hostingView: NSHostingView<OrbitMacQuickOpenContentView>?
    private var isOrderingOut: Bool = false

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init(
        store: OrbitMacAppStore,
        onOpenFile: @escaping (_ path: String, _ line: Int?) -> Void
    ) {
        self.store = store
        self.onOpenFile = onOpenFile

        let panelRect = NSRect(x: 0, y: 0, width: 600, height: 410)
        let visualEffect = NSVisualEffectView(frame: panelRect)
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .inactive
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 16
        visualEffect.layer?.masksToBounds = true
        self.visualEffectView = visualEffect

        super.init(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = visualEffect
    }

    public func present(in parentWindow: NSWindow?) {
        openNonce &+= 1
        visualEffectView.state = .active
        store.ensureWorkspaceFilesLoaded()
        mountHostingViewIfNeeded()
        let origin = OrbitMacPaletteHelpers.anchoredOrigin(for: frame.size, in: parentWindow)
        if origin != .zero {
            setFrameOrigin(origin)
        } else {
            center()
        }
        makeKeyAndOrderFront(nil)
    }

    public func dismiss() {
        orderOut(nil)
    }

    public override func orderOut(_ sender: Any?) {
        guard !isOrderingOut else { return }
        isOrderingOut = true
        defer { isOrderingOut = false }
        if firstResponder != nil {
            makeFirstResponder(nil)
        }
        visualEffectView.state = .inactive
        super.orderOut(sender)
        hostingView?.removeFromSuperview()
        hostingView = nil
    }

    public override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    public override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }

    private func mountHostingViewIfNeeded() {
        if let existing = hostingView {
            existing.removeFromSuperview()
            hostingView = nil
        }
        let content = NSHostingView(
            rootView: OrbitMacQuickOpenContentView(
                store: store,
                openNonce: openNonce,
                onOpenFile: { [weak self] path, line in
                    self?.orderOut(nil)
                    self?.onOpenFile(path, line)
                },
                onDismiss: { [weak self] in
                    self?.orderOut(nil)
                }
            )
        )
        content.sizingOptions = []
        content.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
            content.topAnchor.constraint(equalTo: visualEffectView.topAnchor),
            content.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor),
        ])
        hostingView = content
    }
}

private struct OrbitMacQuickOpenItem: Identifiable, Equatable {
    let id: String
    let path: String
    let basename: String
    let directoryHint: String
    let icon: String
    let gitStatus: String?
    let isRecent: Bool
    let basenameMatchIndices: [Int]?
    let pathMatchIndices: [Int]?
    let score: Int
}

private struct OrbitMacQuickOpenContentView: View {
    @Bindable var store: OrbitMacAppStore
    let openNonce: Int
    let onOpenFile: (_ path: String, _ line: Int?) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var recents: [String] = OrbitMacPaletteHelpers.loadQuickOpenRecents()
    @State private var items: [OrbitMacQuickOpenItem] = []

    private var resolvedPalette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    var body: some View {
        let palette = resolvedPalette
        let parsed = OrbitMacPaletteHelpers.parseFileQueryAndLine(query)
        let selectedId = items.indices.contains(selectedIndex) ? items[selectedIndex].id : nil

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgMuted)

                OrbitMacPaletteSearchField(
                    text: $query,
                    placeholder: OrbitL10n.tr("Quick Open file (supports path:line)…"),
                    isDark: palette.isDark,
                    focusNonce: openNonce,
                    onMoveUp: {
                        guard !items.isEmpty else { return }
                        selectedIndex = (selectedIndex - 1 + items.count) % items.count
                    },
                    onMoveDown: {
                        guard !items.isEmpty else { return }
                        selectedIndex = (selectedIndex + 1) % items.count
                    },
                    onSubmit: {
                        if items.indices.contains(selectedIndex) {
                            openSelected(items[selectedIndex], line: parsed.line)
                        }
                    },
                    onCancel: onDismiss
                )
                .frame(height: 24)

                if let line = parsed.line {
                    Text("L\(line)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.accentSky.opacity(palette.isDark ? 0.20 : 0.12), in: Capsule())
                }

                Text("⌘P")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .padding(.horizontal, 16)
            .frame(height: 48)

            OrbitMacHairline()

            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: store.activeWorkspaceFiles.isEmpty ? "folder" : "doc.questionmark")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(
                        store.activeWorkspaceFiles.isEmpty
                            ? OrbitL10n.tr("Indexing workspace files…")
                            : OrbitL10n.tr("No matching files in workspace")
                    )
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(items) { item in
                                let isSelected = item.id == selectedId
                                OrbitMacQuickOpenRowView(
                                    item: item,
                                    lineNumber: parsed.line,
                                    isSelected: isSelected,
                                    palette: palette,
                                    onSelect: { openSelected(item, line: parsed.line) }
                                )
                                .id(item.id)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: selectedIndex) { _, nextIdx in
                        if items.indices.contains(nextIdx) {
                            proxy.scrollTo(items[nextIdx].id, anchor: .center)
                        }
                    }
                }
            }

            OrbitMacHairline()

            HStack {
                Text(OrbitPathLogic.shortPath(store.activeCwd))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text("↑↓ \(OrbitL10n.tr("Navigate")) · ↵ \(OrbitL10n.tr("Open")) · :line")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgFaint)
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .environment(\.orbitPalette, palette)
        .onAppear {
            recents = OrbitMacPaletteHelpers.loadQuickOpenRecents()
            store.ensureWorkspaceFilesLoaded()
            recomputeItems()
        }
        .onChange(of: openNonce) { _, _ in
            query = ""
            selectedIndex = 0
            recents = OrbitMacPaletteHelpers.loadQuickOpenRecents()
            store.ensureWorkspaceFilesLoaded()
            recomputeItems()
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            recomputeItems()
        }
        .onChange(of: store.workspaceFilesVersion) { _, _ in
            recomputeItems()
        }
    }

    private func openSelected(_ item: OrbitMacQuickOpenItem, line: Int?) {
        recents = OrbitMacPaletteHelpers.recordQuickOpenRecent(path: item.path)
        onOpenFile(item.path, line)
    }

    private func recomputeItems() {
        let files = store.activeWorkspaceFiles
        let parsed = OrbitMacPaletteHelpers.parseFileQueryAndLine(query)
        let gitStatus = OrbitMacPaletteHelpers.gitStatusMap(from: store.activeGitReview)
        let recentSet = Set(recents)

        var out: [OrbitMacQuickOpenItem] = []
        out.reserveCapacity(min(files.count, 80))

        for path in files {
            let base = OrbitPathLogic.basename(path)
            let dir = (path as NSString).deletingLastPathComponent
            let dirHint = (dir.isEmpty || dir == ".") ? "" : dir
            let isRecent = recentSet.contains(path)
            let recencyBonus = OrbitFuzzyMatcher.paletteRecencyBonus(id: path, recents: recents)
            let status = gitStatus[path]

            if parsed.query.isEmpty {
                out.append(
                    OrbitMacQuickOpenItem(
                        id: path,
                        path: path,
                        basename: base,
                        directoryHint: dirHint,
                        icon: OrbitMacPaletteHelpers.fileSymbol(for: path),
                        gitStatus: status,
                        isRecent: isRecent,
                        basenameMatchIndices: nil,
                        pathMatchIndices: nil,
                        score: (isRecent ? 1000 : 0) + recencyBonus + (status != nil ? 20 : 0)
                    )
                )
                continue
            }

            let baseMatch = OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: base)
            let pathMatch = OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: path)
            guard baseMatch != nil || pathMatch != nil else { continue }
            let dirMatchIndices: [Int]? = {
                guard baseMatch == nil, !dirHint.isEmpty else { return nil }
                return OrbitFuzzyMatcher.fuzzyMatch(query: parsed.query, target: dirHint)?.indices
            }()
            let score = max((baseMatch?.score ?? -10_000) + 45, pathMatch?.score ?? -10_000) + recencyBonus

            out.append(
                OrbitMacQuickOpenItem(
                    id: path,
                    path: path,
                    basename: base,
                    directoryHint: dirHint,
                    icon: OrbitMacPaletteHelpers.fileSymbol(for: path),
                    gitStatus: status,
                    isRecent: isRecent,
                    basenameMatchIndices: baseMatch?.indices,
                    pathMatchIndices: dirMatchIndices,
                    score: score
                )
            )
        }

        out.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.path.localizedCaseInsensitiveCompare(rhs.path) == .orderedAscending
        }

        items = Array(out.prefix(60))
        selectedIndex = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
    }
}

private struct OrbitMacQuickOpenRowView: View, Equatable {
    let item: OrbitMacQuickOpenItem
    let lineNumber: Int?
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
            && lhs.lineNumber == rhs.lineNumber
            && lhs.isSelected == rhs.isSelected
            && lhs.palette == rhs.palette
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                Image(systemName: item.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(
                        OrbitMacPaletteHelpers.attributedFuzzyText(
                            item.basename,
                            indices: item.basenameMatchIndices,
                            palette: palette,
                            baseColor: palette.fgPrimary,
                            baseWeight: isSelected ? .semibold : .medium,
                            fontSize: 13
                        )
                    )
                    .lineLimit(1)

                    if !item.directoryHint.isEmpty {
                        Text(
                            OrbitMacPaletteHelpers.attributedFuzzyText(
                                item.directoryHint,
                                indices: item.pathMatchIndices,
                                palette: palette,
                                baseColor: palette.fgMuted,
                                baseWeight: .regular,
                                fontSize: 11,
                                monospaced: true
                            )
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                if item.isRecent {
                    Text(OrbitL10n.tr("Recent"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.fgFaint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }

                if let status = item.gitStatus {
                    Text(status)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(OrbitMacPaletteHelpers.gitStatusColor(status, palette: palette))
                        .frame(minWidth: 16)
                }

                if let lineNumber {
                    Text(":\(lineNumber)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
