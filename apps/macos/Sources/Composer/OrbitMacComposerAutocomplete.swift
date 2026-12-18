import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - `/` Slash Command & Rich 10-Kind `@` Mentions Autocomplete Engine

public enum OrbitComposerCompletionTrigger: Equatable, Sendable {
    case slash
    case at
}

public enum OrbitComposerCompletionItemKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case generic
    case slashCommand
    case file
    case folder
    case folderHint
    case codeSymbol
    case agentHandle
    case subagent
    case artifact
    case gitBranch
    case gitCommit
    case gitDiff
    case gitStagedDiff
    case pullRequest
    case terminalOutput
    case skill
    case pathRule
    case web
    case webHint
}

public struct OrbitComposerActiveToken: Equatable, Sendable {
    public let trigger: OrbitComposerCompletionTrigger
    public let query: String
    /// UTF-16 range covering the trigger character + query to replace upon acceptance.
    public let replaceRange: NSRange

    public init(trigger: OrbitComposerCompletionTrigger, query: String, replaceRange: NSRange) {
        self.trigger = trigger
        self.query = query
        self.replaceRange = replaceRange
    }
}

public struct OrbitComposerCompletionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let trigger: OrbitComposerCompletionTrigger
    public let title: String
    public let subtitle: String
    public let badge: String?
    public let iconName: String
    /// Raw text inserted (e.g., `/plan`, `@Sources/App/OrbitMacApp.swift`, `@OrbitMacComposerLogic::resolveModelPresentation`).
    public let insertionText: String

    // Semantic metadata for grouped `/` slash commands & 10-kind `@` mentions
    public let kind: OrbitComposerCompletionItemKind
    public let slashCommandId: String?
    public let slashGroup: OrbitSlashCommandGroupId?
    public let argumentHint: String?
    public let isSkill: Bool
    public let isCustomCommand: Bool
    public let filePath: String?
    public let gitStatus: String?
    public let symbolKind: String?
    public let symbolContainer: String?
    public let startLine: Int?
    public let endLine: Int?
    public let symbolSignature: String?
    public let language: String?
    public let isBroadcast: Bool
    public let searchKeywords: [String]
    public let keepsMenuOpenOnSelect: Bool

    public init(
        id: String,
        trigger: OrbitComposerCompletionTrigger,
        title: String,
        subtitle: String,
        badge: String? = nil,
        iconName: String,
        insertionText: String,
        kind: OrbitComposerCompletionItemKind = .generic,
        slashCommandId: String? = nil,
        slashGroup: OrbitSlashCommandGroupId? = nil,
        argumentHint: String? = nil,
        isSkill: Bool = false,
        isCustomCommand: Bool = false,
        filePath: String? = nil,
        gitStatus: String? = nil,
        symbolKind: String? = nil,
        symbolContainer: String? = nil,
        startLine: Int? = nil,
        endLine: Int? = nil,
        symbolSignature: String? = nil,
        language: String? = nil,
        isBroadcast: Bool = false,
        searchKeywords: [String] = [],
        keepsMenuOpenOnSelect: Bool = false
    ) {
        self.id = id
        self.trigger = trigger
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.iconName = iconName
        self.insertionText = insertionText
        self.kind = kind
        self.slashCommandId = slashCommandId
        self.slashGroup = slashGroup
        self.argumentHint = argumentHint
        self.isSkill = isSkill
        self.isCustomCommand = isCustomCommand
        self.filePath = filePath
        self.gitStatus = gitStatus
        self.symbolKind = symbolKind
        self.symbolContainer = symbolContainer
        self.startLine = startLine
        self.endLine = endLine
        self.symbolSignature = symbolSignature
        self.language = language
        self.isBroadcast = isBroadcast
        self.searchKeywords = searchKeywords
        self.keepsMenuOpenOnSelect = keepsMenuOpenOnSelect
    }

    /// Converts a rich `@` completion item into an `OrbitInlineMentionTarget` for atomic highlighting & deletion.
    public var inlineMentionTarget: OrbitInlineMentionTarget? {
        guard trigger == .at else { return nil }
        let kindString: String = {
            switch kind {
            case .codeSymbol: return "code_symbol"
            case .file: return "file"
            case .folder, .folderHint: return "folder"
            case .agentHandle: return "workspace_peer"
            case .subagent: return "subagent"
            case .artifact: return "artifact"
            case .gitBranch: return "git_branch"
            case .gitCommit: return "git_commit"
            case .gitDiff: return "git_diff"
            case .gitStagedDiff: return "staged"
            case .pullRequest: return "pr"
            case .terminalOutput: return "terminal"
            case .skill: return "skill"
            case .pathRule: return "path_rule"
            case .web, .webHint: return "web"
            case .generic, .slashCommand: return "mention"
            }
        }()
        return OrbitInlineMentionTarget(
            token: insertionText,
            kind: kindString,
            path: filePath,
            symbolName: kind == .codeSymbol ? title : nil,
            startLine: startLine
        )
    }
}

/// Decoded Rust `WorkspaceSymbolsView` payload returned by `desktop.searchWorkspaceSymbolsJson`.
public struct OrbitWorkspaceSymbolSearchResponse: Decodable, Equatable, Sendable {
    public struct Entry: Decodable, Equatable, Sendable {
        public let name: String
        public let kind: String
        public let path: String
        public let startLine: Int
        public let endLine: Int
        public let signature: String?
        public let container: String?
        public let language: String?

        private enum CodingKeys: String, CodingKey {
            case name
            case kind
            case path
            case startLine = "start_line"
            case endLine = "end_line"
            case signature
            case container
            case language
        }
    }

    public let hostId: String?
    public let cwd: String?
    public let symbols: [Entry]
    public let truncated: Bool?

    private enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case cwd
        case symbols
        case truncated
    }
}

/// Canonical persisted inline `@mention` record shared across Composer views, Autocomplete
/// disambiguation, and Rust `composePrompt` context expansion.
public struct OrbitComposerInlineMentionRecord: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String { token }
    public let token: String
    public let kind: String
    public let path: String?
    public let label: String?
    public let symbolName: String?
    public let symbolKind: String?
    public let startLine: Int?
    public let endLine: Int?
    public let symbolContainer: String?
    public let symbolSignature: String?
    public let language: String?
    public let url: String?
    public let number: Int?
    public let title: String?
    public let staged: Bool?

    private enum CodingKeys: String, CodingKey {
        case token
        case kind
        case path
        case label
        case symbolName
        case symbol_name
        case symbolKind
        case symbol_kind
        case startLine
        case start_line
        case endLine
        case end_line
        case symbolContainer
        case symbol_container
        case container
        case symbolSignature
        case symbol_signature
        case signature
        case language
        case url
        case number
        case title
        case staged
    }

    public init(
        token: String,
        kind: String,
        path: String? = nil,
        label: String? = nil,
        symbolName: String? = nil,
        symbolKind: String? = nil,
        startLine: Int? = nil,
        endLine: Int? = nil,
        symbolContainer: String? = nil,
        symbolSignature: String? = nil,
        language: String? = nil,
        url: String? = nil,
        number: Int? = nil,
        title: String? = nil,
        staged: Bool? = nil
    ) {
        self.token = token
        self.kind = kind
        self.path = path
        self.label = label
        self.symbolName = symbolName
        self.symbolKind = symbolKind
        self.startLine = startLine
        self.endLine = endLine
        self.symbolContainer = symbolContainer
        self.symbolSignature = symbolSignature
        self.language = language
        self.url = url
        self.number = number
        self.title = title
        self.staged = staged
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.token = try container.decodeIfPresent(String.self, forKey: .token) ?? ""
        self.kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "file"
        self.path = try container.decodeIfPresent(String.self, forKey: .path)
        self.label = try container.decodeIfPresent(String.self, forKey: .label)
        self.symbolName = try container.decodeIfPresent(String.self, forKey: .symbolName)
            ?? (try container.decodeIfPresent(String.self, forKey: .symbol_name))
        self.symbolKind = try container.decodeIfPresent(String.self, forKey: .symbolKind)
            ?? (try container.decodeIfPresent(String.self, forKey: .symbol_kind))
        self.startLine = try container.decodeIfPresent(Int.self, forKey: .startLine)
            ?? (try container.decodeIfPresent(Int.self, forKey: .start_line))
        self.endLine = try container.decodeIfPresent(Int.self, forKey: .endLine)
            ?? (try container.decodeIfPresent(Int.self, forKey: .end_line))
        self.symbolContainer = try container.decodeIfPresent(String.self, forKey: .symbolContainer)
            ?? (try container.decodeIfPresent(String.self, forKey: .symbol_container))
            ?? (try container.decodeIfPresent(String.self, forKey: .container))
        self.symbolSignature = try container.decodeIfPresent(String.self, forKey: .symbolSignature)
            ?? (try container.decodeIfPresent(String.self, forKey: .symbol_signature))
            ?? (try container.decodeIfPresent(String.self, forKey: .signature))
        self.language = try container.decodeIfPresent(String.self, forKey: .language)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.number = try container.decodeIfPresent(Int.self, forKey: .number)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.staged = try container.decodeIfPresent(Bool.self, forKey: .staged)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(token, forKey: .token)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(path, forKey: .path)
        try container.encodeIfPresent(label, forKey: .label)
        try container.encodeIfPresent(symbolName, forKey: .symbolName)
        try container.encodeIfPresent(symbolKind, forKey: .symbolKind)
        try container.encodeIfPresent(startLine, forKey: .startLine)
        try container.encodeIfPresent(endLine, forKey: .endLine)
        try container.encodeIfPresent(symbolContainer, forKey: .symbolContainer)
        try container.encodeIfPresent(symbolSignature, forKey: .symbolSignature)
        try container.encodeIfPresent(language, forKey: .language)
        try container.encodeIfPresent(url, forKey: .url)
        try container.encodeIfPresent(number, forKey: .number)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(staged, forKey: .staged)
    }

    public var mentionTarget: OrbitInlineMentionTarget {
        OrbitInlineMentionTarget(
            token: token,
            kind: kind,
            path: path,
            symbolName: symbolName,
            startLine: startLine
        )
    }

    public static func decodeArray(from json: String?) -> [OrbitComposerInlineMentionRecord] {
        guard let json, !OrbitComposerDraftRecord.isEmptyJsonPayload(json),
              let data = json.data(using: .utf8) else {
            return []
        }
        do {
            return try JSONDecoder().decode([OrbitComposerInlineMentionRecord].self, from: data)
        } catch {
            return []
        }
    }

    public static func encodeArray(_ records: [OrbitComposerInlineMentionRecord]) -> String? {
        guard !records.isEmpty else { return nil }
        do {
            let data = try JSONEncoder().encode(records)
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

public enum OrbitComposerCompletionParser {
    /// Detects an active `/` or `@` completion token immediately preceding `cursorUtf16Offset`.
    /// Rejects mid-word triggers (e.g. `user@domain.com`, `https://foo/bar`) and whitespace-broken tokens.
    public static func activeToken(in text: String, cursorUtf16Offset: Int) -> OrbitComposerActiveToken? {
        activeToken(
            in: text,
            cursorUtf16Offset: cursorUtf16Offset,
            allowMultilineSlash: true,
            hasActiveDirective: false
        )
    }

    /// Extended trigger parser allowing start-of-input-only `/` mode and suppression while a directive chip is active.
    public static func activeToken(
        in text: String,
        cursorUtf16Offset: Int,
        allowMultilineSlash: Bool,
        hasActiveDirective: Bool
    ) -> OrbitComposerActiveToken? {
        let ns = text as NSString
        let length = ns.length
        let clampedCursor = min(max(0, cursorUtf16Offset), length)
        guard clampedCursor > 0 else { return nil }

        // Walk backward to the nearest whitespace or newline boundary.
        var scan = clampedCursor
        while scan > 0 {
            let unit = ns.character(at: scan - 1)
            if isWhitespaceUtf16(unit) {
                break
            }
            scan -= 1
        }
        guard scan < clampedCursor else { return nil }

        let firstUnit = ns.character(at: scan)
        let trigger: OrbitComposerCompletionTrigger
        if firstUnit == 0x2F /* '/' */ {
            guard !hasActiveDirective else { return nil }
            if scan > 0 {
                if allowMultilineSlash {
                    let before = ns.character(at: scan - 1)
                    if before != 0x0A /* '\n' */ && before != 0x0D /* '\r' */ {
                        return nil
                    }
                } else {
                    // Only leading whitespace before `/` at start of input.
                    var idx = 0
                    while idx < scan {
                        if !isWhitespaceUtf16(ns.character(at: idx)) {
                            return nil
                        }
                        idx += 1
                    }
                }
            }
            trigger = .slash
        } else if firstUnit == 0x40 /* '@' */ {
            trigger = .at
        } else {
            return nil
        }

        let tokenRange = NSRange(location: scan, length: clampedCursor - scan)
        let queryRange = NSRange(location: scan + 1, length: max(0, clampedCursor - scan - 1))
        let query = ns.substring(with: queryRange)
        return OrbitComposerActiveToken(trigger: trigger, query: query, replaceRange: tokenRange)
    }

    /// Formats the exact text inserted into the composer editor for `item` (quoting `@` paths
    /// containing spaces and appending a trailing space for terminal completions).
    public static func formattedInsertionText(for item: OrbitComposerCompletionItem) -> String {
        if item.keepsMenuOpenOnSelect
            || item.kind == .folderHint
            || item.kind == .webHint
            || item.insertionText == "@folder:"
            || item.insertionText == "@web:https://" {
            return item.insertionText
        }
        if item.trigger == .at && item.insertionText.hasPrefix("@") {
            let payload = String(item.insertionText.dropFirst())
            if payload.contains(" ") && !(payload.hasPrefix("\"") && payload.hasSuffix("\"")) {
                return "@\"\(payload)\" "
            }
        }
        return item.insertionText.hasSuffix(" ") ? item.insertionText : "\(item.insertionText) "
    }

    /// Replaces `token.replaceRange` with `item.insertionText` (quoting `@` paths containing spaces)
    /// plus a trailing space (except prefix-hint items like `@folder:` or `@web:https://`), returning
    /// the updated string and new UTF-16 cursor offset.
    public static func apply(
        item: OrbitComposerCompletionItem,
        replacing token: OrbitComposerActiveToken,
        in text: String
    ) -> (text: String, cursorUtf16Offset: Int) {
        let ns = text as NSString
        let safeLoc = min(max(0, token.replaceRange.location), ns.length)
        let safeLen = min(max(0, token.replaceRange.length), max(0, ns.length - safeLoc))
        let safeRange = NSRange(location: safeLoc, length: safeLen)

        let formattedInsertion = formattedInsertionText(for: item)
        let updated = ns.replacingCharacters(in: safeRange, with: formattedInsertion)
        let nextCursor = safeLoc + (formattedInsertion as NSString).length
        return (updated, nextCursor)
    }

    private static func isWhitespaceUtf16(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0x0C
    }
}

/// Pre-indexed completion entry so `@` / `/` autocomplete ranking performs zero per-keystroke
/// `.lowercased()`, `NSString`, or `CharacterSet` allocations across large workspaces.
public struct OrbitComposerIndexedItem: Equatable, Sendable {
    public let item: OrbitComposerCompletionItem
    public let titleLower: String
    public let strippedTitle: String
    public let insertLower: String
    public let subLower: String
    public let keywordsLower: [String]
    public let titleCount: Int

    public init(item: OrbitComposerCompletionItem) {
        self.item = item
        let tLower = item.title.lowercased()
        self.titleLower = tLower
        self.strippedTitle = OrbitComposerCompletionRanker.stripTriggerMarkers(tLower)
        self.insertLower = item.insertionText.lowercased()
        self.subLower = item.subtitle.lowercased()
        self.keywordsLower = item.searchKeywords.map { $0.lowercased() }
        self.titleCount = item.title.count
    }
}

/// Precomputed `@` file index built once whenever the workspace file list changes.
public struct OrbitComposerIndexedWorkspaceFiles: Sendable {
    public let entries: [OrbitComposerIndexedItem]
    public let folderEntries: [OrbitComposerIndexedItem]

    public static let empty = OrbitComposerIndexedWorkspaceFiles(entries: [], folderEntries: [])

    public init(entries: [OrbitComposerIndexedItem], folderEntries: [OrbitComposerIndexedItem] = []) {
        self.entries = entries
        self.folderEntries = folderEntries
    }
}

/// Extra local `@` context sources supplementing Rust `rankMentionCandidatesWithWorkspace`
/// so all 10 mention kinds (files, folders, symbols, agents, subagents, artifacts, git branches,
/// git commits/diffs, terminal outputs, skills) are always first-class.
public struct OrbitComposerRichMentionContext: Sendable {
    public let subagents: [FfiProviderSubagentDescriptor]
    public let artifacts: [FfiArtifactSummary]
    public let activeBranch: String?
    public let gitReview: FfiGitReview?
    public let terminals: [FfiTerminalSummary]
    public let managedSkills: [FfiManagedSkillRecord]
    public let existingInlineMentions: [OrbitInlineMentionTarget]
    public let currentDraftText: String

    public init(
        subagents: [FfiProviderSubagentDescriptor] = [],
        artifacts: [FfiArtifactSummary] = [],
        activeBranch: String? = nil,
        gitReview: FfiGitReview? = nil,
        terminals: [FfiTerminalSummary] = [],
        managedSkills: [FfiManagedSkillRecord] = [],
        existingInlineMentions: [OrbitInlineMentionTarget] = [],
        currentDraftText: String = ""
    ) {
        self.subagents = subagents
        self.artifacts = artifacts
        self.activeBranch = activeBranch
        self.gitReview = gitReview
        self.terminals = terminals
        self.managedSkills = managedSkills
        self.existingInlineMentions = existingInlineMentions
        self.currentDraftText = currentDraftText
    }
}

/// Isolated observable box for Composer autocomplete strip state so arrow-key selection updates
/// (`↑`/`↓`) invalidate ONLY `OrbitMacComposerAutocompleteStrip` and never re-render the
/// entire `OrbitMacComposerBarView` or bridge `NSTextView`.
@MainActor
@Observable
final class OrbitMacComposerAutocompleteState {
    var activeToken: OrbitComposerActiveToken? = nil
    var items: [OrbitComposerCompletionItem] = []
    var selectedIndex: Int = 0
    var isSearchingSymbols: Bool = false
    var showEmptySymbolState: Bool = false
    var managedSkills: [FfiManagedSkillRecord] = []

    @ObservationIgnored var dismissedToken: OrbitComposerActiveToken? = nil
    @ObservationIgnored var cachedWorkspaceFileIndex: OrbitComposerIndexedWorkspaceFiles = .empty
    @ObservationIgnored var cachedWorkspaceFilesVersion: UInt64 = .max
    @ObservationIgnored var cachedSlashIndex: [OrbitComposerIndexedItem] = []
    @ObservationIgnored var cachedSlashCommandsVersion: UInt64 = .max
    @ObservationIgnored var cachedSlashSkillsCount: Int = -1
    @ObservationIgnored var cachedSlashIsDraft: Bool? = nil
    @ObservationIgnored var cachedAgentIndex: [OrbitComposerIndexedItem] = []
    @ObservationIgnored var cachedAgentSidebarVersion: UInt64 = .max
    @ObservationIgnored var loadedManagedSkillsScopeKey: String? = nil
    @ObservationIgnored private var managedSkillsTask: Task<Void, Never>? = nil
    @ObservationIgnored private var rustRankTask: Task<Void, Never>? = nil
    @ObservationIgnored private var symbolSearchTask: Task<Void, Never>? = nil
    @ObservationIgnored private var asyncMentionGeneration: UInt64 = 0
    @ObservationIgnored private var latestBaseAtItems: [OrbitComposerCompletionItem] = []
    @ObservationIgnored private var latestSymbolItems: [OrbitComposerCompletionItem] = []

    var isVisible: Bool {
        guard activeToken != nil else { return false }
        return !items.isEmpty || isSearchingSymbols || showEmptySymbolState
    }

    var clampedSelectedIndex: Int {
        items.isEmpty ? 0 : min(max(0, selectedIndex), items.count - 1)
    }

    func setActiveToken(_ nextToken: OrbitComposerActiveToken?) {
        if activeToken != nextToken {
            activeToken = nextToken
        }
        if nextToken == nil {
            cancelAsyncTasks()
            if !items.isEmpty { items = [] }
            if selectedIndex != 0 { selectedIndex = 0 }
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }
        }
    }

    func recomputeItems(
        for token: OrbitComposerActiveToken?,
        slashCommands: [FfiSlashCommand],
        slashCommandsVersion: UInt64,
        workspaceFiles: [String],
        workspaceFilesVersion: UInt64,
        sidebarSnapshotVersion: UInt64,
        agentHandlesProvider: () -> [(handle: String, title: String, hostName: String)],
        isDraftSession: Bool = false,
        richContext: OrbitComposerRichMentionContext? = nil
    ) {
        guard let token else {
            cancelAsyncTasks()
            if !items.isEmpty { items = [] }
            if selectedIndex != 0 { selectedIndex = 0 }
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }
            return
        }
        if let dismissedToken,
           dismissedToken.trigger == token.trigger,
           dismissedToken.replaceRange == token.replaceRange {
            cancelAsyncTasks()
            if !items.isEmpty { items = [] }
            if selectedIndex != 0 { selectedIndex = 0 }
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }
            return
        }

        switch token.trigger {
        case .slash:
            cancelAsyncTasks()
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }

            let activeSkills = richContext?.managedSkills ?? managedSkills
            if cachedSlashCommandsVersion != slashCommandsVersion
                || cachedSlashSkillsCount != activeSkills.count
                || cachedSlashIsDraft != isDraftSession {
                cachedSlashCommandsVersion = slashCommandsVersion
                cachedSlashSkillsCount = activeSkills.count
                cachedSlashIsDraft = isDraftSession
                cachedSlashIndex = OrbitComposerCompletionRanker.buildSlashCommandIndex(
                    slashCommands,
                    managedSkills: activeSkills,
                    isDraftSession: isDraftSession
                )
            }

            let slashLimit = token.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 64 : 16
            let ranked = OrbitComposerCompletionRanker.rankSlashEntries(
                cachedSlashIndex,
                query: token.query,
                limit: slashLimit
            )
            if items != ranked {
                items = ranked
            }
            if selectedIndex != 0 {
                selectedIndex = 0
            }

        case .at:
            if cachedWorkspaceFilesVersion != workspaceFilesVersion {
                cachedWorkspaceFilesVersion = workspaceFilesVersion
                cachedWorkspaceFileIndex = OrbitComposerCompletionRanker.buildWorkspaceFileIndex(workspaceFiles)
            }
            if cachedAgentSidebarVersion != sidebarSnapshotVersion {
                cachedAgentSidebarVersion = sidebarSnapshotVersion
                cachedAgentIndex = OrbitComposerCompletionRanker.buildAgentHandleIndex(agentHandlesProvider())
            }

            let parsedSym = OrbitSymbolMentionsLogic.parseSymbolMentionQuery(token.query)
            if parsedSym.symbolOnly {
                latestBaseAtItems = []
                if items != latestSymbolItems {
                    items = latestSymbolItems
                }
                showEmptySymbolState = latestSymbolItems.isEmpty && !isSearchingSymbols
                if selectedIndex != 0 { selectedIndex = 0 }
                return
            }

            showEmptySymbolState = false
            let extraEntries = richContext.map {
                OrbitComposerCompletionRanker.buildRichMentionContextIndex(
                    $0,
                    folderEntries: cachedWorkspaceFileIndex.folderEntries
                )
            } ?? []
            let ranked = OrbitComposerCompletionRanker.rankIndexed(
                trigger: .at,
                query: token.query,
                slashEntries: [],
                agentEntries: cachedAgentIndex,
                fileEntries: cachedWorkspaceFileIndex.entries,
                extraAtEntries: extraEntries,
                limit: 16
            )
            latestBaseAtItems = ranked
            if items != ranked {
                items = ranked
            }
            if selectedIndex != 0 {
                selectedIndex = 0
            }
        }
    }

    /// Lazily hydrates live managed skills/custom commands off `@MainActor` via `OrbitCoreExecutor`.
    func ensureManagedSkillsLoaded(store: OrbitMacAppStore) {
        guard let hostId = store.activeComposerHostId,
              !hostId.isEmpty,
              let core = store.session?.core else {
            return
        }
        let cwd = store.activeCwd
        let scopeKey = "\(hostId)::\(cwd)"
        guard loadedManagedSkillsScopeKey != scopeKey else { return }
        loadedManagedSkillsScopeKey = scopeKey

        managedSkillsTask?.cancel()
        managedSkillsTask = Task { @MainActor [weak self] in
            let fetched: [FfiManagedSkillRecord]? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                do {
                    return try core.listManagedSkills(hostId: hostId, cwd: cwd.isEmpty ? nil : cwd)
                } catch {
                    return nil
                }
            }
            guard let self, !Task.isCancelled, self.loadedManagedSkillsScopeKey == scopeKey else { return }
            guard let fetched else { return }
            if self.managedSkills != fetched {
                self.managedSkills = fetched
                self.cachedSlashSkillsCount = -1
                if let token = self.activeToken {
                    self.recomputeItems(
                        for: token,
                        slashCommands: store.slashCommands,
                        slashCommandsVersion: store.slashCommandsVersion,
                        workspaceFiles: store.activeWorkspaceFiles,
                        workspaceFilesVersion: store.workspaceFilesVersion,
                        sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
                        agentHandlesProvider: { store.autocompleteAgentHandles },
                        isDraftSession: store.isDraftNewSession,
                        richContext: Self.buildStoreRichContext(store: store, managedSkills: fetched)
                    )
                }
            }
        }
    }

    /// Runs off-MainActor Rust `rankMentionCandidatesWithWorkspace` (35ms debounce) AND
    /// `desktop.searchWorkspaceSymbolsJson` (120ms debounce) for rich 10-kind `@` mentions & symbols.
    func scheduleAsyncAtEnrichment(for token: OrbitComposerActiveToken, store: OrbitMacAppStore) {
        guard token.trigger == .at,
              let hostId = store.activeComposerHostId,
              !hostId.isEmpty,
              let session = store.session else {
            return
        }

        asyncMentionGeneration &+= 1
        let gen = asyncMentionGeneration
        rustRankTask?.cancel()
        symbolSearchTask?.cancel()

        let cwd = store.activeCwd
        let workspaceId = store.activeAgent?.workspaceId
        let activeAgentId = store.activeAgent?.agentId
        let rawQuery = token.query
        let parsedSym = OrbitSymbolMentionsLogic.parseSymbolMentionQuery(rawQuery)
        let richCtx = Self.buildStoreRichContext(store: store, managedSkills: managedSkills)

        // 1. Debounced 35ms Rust `rankMentionCandidatesWithWorkspace` (files + git status + folders + peers + path rules + diffs + PR + web + terminal).
        if !parsedSym.symbolOnly {
            let core = session.core
            rustRankTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 35_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.asyncMentionGeneration == gen else { return }
                let rustCandidates: [FfiMentionCandidate] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.rankMentionCandidatesWithWorkspace(
                        hostId: hostId,
                        cwd: cwd,
                        query: rawQuery,
                        limit: 16,
                        workspaceId: workspaceId,
                        activeAgentId: activeAgentId
                    )
                }
                guard !Task.isCancelled, self.asyncMentionGeneration == gen else { return }
                let converted = rustCandidates.map(OrbitComposerCompletionRanker.completionItem(from:))
                let extraLocal = OrbitComposerCompletionRanker.rankRichExtrasOnly(
                    query: rawQuery,
                    context: richCtx,
                    excludingKeys: Set(converted.map(\.insertionText)),
                    limit: 6
                )
                let mergedBase = OrbitComposerCompletionRanker.dedupePreservingOrder(
                    converted + extraLocal + self.latestBaseAtItems,
                    limit: 16
                )
                self.latestBaseAtItems = mergedBase
                self.applyMergedAtItems(symbolOnly: false)
            }
        }

        // 2. Debounced 120ms Rust `searchWorkspaceSymbolsJson` for `@sym:` / `@#` or unified >=2 char queries.
        let shouldQuerySymbols = parsedSym.symbolOnly || parsedSym.query.count >= 2
        if shouldQuerySymbols {
            let desktop = session.desktop
            isSearchingSymbols = true
            showEmptySymbolState = false
            symbolSearchTask = Task { @MainActor [weak self, weak store] in
                do {
                    try await Task.sleep(nanoseconds: 120_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.asyncMentionGeneration == gen else { return }
                let reqPayload: [String: Any] = [
                    "host_id": hostId,
                    "cwd": cwd,
                    "query": parsedSym.query,
                    "limit": 24,
                ]
                let reqJson: String
                do {
                    let reqData = try JSONSerialization.data(withJSONObject: reqPayload)
                    guard let encoded = String(data: reqData, encoding: .utf8) else {
                        self.isSearchingSymbols = false
                        return
                    }
                    reqJson = encoded
                } catch {
                    self.isSearchingSymbols = false
                    return
                }
                let decoded: OrbitWorkspaceSymbolSearchResponse? = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    do {
                        let json = try desktop.searchWorkspaceSymbolsJson(reqJson: reqJson)
                        guard let data = json.data(using: .utf8) else { return nil }
                        return try JSONDecoder().decode(OrbitWorkspaceSymbolSearchResponse.self, from: data)
                    } catch {
                        return nil
                    }
                }
                guard !Task.isCancelled, self.asyncMentionGeneration == gen else { return }
                self.isSearchingSymbols = false

                let liveInlineMentions = store.map {
                    OrbitComposerInlineMentionRecord
                        .decodeArray(from: $0.composer.inlineMentionsJson)
                        .map(\.mentionTarget)
                } ?? richCtx.existingInlineMentions
                let liveDraftText = store?.composer.text ?? richCtx.currentDraftText

                let entries = decoded?.symbols ?? []
                let symbolItems = entries.map { entry in
                    OrbitComposerCompletionRanker.completionItem(
                        fromSymbol: entry,
                        existingInlineMentions: liveInlineMentions,
                        currentDraftText: liveDraftText
                    )
                }
                self.latestSymbolItems = symbolItems
                self.applyMergedAtItems(symbolOnly: parsedSym.symbolOnly)
                if parsedSym.symbolOnly && symbolItems.isEmpty {
                    self.showEmptySymbolState = true
                }
            }
        } else {
            latestSymbolItems = []
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }
        }
    }

    static func buildStoreRichContext(
        store: OrbitMacAppStore,
        managedSkills: [FfiManagedSkillRecord]
    ) -> OrbitComposerRichMentionContext {
        let hostDetail = store.activeComposerHostId.flatMap { store.fleet.hostDetailsById[$0] }
        let subagents: [FfiProviderSubagentDescriptor] = {
            guard let detail = hostDetail else { return [] }
            if let agentId = store.activeAgent?.agentId,
               let scoped = detail.providerSubagents[agentId] {
                return scoped
            }
            return Array(detail.providerSubagents.values.joined().prefix(12))
        }()
        let artifacts = !store.activeArtifacts.isEmpty
            ? store.activeArtifacts
            : (hostDetail?.artifacts ?? [])
        let terminals = hostDetail?.terminals ?? []

        let existingInlineMentions = OrbitComposerInlineMentionRecord
            .decodeArray(from: store.composer.inlineMentionsJson)
            .map(\.mentionTarget)

        return OrbitComposerRichMentionContext(
            subagents: subagents,
            artifacts: artifacts,
            activeBranch: store.activeBranch,
            gitReview: store.activeGitReview,
            terminals: terminals,
            managedSkills: managedSkills,
            existingInlineMentions: existingInlineMentions,
            currentDraftText: store.composer.text
        )
    }

    private func applyMergedAtItems(symbolOnly: Bool) {
        let baseCandidates = latestBaseAtItems.enumerated().map { idx, item in
            OrbitMentionCandidateItem(
                key: item.id,
                kind: item.kind.rawValue,
                tokenLabel: item.insertionText,
                title: item.title,
                subtitle: item.subtitle,
                filePath: item.filePath ?? "",
                score: 1000 - idx
            )
        }
        let symCandidates = latestSymbolItems.enumerated().map { idx, item in
            OrbitMentionCandidateItem(
                key: item.id,
                kind: "code_symbol",
                tokenLabel: item.insertionText,
                title: item.title,
                subtitle: item.subtitle,
                filePath: item.filePath ?? "",
                score: 900 - idx
            )
        }
        let mergedOrder = OrbitSymbolMentionsLogic.mergeMentionCandidates(
            baseCandidates: baseCandidates,
            symbolCandidates: symCandidates,
            symbolOnly: symbolOnly,
            maxTotal: 16
        )
        var lookup: [String: OrbitComposerCompletionItem] = [:]
        lookup.reserveCapacity(latestBaseAtItems.count + latestSymbolItems.count)
        for item in latestBaseAtItems { lookup[item.id] = item }
        for item in latestSymbolItems { lookup[item.id] = item }

        let resolved = mergedOrder.compactMap { lookup[$0.key] }
        if items != resolved {
            items = resolved
            if selectedIndex >= resolved.count {
                selectedIndex = 0
            }
        }
    }

    func moveSelection(delta: Int) {
        guard !items.isEmpty else { return }
        let count = items.count
        let next = (clampedSelectedIndex + delta % count + count) % count
        if selectedIndex != next {
            selectedIndex = next
        }
    }

    func dismissCurrent() {
        cancelAsyncTasks()
        if let token = activeToken {
            dismissedToken = token
        }
        if !items.isEmpty {
            items = []
        }
        if selectedIndex != 0 {
            selectedIndex = 0
        }
        if isSearchingSymbols { isSearchingSymbols = false }
        if showEmptySymbolState { showEmptySymbolState = false }
    }

    func clearDismissal() {
        dismissedToken = nil
    }

    func reset() {
        cancelAsyncTasks()
        dismissedToken = nil
        latestBaseAtItems = []
        latestSymbolItems = []
        if activeToken != nil { activeToken = nil }
        if !items.isEmpty { items = [] }
        if selectedIndex != 0 { selectedIndex = 0 }
        if isSearchingSymbols { isSearchingSymbols = false }
        if showEmptySymbolState { showEmptySymbolState = false }
    }

    private func cancelAsyncTasks() {
        asyncMentionGeneration &+= 1
        rustRankTask?.cancel()
        rustRankTask = nil
        symbolSearchTask?.cancel()
        symbolSearchTask = nil
    }
}

public enum OrbitComposerCompletionRanker {
    /// Zero-`CharacterSet` strip of leading/trailing `/` and `@` markers.
    static func stripTriggerMarkers(_ lower: String) -> String {
        var sub = lower[...]
        while let first = sub.first, first == "/" || first == "@" {
            sub = sub.dropFirst()
        }
        while let last = sub.last, last == "/" || last == "@" {
            sub = sub.dropLast()
        }
        return String(sub)
    }

    /// Semantic Apple SF Symbol for workspace files by extension / filename.
    public static func semanticFileSymbol(for filename: String) -> String {
        let lower = filename.lowercased()
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.") { return "shippingbox" }
        if lower == "makefile" || lower == "cargo.toml" || lower == "package.json" || lower == "project.yml" {
            return "wrench.and.screwdriver"
        }
        if lower.hasPrefix(".env") || lower.hasPrefix(".git") { return "gearshape" }
        let ext = (lower as NSString).pathExtension
        switch ext {
        case "swift", "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "c", "h", "cpp", "hpp", "m", "mm", "java", "kt", "rb", "zig":
            return "chevron.left.forwardslash.chevron.right"
        case "json", "jsonc", "toml", "yaml", "yml", "plist", "xcstrings", "xml":
            return "curlybraces"
        case "md", "mdx", "txt", "rst":
            return "doc.richtext"
        case "sh", "zsh", "bash", "fish":
            return "apple.terminal"
        case "css", "scss", "html", "svg":
            return "paintbrush"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "ico":
            return "photo"
        case "pdf":
            return "doc.text.fill"
        case "sql", "sqlite", "db":
            return "cylinder"
        case "lock":
            return "lock.doc"
        default:
            return "doc.text"
        }
    }

    public static func slashGroupTitle(for group: OrbitSlashCommandGroupId) -> String {
        switch group {
        case .session:
            return OrbitL10n.tr("composer.slashGroupSession", defaultValue: "Modes")
        case .workflows:
            return OrbitL10n.tr("composer.slashGroupWorkflows", defaultValue: "Workflow")
        case .orchestration:
            return OrbitL10n.tr("composer.slashGroupOrchestration", defaultValue: "Orchestration")
        case .tools:
            return OrbitL10n.tr("composer.slashGroupTools", defaultValue: "Workspace")
        case .skills:
            return OrbitL10n.tr("composer.slashGroupSkills", defaultValue: "Skills")
        case .commands:
            return OrbitL10n.tr("composer.slashGroupCommands", defaultValue: "Utilities")
        }
    }

    public static func defaultArgumentHint(forSlashCommandId id: String) -> String? {
        switch id.lowercased() {
        case "goal": return "<objective>"
        case "btw": return "<question>"
        case "plan": return "<task>"
        case "fork": return "[worktree]"
        case "review": return "[focus]"
        case "compact": return "[focus]"
        case "orbit", "orbit-handoff": return "<task>"
        case "orbit-committee": return "<proposal>"
        case "orbit-advisor": return "<question>"
        default: return nil
        }
    }

    public static func isSlashModeActive(commandId: String?, activeMode: FfiSessionMode) -> Bool {
        guard let id = commandId?.lowercased() else { return false }
        let normalized = OrbitMacComposerLogic.normalizePermissionMode(activeMode)
        switch id {
        case "supervised", "default":
            return normalized == .default || normalized == .plan
        case "auto":
            return normalized == .auto
        case "edits", "accept-edits", "accept_edits":
            return normalized == .acceptEdits
        case "full", "full-access", "full_access":
            return normalized == .fullAccess
        default:
            return false
        }
    }

    public static func buildWorkspaceFileIndex(_ workspaceFiles: [String]) -> OrbitComposerIndexedWorkspaceFiles {
        guard !workspaceFiles.isEmpty else { return .empty }
        var entries: [OrbitComposerIndexedItem] = []
        entries.reserveCapacity(workspaceFiles.count)
        var seenPaths: Set<String> = []
        seenPaths.reserveCapacity(workspaceFiles.count)
        var dirCounts: [String: Int] = [:]

        for file in workspaceFiles {
            let clean = file.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seenPaths.insert(clean).inserted else { continue }
            let filename: String
            let dir: String
            if let slashIdx = clean.lastIndex(of: "/") {
                let nameStart = clean.index(after: slashIdx)
                let tail = String(clean[nameStart...])
                filename = tail.isEmpty ? clean : tail
                let head = String(clean[..<slashIdx])
                dir = head.isEmpty || head == "." ? clean : head
                var cursor = head
                while !cursor.isEmpty && cursor != "." {
                    dirCounts[cursor, default: 0] += 1
                    if let prevSlash = cursor.lastIndex(of: "/") {
                        cursor = String(cursor[..<prevSlash])
                    } else {
                        break
                    }
                }
            } else {
                filename = clean
                dir = clean
            }
            let item = OrbitComposerCompletionItem(
                id: "file:\(clean)",
                trigger: .at,
                title: filename,
                subtitle: dir,
                badge: "File",
                iconName: semanticFileSymbol(for: filename),
                insertionText: "@\(clean)",
                kind: .file,
                filePath: clean
            )
            entries.append(OrbitComposerIndexedItem(item: item))
        }

        let folderEntries: [OrbitComposerIndexedItem] = dirCounts
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(256)
            .map { dir, count in
                let subtitle = count == 1 ? "1 file" : "\(count) files"
                let item = OrbitComposerCompletionItem(
                    id: "folder:\(dir)",
                    trigger: .at,
                    title: "\(dir)/",
                    subtitle: subtitle,
                    badge: OrbitL10n.tr("composer.mentionBadgeFolder", defaultValue: "Folder"),
                    iconName: "folder",
                    insertionText: "@folder:\(dir)",
                    kind: .folder,
                    filePath: dir
                )
                return OrbitComposerIndexedItem(item: item)
            }

        return OrbitComposerIndexedWorkspaceFiles(entries: entries, folderEntries: folderEntries)
    }

    public static func buildAgentHandleIndex(
        _ agentHandles: [(handle: String, title: String, hostName: String)]
    ) -> [OrbitComposerIndexedItem] {
        guard !agentHandles.isEmpty else { return [] }
        var entries: [OrbitComposerIndexedItem] = []
        entries.reserveCapacity(agentHandles.count)
        var idCounts: [String: Int] = [:]
        for peer in agentHandles {
            let cleanHandle = peer.handle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanHandle.isEmpty else { continue }
            let baseId = "agent:\(cleanHandle):\(peer.hostName)"
            let seenCount = idCounts[baseId, default: 0]
            idCounts[baseId] = seenCount + 1
            let uniqueId = seenCount == 0 ? baseId : "\(baseId)#\(seenCount)"
            let isBroadcast = cleanHandle.lowercased() == "all"
            let item = OrbitComposerCompletionItem(
                id: uniqueId,
                trigger: .at,
                title: "@\(cleanHandle)",
                subtitle: peer.title.isEmpty ? peer.hostName : "\(peer.title) · \(peer.hostName)",
                badge: isBroadcast
                    ? OrbitL10n.tr("composer.mentionBadgeBroadcast", defaultValue: "Broadcast")
                    : "Agent",
                iconName: isBroadcast ? "person.2" : "sparkles",
                insertionText: "@\(cleanHandle)",
                kind: .agentHandle,
                isBroadcast: isBroadcast
            )
            entries.append(OrbitComposerIndexedItem(item: item))
        }
        return entries
    }

    public static func buildSlashCommandIndex(_ slashCommands: [FfiSlashCommand]) -> [OrbitComposerIndexedItem] {
        buildSlashCommandIndex(slashCommands, managedSkills: [], isDraftSession: false)
    }

    public static func buildSlashCommandIndex(
        _ slashCommands: [FfiSlashCommand],
        managedSkills: [FfiManagedSkillRecord],
        isDraftSession: Bool
    ) -> [OrbitComposerIndexedItem] {
        let disabledSlugs: Set<String> = Set(
            managedSkills
                .filter { !$0.enabled }
                .map { $0.slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )

        var entries: [OrbitComposerIndexedItem] = []
        var idCounts: [String: Int] = [:]
        var seenCommands: Set<String> = []

        if slashCommands.isEmpty {
            for fallback in fallbackSlashCommands {
                let cmdId = fallback.slashCommandId ?? fallback.id
                if isDraftSession && OrbitSlashCommandLogic.sessionRequiredIds.contains(cmdId) {
                    continue
                }
                if disabledSlugs.contains(cmdId.lowercased()) { continue }
                seenCommands.insert(fallback.insertionText.lowercased())
                entries.append(OrbitComposerIndexedItem(item: fallback))
            }
        } else {
            entries.reserveCapacity(slashCommands.count + managedSkills.count)
            for cmd in slashCommands {
                let normalized = cmd.command.hasPrefix("/") ? cmd.command : "/\(cmd.command)"
                let slug = String(normalized.dropFirst()).lowercased()
                let canonicalId = normalizeSlashCommandId(cmd.id, slug: slug)
                let logicItem = OrbitSlashCommandItem(
                    id: canonicalId,
                    command: normalized,
                    label: cmd.label,
                    description: cmd.description,
                    iconKey: cmd.iconKey,
                    keywords: cmd.keywords
                )
                if isDraftSession && OrbitSlashCommandLogic.isSessionRequired(logicItem) {
                    continue
                }
                if disabledSlugs.contains(slug) || disabledSlugs.contains(canonicalId) {
                    continue
                }
                let group = OrbitSlashCommandLogic.resolveGroup(logicItem)
                let symbol = OrbitSlashCommandLogic.sfSymbolName(id: canonicalId, iconKey: cmd.iconKey)
                let baseId = "slash:\(cmd.id)"
                let seenCount = idCounts[baseId, default: 0]
                idCounts[baseId] = seenCount + 1
                let uniqueId = seenCount == 0 ? baseId : "\(baseId)#\(seenCount)"
                let shortcutBadge: String? = cmd.shortcutKey.flatMap { key in
                    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : (trimmed.hasPrefix("⌘") ? trimmed : "⌘\(trimmed)")
                }
                seenCommands.insert(normalized.lowercased())
                let item = OrbitComposerCompletionItem(
                    id: uniqueId,
                    trigger: .slash,
                    title: normalized,
                    subtitle: cmd.description.isEmpty ? cmd.label : cmd.description,
                    badge: shortcutBadge,
                    iconName: symbol,
                    insertionText: normalized,
                    kind: .slashCommand,
                    slashCommandId: canonicalId,
                    slashGroup: group,
                    argumentHint: defaultArgumentHint(forSlashCommandId: canonicalId),
                    isSkill: group == .skills,
                    isCustomCommand: group == .commands,
                    searchKeywords: cmd.keywords
                )
                entries.append(OrbitComposerIndexedItem(item: item))
            }
        }

        // Merge live enabled managed skills & `.claude/commands/*.md` custom commands
        for skill in managedSkills where skill.enabled {
            let cleanSlug = skill.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanSlug.isEmpty else { continue }
            let cmdStr = "/\(cleanSlug)"
            guard seenCommands.insert(cmdStr.lowercased()).inserted else { continue }
            let isCmd = skill.isCommand
            let logicId = isCmd ? "cmd:\(cleanSlug)" : "skill:\(cleanSlug)"
            let iconKey = isCmd ? "command" : "skill"
            let group: OrbitSlashCommandGroupId = isCmd ? .commands : .skills
            let symbol = OrbitSlashCommandLogic.sfSymbolName(id: logicId, iconKey: iconKey)
            let badge = isCmd
                ? OrbitL10n.tr("composer.slashBadgeCommand", defaultValue: "Command")
                : OrbitL10n.tr("composer.slashBadgeSkill", defaultValue: "Skill")
            let desc = skill.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let item = OrbitComposerCompletionItem(
                id: logicId,
                trigger: .slash,
                title: cmdStr,
                subtitle: desc.isEmpty ? skill.name : desc,
                badge: badge,
                iconName: symbol,
                insertionText: cmdStr,
                kind: isCmd ? .slashCommand : .skill,
                slashCommandId: logicId,
                slashGroup: group,
                argumentHint: skill.argumentHint,
                isSkill: !isCmd,
                isCustomCommand: isCmd,
                filePath: skill.path,
                searchKeywords: skill.triggers + [skill.name, cleanSlug]
            )
            entries.append(OrbitComposerIndexedItem(item: item))
        }

        return entries
    }

    private static func normalizeSlashCommandId(_ rawId: String, slug: String) -> String {
        let lower = rawId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "accept-edits" || lower == "accept_edits" || slug == "accept-edits" {
            return "edits"
        }
        if lower == "full-access" || lower == "full_access" || slug == "full-access" {
            return "full"
        }
        return lower.isEmpty ? slug : lower
    }

    /// Converts a Rust `FfiMentionCandidate` into a semantic `OrbitComposerCompletionItem`.
    public static func completionItem(from candidate: FfiMentionCandidate) -> OrbitComposerCompletionItem {
        let kind: OrbitComposerCompletionItemKind
        let iconName: String
        let badge: String?
        let title: String
        let subtitle: String
        let keepsOpen: Bool
        let isBroadcast = candidate.tokenLabel == "@all"

        switch candidate.kind.lowercased() {
        case "file":
            kind = .file
            let path = candidate.filePath.isEmpty ? candidate.title : candidate.filePath
            let base = (path as NSString).lastPathComponent
            let dir = (path as NSString).deletingLastPathComponent
            title = base.isEmpty ? path : base
            subtitle = (dir.isEmpty || dir == ".") ? candidate.subtitle : dir
            iconName = semanticFileSymbol(for: title)
            badge = candidate.gitStatus.isEmpty ? "File" : candidate.gitStatus
            keepsOpen = false
        case "folder":
            kind = .folder
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "folder"
            badge = OrbitL10n.tr("composer.mentionBadgeFolder", defaultValue: "Folder")
            keepsOpen = false
        case "folder_hint":
            kind = .folderHint
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionFolderDesc", defaultValue: "Workspace folder tree")
                : candidate.subtitle
            iconName = "folder.badge.gearshape"
            badge = OrbitL10n.tr("composer.mentionBadgeFolder", defaultValue: "Folder")
            keepsOpen = true
        case "code_symbol":
            kind = .codeSymbol
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "chevron.left.forwardslash.chevron.right"
            badge = "Symbol"
            keepsOpen = false
        case "workspace_peer":
            kind = .agentHandle
            title = candidate.title
            subtitle = isBroadcast
                ? OrbitL10n.tr("composer.mentionBroadcastDesc", defaultValue: "Broadcast to all peers in this group")
                : candidate.subtitle
            iconName = isBroadcast ? "person.2" : "at"
            badge = isBroadcast
                ? OrbitL10n.tr("composer.mentionBadgeBroadcast", defaultValue: "Broadcast")
                : OrbitL10n.tr("composer.mentionBadgePeer", defaultValue: "Peer")
            keepsOpen = false
        case "path_rule":
            kind = .pathRule
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "book.closed"
            badge = candidate.gitStatus.isEmpty
                ? OrbitL10n.tr("composer.mentionBadgeRule", defaultValue: "Rule")
                : candidate.gitStatus
            keepsOpen = false
        case "pr":
            kind = .pullRequest
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionPrDesc", defaultValue: "Active GitHub Pull Request")
                : candidate.subtitle
            iconName = "arrow.triangle.pull"
            badge = OrbitL10n.tr("composer.mentionBadgePr", defaultValue: "PR")
            keepsOpen = false
        case "web":
            kind = .web
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "globe"
            badge = candidate.gitStatus.isEmpty
                ? OrbitL10n.tr("composer.mentionBadgeWeb", defaultValue: "Web")
                : candidate.gitStatus
            keepsOpen = false
        case "web_hint":
            kind = .webHint
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionWebDesc", defaultValue: "Reference an https:// URL")
                : candidate.subtitle
            iconName = "globe"
            badge = OrbitL10n.tr("composer.mentionBadgeWeb", defaultValue: "Web")
            keepsOpen = true
        case "git_diff":
            kind = .gitDiff
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionWorkingDiffDesc", defaultValue: "Uncommitted workspace changes")
                : candidate.subtitle
            iconName = "arrow.left.arrow.right.square"
            badge = "Diff"
            keepsOpen = false
        case "staged":
            kind = .gitStagedDiff
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionStagedDiffDesc", defaultValue: "Git staged changes")
                : candidate.subtitle
            iconName = "doc.badge.plus"
            badge = "Staged"
            keepsOpen = false
        case "terminal", "terminal_output":
            kind = .terminalOutput
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionTerminalDesc", defaultValue: "Recent active terminal output")
                : candidate.subtitle
            iconName = "apple.terminal"
            badge = "Terminal"
            keepsOpen = false
        case "skill":
            kind = .skill
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "sparkles"
            badge = OrbitL10n.tr("composer.slashBadgeSkill", defaultValue: "Skill")
            keepsOpen = false
        default:
            kind = .generic
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "at"
            badge = candidate.gitStatus.isEmpty ? nil : candidate.gitStatus
            keepsOpen = false
        }

        let insertion = candidate.tokenLabel.isEmpty ? "@\(candidate.filePath)" : candidate.tokenLabel
        return OrbitComposerCompletionItem(
            id: "rust:\(candidate.key)",
            trigger: .at,
            title: title,
            subtitle: subtitle,
            badge: badge,
            iconName: iconName,
            insertionText: insertion,
            kind: kind,
            filePath: candidate.filePath.isEmpty ? nil : candidate.filePath,
            gitStatus: candidate.gitStatus.isEmpty ? nil : candidate.gitStatus,
            isBroadcast: isBroadcast,
            keepsMenuOpenOnSelect: keepsOpen
        )
    }

    /// Converts a Rust `WorkspaceSymbolEntry` into a disambiguated `.codeSymbol` completion item.
    public static func completionItem(
        fromSymbol entry: OrbitWorkspaceSymbolSearchResponse.Entry,
        existingInlineMentions: [OrbitInlineMentionTarget],
        currentDraftText: String
    ) -> OrbitComposerCompletionItem {
        let target = OrbitSymbolMentionTarget(
            symbolName: entry.name,
            path: entry.path,
            startLine: entry.startLine,
            container: entry.container
        )
        let token = OrbitSymbolMentionsLogic.resolveDisambiguatedSymbolToken(
            target: target,
            existingInline: existingInlineMentions,
            currentDraft: currentDraftText
        )
        let lineBadge: String = {
            if entry.endLine > entry.startLine {
                return "L\(entry.startLine)-\(entry.endLine)"
            }
            return "L\(max(1, entry.startLine))"
        }()
        let locSubtitle = entry.path.isEmpty ? lineBadge : "\(entry.path):L\(max(1, entry.startLine))"
        return OrbitComposerCompletionItem(
            id: "sym:\(entry.path):\(entry.startLine):\(entry.name)",
            trigger: .at,
            title: entry.name,
            subtitle: locSubtitle,
            badge: lineBadge,
            iconName: "chevron.left.forwardslash.chevron.right",
            insertionText: token,
            kind: .codeSymbol,
            filePath: entry.path,
            symbolKind: entry.kind,
            symbolContainer: entry.container,
            startLine: entry.startLine,
            endLine: entry.endLine,
            symbolSignature: entry.signature,
            language: entry.language
        )
    }

    /// Builds rich local `@` mention entries covering Subagents, Artifacts, Git Branch, Git Commits/Diffs,
    /// Terminal Output, Folders, and Skills so all 10 mention kinds work even offline or pre-FFI.
    public static func buildRichMentionContextIndex(
        _ context: OrbitComposerRichMentionContext,
        folderEntries: [OrbitComposerIndexedItem]
    ) -> [OrbitComposerIndexedItem] {
        var entries: [OrbitComposerIndexedItem] = []

        // 1. Subagents
        for sub in context.subagents {
            let statusText: String = {
                switch sub.status {
                case .running: return "Running"
                case .completed: return "Completed"
                case .failed: return "Failed"
                case .canceled: return "Canceled"
                }
            }()
            let slug = sub.subagentId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty else { continue }
            let subDetail = [sub.subtitle, statusText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "subagent:\(slug)",
                        trigger: .at,
                        title: sub.title.isEmpty ? "@subagent:\(slug)" : sub.title,
                        subtitle: subDetail,
                        badge: "Subagent",
                        iconName: "cpu",
                        insertionText: "@subagent:\(slug)",
                        kind: .subagent,
                        searchKeywords: ["subagent", slug, sub.title]
                    )
                )
            )
        }

        // 2. Artifacts
        for artifact in context.artifacts.prefix(16) {
            let kindLabel: String = {
                switch artifact.kind {
                case .markdown: return "Markdown"
                case .html: return "HTML"
                case .code: return artifact.language ?? "Code"
                case .svg: return "SVG"
                case .mermaid: return "Mermaid"
                case .mcpApp: return "MCP App"
                }
            }()
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "artifact:\(artifact.artifactId)",
                        trigger: .at,
                        title: artifact.title,
                        subtitle: "\(kindLabel) · v\(artifact.version)",
                        badge: "Artifact",
                        iconName: "square.stack.3d.up",
                        insertionText: "@artifact:\(artifact.artifactId)",
                        kind: .artifact,
                        searchKeywords: ["artifact", artifact.title, kindLabel]
                    )
                )
            )
        }

        // 3. Git Branch
        if let branch = context.activeBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
            let upstream = context.gitReview?.upstream.flatMap { $0.isEmpty ? nil : "→ \($0)" } ?? "Current branch"
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "branch:\(branch)",
                        trigger: .at,
                        title: branch,
                        subtitle: upstream,
                        badge: "Branch",
                        iconName: "arrow.triangle.branch",
                        insertionText: "@branch:\(branch)",
                        kind: .gitBranch,
                        searchKeywords: ["branch", "git", branch]
                    )
                )
            )
        }

        // 4. Git Diff / Staged Diff / Commit / PR builtins
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:working-diff",
                    trigger: .at,
                    title: "@working-diff",
                    subtitle: OrbitL10n.tr("composer.mentionWorkingDiffDesc", defaultValue: "Uncommitted workspace changes"),
                    badge: "Diff",
                    iconName: "arrow.left.arrow.right.square",
                    insertionText: "@working-diff",
                    kind: .gitDiff,
                    searchKeywords: ["diff", "git", "working", "changes"]
                )
            )
        )
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:staged-diff",
                    trigger: .at,
                    title: "@staged-diff",
                    subtitle: OrbitL10n.tr("composer.mentionStagedDiffDesc", defaultValue: "Git staged changes"),
                    badge: "Staged",
                    iconName: "doc.badge.plus",
                    insertionText: "@staged-diff",
                    kind: .gitStagedDiff,
                    searchKeywords: ["staged", "diff", "git"]
                )
            )
        )
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:git-commit",
                    trigger: .at,
                    title: "@commit:HEAD",
                    subtitle: OrbitL10n.tr("Latest commit diff & metadata"),
                    badge: "Commit",
                    iconName: "point.3.connected.trianglepath.dotted",
                    insertionText: "@commit:HEAD",
                    kind: .gitCommit,
                    searchKeywords: ["commit", "head", "git"]
                )
            )
        )
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:pr",
                    trigger: .at,
                    title: "@pr",
                    subtitle: OrbitL10n.tr("composer.mentionPrDesc", defaultValue: "Active GitHub Pull Request"),
                    badge: OrbitL10n.tr("composer.mentionBadgePr", defaultValue: "PR"),
                    iconName: "arrow.triangle.pull",
                    insertionText: "@pr",
                    kind: .pullRequest,
                    searchKeywords: ["pr", "pull", "github"]
                )
            )
        )

        // 5. Terminal Output
        if let firstTerminal = context.terminals.first {
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "builtin:terminal",
                        trigger: .at,
                        title: "@terminal",
                        subtitle: firstTerminal.title.isEmpty
                            ? OrbitL10n.tr("composer.mentionTerminalDesc", defaultValue: "Recent active terminal output")
                            : "\(firstTerminal.title) · \(firstTerminal.cwd)",
                        badge: "Terminal",
                        iconName: "apple.terminal",
                        insertionText: "@terminal",
                        kind: .terminalOutput,
                        searchKeywords: ["terminal", "shell", "output", firstTerminal.title]
                    )
                )
            )
        } else {
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "builtin:terminal",
                        trigger: .at,
                        title: "@terminal",
                        subtitle: OrbitL10n.tr("composer.mentionTerminalDesc", defaultValue: "Recent active terminal output"),
                        badge: "Terminal",
                        iconName: "apple.terminal",
                        insertionText: "@terminal",
                        kind: .terminalOutput,
                        searchKeywords: ["terminal", "shell", "output"]
                    )
                )
            )
        }

        // 6. Folder Hint + Workspace Folders
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:folder-hint",
                    trigger: .at,
                    title: "@folder",
                    subtitle: OrbitL10n.tr("composer.mentionFolderDesc", defaultValue: "Workspace folder tree"),
                    badge: OrbitL10n.tr("composer.mentionBadgeFolder", defaultValue: "Folder"),
                    iconName: "folder.badge.gearshape",
                    insertionText: "@folder:",
                    kind: .folderHint,
                    searchKeywords: ["folder", "dir", "directory", "tree"],
                    keepsMenuOpenOnSelect: true
                )
            )
        )
        entries.append(contentsOf: folderEntries.prefix(64))

        // 7. Managed Skills via `@skill:<slug>`
        for skill in context.managedSkills where skill.enabled && !skill.isCommand {
            let slug = skill.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty else { continue }
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "at-skill:\(slug)",
                        trigger: .at,
                        title: "@skill:\(slug)",
                        subtitle: skill.description.isEmpty ? skill.name : skill.description,
                        badge: OrbitL10n.tr("composer.slashBadgeSkill", defaultValue: "Skill"),
                        iconName: "sparkles",
                        insertionText: "@skill:\(slug)",
                        kind: .skill,
                        isSkill: true,
                        filePath: skill.path,
                        searchKeywords: ["skill", slug, skill.name] + skill.triggers
                    )
                )
            )
        }

        return entries
    }

    static func rankRichExtrasOnly(
        query: String,
        context: OrbitComposerRichMentionContext,
        excludingKeys: Set<String>,
        limit: Int
    ) -> [OrbitComposerCompletionItem] {
        guard limit > 0 else { return [] }
        let extraAll = buildRichMentionContextIndex(context, folderEntries: []).filter { entry in
            switch entry.item.kind {
            case .subagent, .artifact, .gitBranch, .gitCommit, .skill:
                return !excludingKeys.contains(entry.item.insertionText)
            default:
                return false
            }
        }
        guard !extraAll.isEmpty else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            return Array(extraAll.prefix(limit).map(\.item))
        }
        return topKScore(groups: [extraAll], query: q, limit: limit)
    }

    static func dedupePreservingOrder(
        _ items: [OrbitComposerCompletionItem],
        limit: Int
    ) -> [OrbitComposerCompletionItem] {
        var seen: Set<String> = []
        var out: [OrbitComposerCompletionItem] = []
        out.reserveCapacity(min(items.count, limit))
        for item in items {
            let dedupeKey = "\(item.kind.rawValue)::\(item.insertionText.lowercased())"
            if seen.insert(dedupeKey).inserted {
                out.append(item)
                if out.count >= limit { break }
            }
        }
        return out
    }

    public static func rank(
        trigger: OrbitComposerCompletionTrigger,
        query: String,
        slashCommands: [FfiSlashCommand],
        workspaceFiles: [String],
        agentHandles: [(handle: String, title: String, hostName: String)],
        limit: Int = 10
    ) -> [OrbitComposerCompletionItem] {
        let indexedSlash = trigger == .slash ? buildSlashCommandIndex(slashCommands) : []
        let indexedAgents = trigger == .at ? buildAgentHandleIndex(agentHandles) : []
        let indexedFiles = trigger == .at ? buildWorkspaceFileIndex(workspaceFiles) : .empty
        return rankIndexed(
            trigger: trigger,
            query: query,
            slashEntries: indexedSlash,
            agentEntries: indexedAgents,
            fileEntries: indexedFiles.entries,
            limit: limit
        )
    }

    /// Ranks slash commands: grouped canonically when unfiltered (`query.isEmpty`), or scored
    /// across command slug, keywords, description, and fuzzy subsequence alignment when filtering.
    public static func rankSlashEntries(
        _ entries: [OrbitComposerIndexedItem],
        query: String,
        limit: Int = 64
    ) -> [OrbitComposerCompletionItem] {
        guard limit > 0 else { return [] }
        let pool = entries.isEmpty ? indexedFallbackSlashCommands : entries
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            var buckets: [OrbitSlashCommandGroupId: [OrbitComposerCompletionItem]] = [:]
            for group in OrbitSlashCommandLogic.groupOrder {
                buckets[group] = []
            }
            for entry in pool {
                let group = entry.item.slashGroup ?? .tools
                buckets[group, default: []].append(entry.item)
            }
            var ordered: [OrbitComposerCompletionItem] = []
            ordered.reserveCapacity(min(pool.count, limit))
            for group in OrbitSlashCommandLogic.groupOrder {
                for item in buckets[group] ?? [] {
                    ordered.append(item)
                    if ordered.count >= limit { return ordered }
                }
            }
            return ordered
        }
        return topKScore(groups: [pool], query: q, limit: limit)
    }

    /// Fast-path ranker operating strictly on pre-indexed entries with Top-K bounded insertion
    /// plus `OrbitFuzzyMatcher` fallback for subsequence queries (e.g. `@omca`).
    public static func rankIndexed(
        trigger: OrbitComposerCompletionTrigger,
        query: String,
        slashEntries: [OrbitComposerIndexedItem],
        agentEntries: [OrbitComposerIndexedItem],
        fileEntries: [OrbitComposerIndexedItem],
        extraAtEntries: [OrbitComposerIndexedItem] = [],
        limit: Int = 10
    ) -> [OrbitComposerCompletionItem] {
        guard limit > 0 else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch trigger {
        case .slash:
            return rankSlashEntries(slashEntries, query: q, limit: limit)
        case .at:
            if extraAtEntries.isEmpty {
                return topKScore(groups: [agentEntries, fileEntries], query: q, limit: limit)
            }
            return topKScore(groups: [agentEntries, fileEntries, extraAtEntries], query: q, limit: limit)
        }
    }

    private static func topKScore(
        groups: [[OrbitComposerIndexedItem]],
        query: String,
        limit: Int
    ) -> [OrbitComposerCompletionItem] {
        if query.isEmpty {
            var out: [OrbitComposerCompletionItem] = []
            out.reserveCapacity(limit)
            for group in groups {
                for entry in group {
                    out.append(entry.item)
                    if out.count >= limit { return out }
                }
            }
            return out
        }

        let slashQuery = "/\(query)"
        let dashQuery = "-\(query)"
        let underQuery = "_\(query)"

        var top: [(score: Int, entry: OrbitComposerIndexedItem)] = []
        top.reserveCapacity(limit + 1)

        @inline(__always)
        func isBetter(
            _ lhs: (score: Int, entry: OrbitComposerIndexedItem),
            than rhs: (score: Int, entry: OrbitComposerIndexedItem)
        ) -> Bool {
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.titleCount != rhs.entry.titleCount { return lhs.entry.titleCount < rhs.entry.titleCount }
            return lhs.entry.item.title < rhs.entry.item.title
        }

        for group in groups {
            for entry in group {
                let score: Int
                if entry.strippedTitle == query || entry.titleLower == query {
                    score = 100
                } else if entry.strippedTitle.hasPrefix(query) || entry.titleLower.hasPrefix(query) {
                    score = 80
                } else if entry.keywordsLower.contains(where: { $0 == query }) {
                    score = 72
                } else if entry.insertLower.contains(slashQuery)
                    || entry.insertLower.contains(dashQuery)
                    || entry.insertLower.contains(underQuery) {
                    score = 65
                } else if entry.keywordsLower.contains(where: { $0.hasPrefix(query) }) {
                    score = 58
                } else if entry.strippedTitle.contains(query) || entry.insertLower.contains(query) {
                    score = 50
                } else if entry.subLower.contains(query) || entry.keywordsLower.contains(where: { $0.contains(query) }) {
                    score = 30
                } else if query.count >= 2,
                          let fuzzy = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: entry.item.insertionText)
                              ?? OrbitFuzzyMatcher.fuzzyMatch(query: query, target: entry.item.title) {
                    // Bounded strictly below direct substring/description hits so deterministic
                    // prefix/boundary ordering is preserved while fuzzy subsequences match cleanly.
                    score = min(28, max(10, 10 + fuzzy.score / 40))
                } else {
                    continue
                }

                let candidate = (score: score, entry: entry)
                if top.count == limit, let worst = top.last, !isBetter(candidate, than: worst) {
                    continue
                }
                var insertIdx = top.count
                while insertIdx > 0 && isBetter(candidate, than: top[insertIdx - 1]) {
                    insertIdx -= 1
                }
                top.insert(candidate, at: insertIdx)
                if top.count > limit {
                    top.removeLast()
                }
            }
        }
        return top.map(\.entry.item)
    }

    private static func makeBuiltInSlash(
        id: String,
        command: String,
        subtitle: String,
        shortcut: String? = nil,
        keywords: [String] = []
    ) -> OrbitComposerCompletionItem {
        let logicItem = OrbitSlashCommandItem(
            id: id,
            command: command,
            label: command,
            description: subtitle,
            iconKey: id,
            keywords: keywords
        )
        return OrbitComposerCompletionItem(
            id: "builtin:\(id)",
            trigger: .slash,
            title: command,
            subtitle: subtitle,
            badge: shortcut,
            iconName: OrbitSlashCommandLogic.sfSymbolName(id: id, iconKey: id),
            insertionText: command,
            kind: .slashCommand,
            slashCommandId: id,
            slashGroup: OrbitSlashCommandLogic.resolveGroup(logicItem),
            argumentHint: defaultArgumentHint(forSlashCommandId: id),
            searchKeywords: keywords
        )
    }

    private static let fallbackSlashCommands: [OrbitComposerCompletionItem] = [
        // Workflows
        makeBuiltInSlash(id: "plan", command: "/plan", subtitle: OrbitL10n.tr("composer.slashDescPlan", defaultValue: "Plan carefully before executing a task"), keywords: ["plan", "design", "spec"]),
        makeBuiltInSlash(id: "goal", command: "/goal", subtitle: OrbitL10n.tr("composer.slashDescGoal", defaultValue: "Run until the specified goal is completed"), keywords: ["goal", "loop", "autonomous"]),
        makeBuiltInSlash(id: "btw", command: "/btw", subtitle: OrbitL10n.tr("composer.slashDescBtw", defaultValue: "Ask a quick question without interrupting the main conversation"), keywords: ["btw", "side", "question"]),
        makeBuiltInSlash(id: "review", command: "/review", subtitle: OrbitL10n.tr("composer.slashDescReview", defaultValue: "Attach working tree diff for an engineering code review"), keywords: ["review", "git", "code"]),
        makeBuiltInSlash(id: "compact", command: "/compact", subtitle: OrbitL10n.tr("composer.slashDescCompact", defaultValue: "Summarize and compact conversation context"), keywords: ["compact", "context", "summarize"]),
        makeBuiltInSlash(id: "fork", command: "/fork", subtitle: OrbitL10n.tr("composer.slashDescFork", defaultValue: "Branch conversation here, or /fork worktree in a new Worktree"), keywords: ["fork", "branch", "worktree"]),
        // Modes & Session
        makeBuiltInSlash(id: "supervised", command: "/supervised", subtitle: OrbitL10n.tr("composer.slashDescSupervised", defaultValue: "Require approval before file edits and commands"), keywords: ["default", "ask", "supervised", "mode"]),
        makeBuiltInSlash(id: "auto", command: "/auto", subtitle: OrbitL10n.tr("composer.slashDescAuto", defaultValue: "Auto-approve safe reads & tests via Guardian; ask on risky actions"), keywords: ["auto", "guardian", "mode"]),
        makeBuiltInSlash(id: "edits", command: "/edits", subtitle: OrbitL10n.tr("composer.slashDescEdits", defaultValue: "Auto-approve file edits, ask before commands"), keywords: ["edits", "accept-edits", "mode"]),
        makeBuiltInSlash(id: "full", command: "/full", subtitle: OrbitL10n.tr("composer.slashDescFull", defaultValue: "Edit files and run commands without prompts"), keywords: ["full", "bypass", "yolo", "mode"]),
        makeBuiltInSlash(id: "fast", command: "/fast", subtitle: OrbitL10n.tr("composer.slashDescFast", defaultValue: "Toggle faster output mode (higher quota usage)"), keywords: ["fast", "speed", "turbo"]),
        makeBuiltInSlash(id: "new", command: "/new", subtitle: OrbitL10n.tr("composer.slashDescNew", defaultValue: "Start a fresh conversation in the launchpad"), shortcut: "⌘N", keywords: ["new", "chat", "session"]),
        // Orchestration
        makeBuiltInSlash(id: "orbit", command: "/orbit", subtitle: OrbitL10n.tr("composer.slashDescOrbit", defaultValue: "Orchestrate specialist agents across profiles & hosts"), keywords: ["orbit", "multi-agent", "orchestrate"]),
        makeBuiltInSlash(id: "orbit-handoff", command: "/orbit-handoff", subtitle: OrbitL10n.tr("composer.slashDescOrbitHandoff", defaultValue: "Hand off the current task to a specialist profile or worktree"), keywords: ["handoff", "delegate", "specialist"]),
        makeBuiltInSlash(id: "orbit-committee", command: "/orbit-committee", subtitle: OrbitL10n.tr("composer.slashDescOrbitCommittee", defaultValue: "Plan across 2 model families, synthesize, implement & review"), keywords: ["committee", "multi-model", "plan"]),
        makeBuiltInSlash(id: "orbit-advisor", command: "/orbit-advisor", subtitle: OrbitL10n.tr("composer.slashDescOrbitAdvisor", defaultValue: "Get an independent read-only review from another model family"), keywords: ["advisor", "second-opinion", "review"]),
        // Workspace & Tools
        makeBuiltInSlash(id: "diff", command: "/diff", subtitle: OrbitL10n.tr("composer.slashDescDiff", defaultValue: "Open or focus the Diff Review inspector"), keywords: ["diff", "git", "changes"]),
        makeBuiltInSlash(id: "files", command: "/files", subtitle: OrbitL10n.tr("composer.slashDescFiles", defaultValue: "Open the workspace file explorer in Side Panel"), keywords: ["files", "tree", "explorer"]),
        makeBuiltInSlash(id: "browser", command: "/browser", subtitle: OrbitL10n.tr("composer.slashDescBrowser", defaultValue: "Open the built-in web & dev server preview tab"), keywords: ["browser", "web", "preview"]),
        makeBuiltInSlash(id: "terminal", command: "/terminal", subtitle: OrbitL10n.tr("composer.slashDescTerminal", defaultValue: "Show or hide the persistent PTY terminal"), shortcut: "⌘J", keywords: ["terminal", "pty", "shell"]),
        makeBuiltInSlash(id: "export", command: "/export", subtitle: OrbitL10n.tr("composer.slashDescExport", defaultValue: "Export conversation as Markdown, JSON, or HTML"), keywords: ["export", "markdown", "html"]),
        makeBuiltInSlash(id: "copy", command: "/copy", subtitle: OrbitL10n.tr("composer.slashDescCopy", defaultValue: "Pick a code block or copy the last assistant reply"), keywords: ["copy", "code", "reply"]),
        makeBuiltInSlash(id: "settings", command: "/settings", subtitle: OrbitL10n.tr("composer.slashDescSettings", defaultValue: "Configure hosts, models, permissions, and preferences"), shortcut: "⌘,", keywords: ["settings", "preferences", "config"]),
    ]

    private static let indexedFallbackSlashCommands: [OrbitComposerIndexedItem] =
        fallbackSlashCommands.map(OrbitComposerIndexedItem.init(item:))
}

// MARK: - Opt-In macOS Context Capture (Latest Screenshot + Active Windows List)

public enum OrbitMacContextCaptureService {
    /// Finds the newest macOS screenshot saved within the last 24 hours in the user's configured
    /// `com.apple.screencapture` directory (defaults to `~/Desktop`). Never prompts for Screen Recording!
    public static func latestScreenshotURL(maxAgeSeconds: TimeInterval = 86_400) -> URL? {
        let fm = FileManager.default
        let configuredDir = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
        let searchDir: URL = {
            if let configuredDir, !configuredDir.isEmpty {
                return URL(fileURLWithPath: (configuredDir as NSString).expandingTildeInPath, isDirectory: true)
            }
            return fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        }()

        let contents: [URL]
        do {
            contents = try fm.contentsOfDirectory(
                at: searchDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            return nil
        }

        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        let allowedExts: Set<String> = ["png", "jpg", "jpeg", "heic"]
        var newest: (url: URL, date: Date)?

        for url in contents {
            let ext = url.pathExtension.lowercased()
            guard allowedExts.contains(ext) else { continue }
            let vals: URLResourceValues
            do {
                vals = try url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            } catch {
                continue
            }
            guard vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified >= cutoff else {
                continue
            }
            if let current = newest {
                if modified > current.date {
                    newest = (url, modified)
                }
            } else {
                newest = (url, modified)
            }
        }
        return newest?.url
    }

    /// Reads visible non-Orbit desktop application titles via `CGWindowListCopyWindowInfo` strictly
    /// on explicit user click so users can share active macOS context with their agent.
    public static func activeVisibleWindowSummaries(limit: Int = 6) -> [String] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        var seen: Set<String> = []
        var summaries: [String] = []

        for entry in list {
            if let pid = entry[kCGWindowOwnerPID as String] as? Int32, pid == myPID {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            let owner = (entry[kCGWindowOwnerName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !owner.isEmpty, owner != "Window Server", owner != "Dock" else { continue }
            let title = (entry[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let line = title.isEmpty ? owner : "\(owner) — \(title)"
            if seen.insert(line).inserted {
                summaries.append(line)
                if summaries.count >= limit { break }
            }
        }
        return summaries
    }
}

// MARK: - Raycast-Style Floating Liquid Glass Autocomplete Strip (Grouped `/` + Rich 10-Kind `@`)

struct OrbitMacComposerAutocompleteStrip: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var state: OrbitMacComposerAutocompleteState
    @Bindable var preferences: OrbitMacWindowPreferences
    let onSelect: (OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void

    var body: some View {
        // Only mount the source observer & list when a `/` or `@` trigger is actually active,
        // so normal typing subscribes to ZERO workspaceFiles / slashCommands / sidebar observables.
        if let token = state.activeToken {
            OrbitMacComposerAutocompleteActiveContent(
                store: store,
                state: state,
                token: token,
                preferences: preferences,
                onSelect: onSelect
            )
        }
    }
}

private struct OrbitMacComposerAutocompleteActiveContent: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var state: OrbitMacComposerAutocompleteState
    let token: OrbitComposerActiveToken
    @Bindable var preferences: OrbitMacWindowPreferences
    let onSelect: (OrbitComposerCompletionItem, OrbitComposerActiveToken) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let items = state.items
        let selectedIdx = state.clampedSelectedIndex
        let selectedId = items.indices.contains(selectedIdx) ? items[selectedIdx].id : nil
        let palette = preferences.resolvedPalette(for: colorScheme)
        let isUnfilteredSlash = token.trigger == .slash && token.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let activeMode = store.effectiveComposerMode
        let isFastActive = store.effectiveComposerFastMode
        let firstSymbolIndex = token.trigger == .at ? items.firstIndex(where: { $0.kind == .codeSymbol }) : nil

        Group {
            if !items.isEmpty || state.isSearchingSymbols || state.showEmptySymbolState {
                VStack(alignment: .leading, spacing: 0) {
                    if items.isEmpty {
                        HStack(spacing: 8) {
                            if state.isSearchingSymbols {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.75)
                                Text(OrbitL10n.tr("composer.searchingSymbols", defaultValue: "Searching symbols…"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            } else {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                Text(OrbitL10n.tr("composer.noMentionMatches", defaultValue: "No matching files or symbols"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView(.vertical, showsIndicators: true) {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                        let showSlashGroupHeader: OrbitSlashCommandGroupId? = {
                                            guard isUnfilteredSlash, let group = item.slashGroup else { return nil }
                                            if idx == 0 { return group }
                                            let prevGroup = items[idx - 1].slashGroup
                                            return prevGroup == group ? nil : group
                                        }()
                                        let showSymbolsHeader = (firstSymbolIndex == idx)

                                        if let group = showSlashGroupHeader {
                                            OrbitAutocompleteSectionHeader(
                                                title: OrbitComposerCompletionRanker.slashGroupTitle(for: group),
                                                showTopDivider: idx > 0
                                            )
                                        }

                                        if showSymbolsHeader {
                                            OrbitAutocompleteSectionHeader(
                                                title: OrbitL10n.tr("composer.mentionSectionSymbols", defaultValue: "Symbols"),
                                                showTopDivider: idx > 0
                                            )
                                        }

                                        let isSelected = item.id == selectedId
                                        let isModeActive = item.trigger == .slash
                                            && OrbitComposerCompletionRanker.isSlashModeActive(
                                                commandId: item.slashCommandId,
                                                activeMode: activeMode
                                            )
                                        let isFastOnRow = item.trigger == .slash
                                            && item.slashCommandId == "fast"
                                            && isFastActive

                                        OrbitAutocompleteRowView(
                                            item: item,
                                            isSelected: isSelected,
                                            isModeActive: isModeActive,
                                            isFastOnRow: isFastOnRow,
                                            onSelect: { onSelect(item, token) }
                                        )
                                        .id(item.id)
                                    }

                                    if state.isSearchingSymbols {
                                        HStack(spacing: 6) {
                                            ProgressView()
                                                .controlSize(.small)
                                                .scaleEffect(0.7)
                                            Text(OrbitL10n.tr("composer.searchingSymbols", defaultValue: "Searching symbols…"))
                                                .font(.system(size: 11))
                                                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                    }
                                }
                                .padding(6)
                            }
                            .frame(maxHeight: 280)
                            .onChange(of: selectedId) { _, nextId in
                                guard let nextId else { return }
                                let anim = OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)
                                withAnimation(anim) {
                                    proxy.scrollTo(nextId)
                                }
                            }
                        }
                    }
                }
                .orbitLiquidGlassSurface(cornerRadius: 14)
                .environment(\.orbitPalette, palette)
            }
        }
        .onAppear {
            state.ensureManagedSkillsLoaded(store: store)
            refreshRankedItems(token: token)
            if token.trigger == .at {
                state.scheduleAsyncAtEnrichment(for: token, store: store)
            }
        }
        .onChange(of: token) { _, nextToken in
            state.ensureManagedSkillsLoaded(store: store)
            refreshRankedItems(token: nextToken)
            if nextToken.trigger == .at {
                state.scheduleAsyncAtEnrichment(for: nextToken, store: store)
            }
        }
        // Async source observers ONLY (synchronous token changes already recompute immediately inside
        // `onActiveTokenChanged` before the next keystroke can fire). O(1) version counters avoid
        // element-by-element equality scans over 10,000+ workspace file paths.
        .onChange(of: store.workspaceFilesVersion) { _, _ in
            if token.trigger == .at {
                refreshRankedItems()
                state.scheduleAsyncAtEnrichment(for: token, store: store)
            }
        }
        .onChange(of: store.slashCommandsVersion) { _, _ in
            if token.trigger == .slash {
                refreshRankedItems()
            }
        }
        .onChange(of: store.fleet.sidebarSnapshotVersion) { _, _ in
            if token.trigger == .at {
                refreshRankedItems()
            }
        }
    }

    private func refreshRankedItems(token explicitToken: OrbitComposerActiveToken? = nil) {
        let activeTok = explicitToken ?? token
        state.recomputeItems(
            for: activeTok,
            slashCommands: store.slashCommands,
            slashCommandsVersion: store.slashCommandsVersion,
            workspaceFiles: store.activeWorkspaceFiles,
            workspaceFilesVersion: store.workspaceFilesVersion,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            agentHandlesProvider: { store.autocompleteAgentHandles },
            isDraftSession: store.isDraftNewSession,
            richContext: OrbitMacComposerAutocompleteState.buildStoreRichContext(
                store: store,
                managedSkills: state.managedSkills
            )
        )
    }
}

private struct OrbitAutocompleteSectionHeader: View, Equatable {
    let title: String
    let showTopDivider: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showTopDivider {
                Divider()
                    .opacity(0.45)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
            }
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                .padding(.horizontal, 10)
                .padding(.top, showTopDivider ? 3 : 4)
                .padding(.bottom, 2)
        }
    }
}

private struct OrbitAutocompleteRowView: View, Equatable {
    let item: OrbitComposerCompletionItem
    let isSelected: Bool
    let isModeActive: Bool
    let isFastOnRow: Bool
    let onSelect: () -> Void

    static func == (lhs: OrbitAutocompleteRowView, rhs: OrbitAutocompleteRowView) -> Bool {
        lhs.item == rhs.item
            && lhs.isSelected == rhs.isSelected
            && lhs.isModeActive == rhs.isModeActive
            && lhs.isFastOnRow == rhs.isFastOnRow
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                leadingIcon

                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.title)
                            .font(
                                .system(
                                    size: 12.5,
                                    weight: .semibold,
                                    design: (item.trigger == .slash || item.kind == .codeSymbol) ? .monospaced : .default
                                )
                            )
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .lineLimit(1)

                        if let argHint = item.argumentHint, !argHint.isEmpty {
                            Text(argHint)
                                .font(.system(size: 11, weight: .regular, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .lineLimit(1)
                        }

                        if item.kind == .codeSymbol, let container = item.symbolContainer, !container.isEmpty {
                            Text(container)
                                .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .lineLimit(1)
                        }
                    }

                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(
                                .system(
                                    size: 10.5,
                                    design: (item.kind == .file || item.kind == .codeSymbol) ? .monospaced : .default
                                )
                            )
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .lineLimit(1)
                            .truncationMode(item.kind == .file ? .head : .tail)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 5) {
                    if isModeActive {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .controlAccentColor))
                    }

                    if isFastOnRow {
                        Text(OrbitL10n.tr("composer.slashStateOn", defaultValue: "On"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .controlAccentColor))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Color(nsColor: .controlAccentColor).opacity(0.16),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    Color(nsColor: .controlAccentColor).opacity(0.35),
                                    lineWidth: 0.5
                                )
                            )
                    }

                    if let badge = item.badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(badgeForegroundColor(badge))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color(nsColor: .systemFill) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.symbolSignature ?? (item.subtitle.isEmpty ? item.title : "\(item.title) — \(item.subtitle)"))
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if item.kind == .codeSymbol {
            let meta = OrbitSymbolMentionsLogic.symbolKindGlyph(item.symbolKind ?? "symbol")
            Text(meta.glyph)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(
                    isSelected ? Color(nsColor: .controlAccentColor) : Color(nsColor: .secondaryLabelColor)
                )
                .frame(width: 18, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            isSelected
                                ? Color(nsColor: .controlAccentColor).opacity(0.14)
                                : Color(nsColor: .quaternarySystemFill)
                        )
                )
        } else {
            Image(systemName: item.iconName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(iconTintColor)
                .frame(width: 18, height: 18)
        }
    }

    private var iconTintColor: Color {
        if isSelected || isModeActive || isFastOnRow {
            return Color(nsColor: .controlAccentColor)
        }
        if item.trigger == .slash, let group = item.slashGroup {
            switch group {
            case .session:
                return Color(nsColor: .systemIndigo).opacity(0.85)
            case .workflows:
                return Color(nsColor: .systemBlue).opacity(0.85)
            case .orchestration:
                return Color(nsColor: .systemPurple).opacity(0.85)
            case .tools:
                return Color(nsColor: .systemTeal).opacity(0.85)
            case .skills:
                return Color(nsColor: .systemOrange).opacity(0.85)
            case .commands:
                return Color(nsColor: .secondaryLabelColor)
            }
        }
        return Color(nsColor: .secondaryLabelColor)
    }

    private func badgeForegroundColor(_ badge: String) -> Color {
        if item.kind == .file, let git = item.gitStatus, !git.isEmpty {
            switch git.uppercased() {
            case "M": return Color(nsColor: .systemOrange)
            case "A", "?": return Color(nsColor: .systemGreen)
            case "D": return Color(nsColor: .systemRed)
            default: break
            }
        }
        return Color(nsColor: .secondaryLabelColor)
    }
}
