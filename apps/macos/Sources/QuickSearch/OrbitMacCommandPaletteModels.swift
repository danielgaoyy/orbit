import Foundation

// MARK: - Command Palette Models & Sections

enum OrbitMacPaletteMode: String, CaseIterable, Equatable {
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

enum OrbitMacPaletteSectionKind: String, Hashable {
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

    var tieBreakPriority: Int {
        switch self {
        case .recent: return 0
        case .commands: return 1
        case .needsApproval: return 2
        case .conversations: return 3
        case .workspaceFiles: return 4
        case .hosts: return 5
        case .messages: return 6
        case .archived: return 7
        }
    }
}

enum OrbitMacPaletteExecution: Equatable {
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
    case openExternalEditor(editorId: String?, ffiKind: FfiExternalEditorKind?, label: String, symbol: String)
    case toggleWorkspaceScript(name: String, isRunning: Bool)
    case openWorkspaceFile(path: String, line: Int?)
    case jumpToMessage(hostId: String, agentId: String, seq: UInt64)
    case unarchiveAndOpen(hostId: String, agentId: String)
}

struct OrbitMacPaletteRow: Identifiable, Equatable {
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

struct OrbitMacPaletteSectionGroup: Identifiable, Equatable {
    let kind: OrbitMacPaletteSectionKind
    let rows: [OrbitMacPaletteRow]
    var id: String { kind.rawValue }
}

struct OrbitMacDetectedExternalEditor: Equatable, Sendable {
    let id: String
    let editorId: String?
    let label: String
    let ffiKind: FfiExternalEditorKind?
    let systemSymbolName: String
}

@MainActor
enum OrbitMacPaletteEditorCache {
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
