import CoreGraphics
import Foundation
import os

// MARK: - `/` Slash Command & Rich 10-Kind `@` Mentions Autocomplete Models & Parser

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

    public struct DecodedBundle: Sendable {
        public static let empty = DecodedBundle(records: [], targets: [])

        public let records: [OrbitComposerInlineMentionRecord]
        public let targets: [OrbitInlineMentionTarget]

        public init(records: [OrbitComposerInlineMentionRecord], targets: [OrbitInlineMentionTarget]) {
            self.records = records
            self.targets = targets
        }
    }

    private static let decodeMemoMaxEntries = 8
    private static let decodeMemoLock = OSAllocatedUnfairLock<[(json: String, bundle: DecodedBundle)]>(
        initialState: []
    )

    /// Memoized decode returning both `[OrbitComposerInlineMentionRecord]` and pre-mapped
    /// `[OrbitInlineMentionTarget]` in O(1) without re-running `JSONDecoder` on every keystroke.
    public static func decodeCached(from json: String?) -> DecodedBundle {
        guard let json, !OrbitComposerDraftRecord.isEmptyJsonPayload(json) else {
            return .empty
        }
        if let hit = decodeMemoLock.withLock({ entries -> DecodedBundle? in
            if let idx = entries.firstIndex(where: { $0.json == json }) {
                let matched = entries[idx]
                if idx > 0 {
                    entries.remove(at: idx)
                    entries.insert(matched, at: 0)
                }
                return matched.bundle
            }
            return nil
        }) {
            return hit
        }

        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([OrbitComposerInlineMentionRecord].self, from: data),
              !decoded.isEmpty else {
            return .empty
        }
        let bundle = DecodedBundle(
            records: decoded,
            targets: decoded.map(\.mentionTarget)
        )
        decodeMemoLock.withLock { entries in
            entries.removeAll { $0.json == json }
            entries.insert((json: json, bundle: bundle), at: 0)
            if entries.count > decodeMemoMaxEntries {
                entries.removeLast(entries.count - decodeMemoMaxEntries)
            }
        }
        return bundle
    }

    public static func decodeArray(from json: String?) -> [OrbitComposerInlineMentionRecord] {
        decodeCached(from: json).records
    }

    public static func decodeTargets(from json: String?) -> [OrbitInlineMentionTarget] {
        decodeCached(from: json).targets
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
    public let activeTerminalId: String?
    public let activeTerminalSlot: UInt8
    public let managedSkills: [FfiManagedSkillRecord]
    public let existingInlineMentions: [OrbitInlineMentionTarget]
    public let currentDraftText: String

    public init(
        subagents: [FfiProviderSubagentDescriptor] = [],
        artifacts: [FfiArtifactSummary] = [],
        activeBranch: String? = nil,
        gitReview: FfiGitReview? = nil,
        terminals: [FfiTerminalSummary] = [],
        activeTerminalId: String? = nil,
        activeTerminalSlot: UInt8 = 0,
        managedSkills: [FfiManagedSkillRecord] = [],
        existingInlineMentions: [OrbitInlineMentionTarget] = [],
        currentDraftText: String = ""
    ) {
        self.subagents = subagents
        self.artifacts = artifacts
        self.activeBranch = activeBranch
        self.gitReview = gitReview
        self.terminals = terminals
        self.activeTerminalId = activeTerminalId
        self.activeTerminalSlot = activeTerminalSlot
        self.managedSkills = managedSkills
        self.existingInlineMentions = existingInlineMentions
        self.currentDraftText = currentDraftText
    }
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
