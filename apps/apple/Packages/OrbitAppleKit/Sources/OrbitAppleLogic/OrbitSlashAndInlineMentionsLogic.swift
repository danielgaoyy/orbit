import Foundation

// MARK: - Slash Commands, Enter Action & 14+1 Contextual Placeholders (`slash-commands.ts`, `slash-command-icon.ts`, `omni-composer.tsx`)

public enum OrbitComposerInlineDirective: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case btw
    case goal
    case plan
    case review
    case compact
    case orbit
    case orbitHandoff = "orbit-handoff"
    case orbitCommittee = "orbit-committee"
    case orbitAdvisor = "orbit-advisor"
}

public enum OrbitSlashCommandGroupId: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case workflows
    case session
    case tools
    case orchestration
    case commands
    case skills
}

public struct OrbitSlashCommandItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let command: String
    public let label: String
    public let description: String
    public let iconKey: String
    public let keywords: [String]

    public init(
        id: String,
        command: String,
        label: String,
        description: String,
        iconKey: String = "",
        keywords: [String] = []
    ) {
        self.id = id
        self.command = command
        self.label = label
        self.description = description
        self.iconKey = iconKey
        self.keywords = keywords
    }
}

public enum OrbitComposerSubmissionResolution: Equatable, Hashable, Sendable {
    case btw(text: String)
    case goalInspect
    case goalClear
    case goalEdit
    case prompt(directive: OrbitComposerInlineDirective?)
}

public enum OrbitActiveTurnSendBehavior: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case queue
    case steer
}

public struct OrbitComposerEnterAction: Equatable, Hashable, Sendable {
    public let submit: Bool
    public let steerImmediately: Bool

    public init(submit: Bool, steerImmediately: Bool) {
        self.submit = submit
        self.steerImmediately = steerImmediately
    }
}

public enum OrbitComposerPlaceholderState: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case defaultPrompt = "composer.placeholder"
    case followUp = "composer.placeholderFollowUp"
    case running = "composer.placeholderRunning"
    case runningSteer = "composer.placeholderRunningSteer"
    case awaitingApproval = "composer.placeholderAwaitingApproval"
    case personalAgent = "personalAgent.placeholder"
    case btw = "composer.placeholderBtw"
    case goal = "composer.placeholderGoal"
    case plan = "composer.placeholderPlan"
    case review = "composer.placeholderReview"
    case compact = "composer.placeholderCompact"
    case orbit = "composer.placeholderOrbit"
    case orbitHandoff = "composer.placeholderOrbitHandoff"
    case orbitCommittee = "composer.placeholderOrbitCommittee"
    case orbitAdvisor = "composer.placeholderOrbitAdvisor"

    public var requiresAlternateSendShortcut: Bool {
        self == .running || self == .runningSteer
    }
}

public struct OrbitComposerTurnPresentation: Equatable, Hashable, Sendable {
    public let isTurnBusy: Bool
    public let steerOnPrimarySubmit: Bool
    public let tooltipKey: String
    public let placeholderState: OrbitComposerPlaceholderState

    public init(
        isTurnBusy: Bool,
        steerOnPrimarySubmit: Bool,
        tooltipKey: String,
        placeholderState: OrbitComposerPlaceholderState
    ) {
        self.isTurnBusy = isTurnBusy
        self.steerOnPrimarySubmit = steerOnPrimarySubmit
        self.tooltipKey = tooltipKey
        self.placeholderState = placeholderState
    }
}

public enum OrbitSlashCommandLogic {
    public static let groupOrder: [OrbitSlashCommandGroupId] = [
        .workflows,
        .session,
        .tools,
        .orchestration,
        .commands,
        .skills,
    ]

    public static let sessionRequiredIds: Set<String> = [
        "fork", "compact", "compact-and", "rewind", "loop", "monitor", "export", "copy",
    ]

    private static let goalClearArgs: Set<String> = ["clear", "stop", "off", "cancel", "reset", "none"]
    private static let rawPrefixRegex = try? NSRegularExpression(
        pattern: #"^\s*/(btw|goal)(?=\s|$)"#,
        options: [.caseInsensitive]
    )

    public static func normalizeDirectiveLabel(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix("/") {
            result.removeFirst()
        }
        return result
    }

    public static func resolveGroup(_ cmd: OrbitSlashCommandItem) -> OrbitSlashCommandGroupId {
        if cmd.iconKey == "command" || cmd.id.hasPrefix("cmd:") { return .commands }
        if cmd.iconKey == "skill" || cmd.id.hasPrefix("skill:") { return .skills }
        switch cmd.id {
        case "plan", "review", "compact", "compact-and", "goal", "btw", "fork", "grill-me", "init", "learn":
            return .workflows
        case "supervised", "auto", "edits", "full", "mode", "model", "effort", "fast", "new", "clear", "rewind":
            return .session
        case "orbit", "orbit-handoff", "orbit-committee", "orbit-advisor", "arena":
            return .orchestration
        case "diff", "files", "terminal", "browser", "export", "copy", "settings",
             "loop", "monitor", "schedule", "skills", "mcp", "context", "doctor":
            return .tools
        default:
            return .tools
        }
    }

    public static func isSessionRequired(_ cmd: OrbitSlashCommandItem) -> Bool {
        sessionRequiredIds.contains(cmd.id)
    }

    /// Semantic Apple SF Symbol mapping aligned 1:1 with `slash-command-icon.ts`.
    public static func sfSymbolName(id: String, iconKey: String = "") -> String {
        if iconKey == "command" || id.hasPrefix("cmd:") {
            return "terminal"
        }
        if iconKey == "skill" || id.hasPrefix("skill:") {
            return "sparkles"
        }
        if iconKey == "mcp" || id.hasPrefix("mcp:") {
            return "puzzlepiece.extension"
        }
        if iconKey == "provider" || id.hasPrefix("provider:") {
            return "apple.terminal"
        }
        let key = id.isEmpty ? iconKey : id
        switch key {
        case "fork": return "tuningfork"
        case "btw": return "bubble.left.and.exclamationmark.bubble.right"
        case "plan": return "checklist"
        case "goal": return "target"
        case "review": return "doc.text.magnifyingglass"
        case "diff": return "arrow.left.arrow.right.square"
        case "files": return "folder"
        case "browser": return "globe"
        case "compact", "compact-and": return "arrow.down.and.line.horizontal.and.arrow.up"
        case "export": return "square.and.arrow.down"
        case "copy": return "doc.on.doc"
        case "fast", "zap": return "bolt"
        case "orbit": return "square.3.layers.3d"
        case "orbit-handoff", "handoff": return "paperplane"
        case "orbit-committee", "committee": return "person.3"
        case "orbit-advisor", "advisor": return "sparkles"
        case "supervised", "mode": return "shield"
        case "auto": return "checkmark.shield"
        case "edits", "file_pen": return "pencil.line"
        case "full": return "shield.slash"
        case "model", "cpu": return "cpu"
        case "effort", "brain": return "brain"
        case "clear", "eraser": return "eraser"
        case "rewind", "undo", "rotate_ccw": return "arrow.uturn.backward"
        case "loop", "repeat": return "repeat"
        case "monitor", "timer": return "timer"
        case "grill-me", "flame": return "flame"
        case "init", "file_plus": return "doc.badge.plus"
        case "skills", "blocks": return "square.grid.2x2"
        case "mcp", "plug": return "puzzlepiece.extension"
        case "schedule", "calendar_clock": return "calendar.badge.clock"
        case "context", "pie_chart": return "chart.pie"
        case "doctor", "activity": return "stethoscope"
        case "arena", "swords": return "arrow.triangle.branch"
        case "learn", "book_open": return "book"
        case "terminal": return "apple.terminal"
        case "new": return "square.and.pencil"
        case "settings": return "gearshape"
        default: return "terminal"
        }
    }

    private static func scoreMatch(_ cmd: OrbitSlashCommandItem, queryLower q: String) -> Int {
        let slug = (cmd.command.hasPrefix("/") ? String(cmd.command.dropFirst()) : cmd.command).lowercased()
        let id = cmd.id.lowercased()
        let label = cmd.label.lowercased()
        if slug == q || id == q { return 120 }
        if slug.hasPrefix(q) { return 105 }
        if id.hasPrefix(q) { return 95 }
        if cmd.keywords.contains(where: { $0.lowercased() == q }) { return 88 }
        if cmd.keywords.contains(where: { $0.lowercased().hasPrefix(q) }) { return 78 }
        if slug.contains(q) || id.contains(q) { return 72 }
        if label.contains(q) { return 62 }
        if cmd.keywords.contains(where: { $0.lowercased().contains(q) }) { return 56 }
        if cmd.description.lowercased().contains(q) { return 46 }
        return -1
    }

    public static func filterCommands(
        _ commands: [OrbitSlashCommandItem],
        query: String,
        isDraftSession: Bool = false
    ) -> [OrbitSlashCommandItem] {
        let eligible = isDraftSession ? commands.filter { !isSessionRequired($0) } : commands
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            var grouped: [OrbitSlashCommandGroupId: [OrbitSlashCommandItem]] = [:]
            for g in groupOrder { grouped[g] = [] }
            for cmd in eligible {
                grouped[resolveGroup(cmd), default: []].append(cmd)
            }
            return groupOrder.flatMap { grouped[$0] ?? [] }
        }

        var scored: [(cmd: OrbitSlashCommandItem, score: Int, origIdx: Int)] = []
        for (idx, cmd) in eligible.enumerated() {
            let s = scoreMatch(cmd, queryLower: q)
            if s >= 0 {
                scored.append((cmd, s, idx))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.origIdx < rhs.origIdx
        }
        return scored.map(\.cmd)
    }

    public static func resolveComposerSubmission(
        directive: OrbitComposerInlineDirective?,
        draft: String
    ) -> OrbitComposerSubmissionResolution {
        if directive == .btw {
            return .btw(text: draft.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if directive == .goal {
            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return .goalInspect }
            let low = text.lowercased()
            if goalClearArgs.contains(low) { return .goalClear }
            if low == "edit" { return .goalEdit }
            return .prompt(directive: .goal)
        }
        if directive == nil, let regex = rawPrefixRegex {
            let nsRange = NSRange(draft.startIndex..<draft.endIndex, in: draft)
            if let match = regex.firstMatch(in: draft, options: [], range: nsRange),
               let fullRange = Range(match.range, in: draft),
               let cmdRange = Range(match.range(at: 1), in: draft)
            {
                let cmd = draft[cmdRange].lowercased()
                let rest = draft[fullRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if cmd == "btw" {
                    return .btw(text: rest)
                }
                if rest.isEmpty { return .goalInspect }
                let low = rest.lowercased()
                if goalClearArgs.contains(low) { return .goalClear }
                if low == "edit" { return .goalEdit }
                return .prompt(directive: nil)
            }
        }
        return .prompt(directive: directive)
    }

    /// Mirrors `omni-composer.tsx:resolveComposerEnterAction` for primary vs alternate queue/steer submission.
    public static func resolveComposerEnterAction(
        key: String,
        metaKey: Bool,
        ctrlKey: Bool,
        shiftKey: Bool,
        altKey: Bool,
        enterToSend: Bool,
        isTurnBusy: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior = .queue,
        isAwaitingPermission: Bool = false
    ) -> OrbitComposerEnterAction {
        guard key == "Enter", !altKey else {
            return OrbitComposerEnterAction(submit: false, steerImmediately: false)
        }
        let hasMod = metaKey || ctrlKey
        let canSteer = isTurnBusy && !isAwaitingPermission
        let steerOnPrimary = canSteer && activeTurnSendBehavior == .steer
        let steerOnAlternate = canSteer && activeTurnSendBehavior != .steer

        if enterToSend {
            if hasMod && !shiftKey {
                return OrbitComposerEnterAction(submit: true, steerImmediately: steerOnAlternate)
            }
            if !hasMod && !shiftKey {
                return OrbitComposerEnterAction(submit: true, steerImmediately: steerOnPrimary)
            }
            return OrbitComposerEnterAction(submit: false, steerImmediately: false)
        }

        if hasMod && shiftKey {
            return OrbitComposerEnterAction(submit: true, steerImmediately: steerOnAlternate)
        }
        if hasMod && !shiftKey {
            return OrbitComposerEnterAction(submit: true, steerImmediately: steerOnPrimary)
        }
        return OrbitComposerEnterAction(submit: false, steerImmediately: false)
    }

    public static func resolveTurnPresentation(
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior,
        hasCurrentAgent: Bool,
        isDraft: Bool
    ) -> OrbitComposerTurnPresentation {
        let isTurnBusy = isForegroundRunning || isAwaitingPermission
        if isAwaitingPermission {
            return OrbitComposerTurnPresentation(
                isTurnBusy: isTurnBusy,
                steerOnPrimarySubmit: false,
                tooltipKey: "composer.queueAwaitingApprovalHint",
                placeholderState: .awaitingApproval
            )
        }
        if isForegroundRunning {
            let steer = activeTurnSendBehavior == .steer
            return OrbitComposerTurnPresentation(
                isTurnBusy: isTurnBusy,
                steerOnPrimarySubmit: steer,
                tooltipKey: steer ? "composer.steerFollowUpHint" : "composer.queueFollowUpHint",
                placeholderState: steer ? .runningSteer : .running
            )
        }
        return OrbitComposerTurnPresentation(
            isTurnBusy: false,
            steerOnPrimarySubmit: false,
            tooltipKey: "common.send",
            placeholderState: (!isDraft && hasCurrentAgent) ? .followUp : .defaultPrompt
        )
    }

    /// Resolves all 14+1 contextual composer placeholder states mirroring `omni-composer.tsx:2146-2165`.
    public static func resolvePlaceholderState(
        slashDirective: OrbitComposerInlineDirective?,
        isPersonalAgentSession: Bool,
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        activeTurnSendBehavior: OrbitActiveTurnSendBehavior,
        hasCurrentAgent: Bool,
        isDraft: Bool
    ) -> OrbitComposerPlaceholderState {
        if let directive = slashDirective {
            switch directive {
            case .btw: return .btw
            case .goal: return .goal
            case .plan: return .plan
            case .review: return .review
            case .compact: return .compact
            case .orbit: return .orbit
            case .orbitHandoff: return .orbitHandoff
            case .orbitCommittee: return .orbitCommittee
            case .orbitAdvisor: return .orbitAdvisor
            }
        }
        if isPersonalAgentSession && !isAwaitingPermission {
            return .personalAgent
        }
        return resolveTurnPresentation(
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            activeTurnSendBehavior: activeTurnSendBehavior,
            hasCurrentAgent: hasCurrentAgent,
            isDraft: isDraft
        ).placeholderState
    }
}

// MARK: - Inline Mentions & Atomic Delete (`apps/desktop/src/lib/inline-mentions.ts`)

public struct OrbitInlineMentionTarget: Equatable, Hashable, Sendable {
    public let token: String
    public let kind: String
    public let path: String?
    public let symbolName: String?
    public let startLine: Int?

    public init(
        token: String,
        kind: String,
        path: String? = nil,
        symbolName: String? = nil,
        startLine: Int? = nil
    ) {
        self.token = token
        self.kind = kind
        self.path = path
        self.symbolName = symbolName
        self.startLine = startLine
    }
}

public struct OrbitInlineMentionSpan: Equatable, Hashable, Sendable {
    /// UTF-16 code unit start offset into draft text.
    public let start: Int
    /// UTF-16 code unit end offset (exclusive) into draft text.
    public let end: Int
    public let mention: OrbitInlineMentionTarget

    public init(start: Int, end: Int, mention: OrbitInlineMentionTarget) {
        self.start = start
        self.end = end
        self.mention = mention
    }
}

public struct OrbitAtomicMentionEditResult: Equatable, Hashable, Sendable {
    public let nextText: String
    /// UTF-16 code unit caret offset after removal.
    public let nextCursor: Int
    public let removedToken: String

    public init(nextText: String, nextCursor: Int, removedToken: String) {
        self.nextText = nextText
        self.nextCursor = nextCursor
        self.removedToken = removedToken
    }
}

public enum OrbitInlineMentionsLogic {
    private static func isMentionWordUnit(_ code: UInt16) -> Bool {
        (code >= 65 && code <= 90) // A-Z
            || (code >= 97 && code <= 122) // a-z
            || (code >= 48 && code <= 57) // 0-9
            || code == 95 // _
            || code == 36 // $
    }

    static func isTokenBoundary(in units: [UInt16], start: Int, length: Int) -> Bool {
        let end = start + length
        if start > 0 && isMentionWordUnit(units[start - 1]) {
            return false
        }
        if end >= units.count { return true }
        let next = units[end]
        if isMentionWordUnit(next) { return false }
        if next == 58 /* : */ {
            // Check for "::" or ":L<digit>"
            if end + 1 < units.count && units[end + 1] == 58 {
                return false
            }
            if end + 2 < units.count,
               units[end + 1] == 76 /* L */,
               units[end + 2] >= 48 && units[end + 2] <= 57
            {
                return false
            }
        }
        return true
    }

    private static func indexOfSubarray(
        _ needle: [UInt16],
        in haystack: [UInt16],
        from startIndex: Int
    ) -> Int? {
        guard !needle.isEmpty, startIndex >= 0, startIndex + needle.count <= haystack.count else {
            return nil
        }
        let limit = haystack.count - needle.count
        for i in startIndex...limit {
            var match = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    match = false
                    break
                }
            }
            if match { return i }
        }
        return nil
    }

    public static func findSpans(
        in text: String,
        mentions: [OrbitInlineMentionTarget]
    ) -> [OrbitInlineMentionSpan] {
        guard !text.isEmpty, !mentions.isEmpty else { return [] }
        let textUnits = Array(text.utf16)
        let sortedMentions = mentions
            .filter { !$0.token.isEmpty }
            .sorted { $0.token.utf16.count > $1.token.utf16.count }

        var candidates: [OrbitInlineMentionSpan] = []
        for mention in sortedMentions {
            let tokenUnits = Array(mention.token.utf16)
            var searchFrom = 0
            while searchFrom <= textUnits.count - tokenUnits.count {
                guard let idx = indexOfSubarray(tokenUnits, in: textUnits, from: searchFrom) else {
                    break
                }
                if isTokenBoundary(in: textUnits, start: idx, length: tokenUnits.count) {
                    candidates.append(
                        OrbitInlineMentionSpan(
                            start: idx,
                            end: idx + tokenUnits.count,
                            mention: mention
                        )
                    )
                }
                searchFrom = idx + 1
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end > rhs.end
        }

        var resolved: [OrbitInlineMentionSpan] = []
        var cursorEnd = 0
        for span in candidates {
            if span.start < cursorEnd { continue }
            resolved.append(span)
            cursorEnd = span.end
        }
        return resolved
    }

    private static func spliceSpanCleanly(
        _ text: String,
        start: Int,
        end: Int
    ) -> (nextText: String, nextCursor: Int) {
        let utf16 = text.utf16
        let safeStart = max(0, min(utf16.count, start))
        let safeEnd = max(safeStart, min(utf16.count, end))
        let startIdx = utf16.index(utf16.startIndex, offsetBy: safeStart)
        let endIdx = utf16.index(utf16.startIndex, offsetBy: safeEnd)

        var left = String(utf16[utf16.startIndex..<startIdx]) ?? ""
        var right = String(utf16[endIdx..<utf16.endIndex]) ?? ""

        if left.hasSuffix(" ") && right.hasPrefix(" ") {
            right.removeFirst()
        } else if left.isEmpty && right.hasPrefix(" ") {
            right.removeFirst()
        } else if right.isEmpty && left.hasSuffix(" ") {
            left.removeLast()
        }
        return (left + right, left.utf16.count)
    }

    public static func resolveAtomicBackspace(
        text: String,
        selectionStart: Int,
        selectionEnd: Int,
        mentions: [OrbitInlineMentionTarget]
    ) -> OrbitAtomicMentionEditResult? {
        guard selectionStart == selectionEnd, selectionStart > 0, !mentions.isEmpty else {
            return nil
        }
        let spans = findSpans(in: text, mentions: mentions)
        for span in spans {
            if selectionStart > span.start && selectionStart <= span.end {
                let spliced = spliceSpanCleanly(text, start: span.start, end: span.end)
                return OrbitAtomicMentionEditResult(
                    nextText: spliced.nextText,
                    nextCursor: spliced.nextCursor,
                    removedToken: span.mention.token
                )
            }
        }
        return nil
    }

    public static func resolveAtomicDelete(
        text: String,
        selectionStart: Int,
        selectionEnd: Int,
        mentions: [OrbitInlineMentionTarget]
    ) -> OrbitAtomicMentionEditResult? {
        guard selectionStart == selectionEnd, selectionStart < text.utf16.count, !mentions.isEmpty else {
            return nil
        }
        let spans = findSpans(in: text, mentions: mentions)
        for span in spans {
            if selectionStart >= span.start && selectionStart < span.end {
                let spliced = spliceSpanCleanly(text, start: span.start, end: span.end)
                return OrbitAtomicMentionEditResult(
                    nextText: spliced.nextText,
                    nextCursor: spliced.nextCursor,
                    removedToken: span.mention.token
                )
            }
        }
        return nil
    }

    public static func removeMention(from text: String, token: String) -> String {
        guard !text.isEmpty, !token.isEmpty else { return text }
        let tokenUnits = Array(token.utf16)
        var current = text
        var guardCount = 0
        while guardCount < 64 {
            guardCount += 1
            let units = Array(current.utf16)
            var foundIdx: Int?
            var searchFrom = 0
            while searchFrom <= units.count - tokenUnits.count {
                guard let idx = indexOfSubarray(tokenUnits, in: units, from: searchFrom) else {
                    break
                }
                if isTokenBoundary(in: units, start: idx, length: tokenUnits.count) {
                    foundIdx = idx
                    break
                }
                searchFrom = idx + 1
            }
            guard let matchStart = foundIdx else { break }
            current = spliceSpanCleanly(current, start: matchStart, end: matchStart + tokenUnits.count).nextText
        }
        return current
    }

    public static func isValidHttpsReferenceUrl(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10, trimmed.count <= 2048 else { return false }
        guard trimmed.lowercased().hasPrefix("https://") else { return false }
        for scalar in trimmed.unicodeScalars {
            if scalar.value <= 0x1F || scalar.value == 0x7F
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar == "<" || scalar == ">" || scalar == "\"" || scalar == "'"
            {
                return false
            }
        }
        let rest = String(trimmed.dropFirst(8))
        let authority = rest.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first.map(String.init) ?? ""
        guard !authority.isEmpty, !authority.contains("@") else { return false }
        let host = authority.split(separator: ":").first.map(String.init) ?? ""
        let hasAlnum = host.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        return hasAlnum && (host.contains(".") || host.lowercased() == "localhost")
    }

    public static func shortWebUrlLabel(_ url: String) -> String {
        var clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.lowercased().hasPrefix("https://") {
            clean = String(clean.dropFirst(8))
        }
        while clean.hasSuffix("/") {
            clean.removeLast()
        }
        return clean.count <= 44 ? clean : String(clean.prefix(43)) + "…"
    }

    public static func buildFolderTreeSummary(
        folderPath: String,
        workspaceFiles: [String],
        maxEntries: Int = 80
    ) -> (fileCount: Int, treeSummary: String) {
        var cleanFolder = folderPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while cleanFolder.hasSuffix("/") {
            cleanFolder.removeLast()
        }
        guard !cleanFolder.isEmpty else { return (0, "") }

        let prefix = "\(cleanFolder)/"
        var matched: [String] = []
        for raw in workspaceFiles {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
            if norm.hasPrefix(prefix) {
                matched.append(String(norm.dropFirst(prefix.count)))
            }
        }
        matched.sort { $0.localizedCompare($1) == .orderedAscending }
        let total = matched.count
        if total == 0 {
            return (0, "Directory `\(cleanFolder)/` (no indexed files cached yet).")
        }
        let shown = Array(matched.prefix(max(0, maxEntries)))
        var lines = shown.map { "- \($0)" }
        if total > shown.count {
            lines.append("- … (+\(total - shown.count) more files)")
        }
        return (total, lines.joined(separator: "\n"))
    }

    public static func expandClaudeCommandArguments(
        templateContent: String,
        argumentsText: String
    ) -> String {
        let strippedBom = templateContent.hasPrefix("\u{FEFF}")
            ? String(templateContent.dropFirst())
            : templateContent
        // Normalize CRLF and CR -> LF before frontmatter detection so Swift's `\r\n` grapheme
        // cluster never breaks `dropFirst` counts or `firstIndex(of: "\n")`.
        let normalized = strippedBom
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var body = normalized
        if normalized.hasPrefix("---\n") {
            let rest = String(normalized.dropFirst(4))
            let lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
            var offset = rest.startIndex
            for line in lines {
                let lineStr = String(line)
                let afterLine: String.Index
                if let nlIdx = rest[offset...].firstIndex(of: "\n") {
                    afterLine = rest.index(after: nlIdx)
                } else {
                    afterLine = rest.endIndex
                }
                if lineStr == "---" || lineStr == "..." {
                    body = String(rest[afterLine...])
                    break
                }
                offset = afterLine
            }
        }
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArgs = argumentsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanBody.contains("$ARGUMENTS") {
            return cleanBody
                .replacingOccurrences(of: "$ARGUMENTS", with: cleanArgs)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleanArgs.isEmpty { return cleanBody }
        if cleanBody.isEmpty { return cleanArgs }
        return "\(cleanBody)\n\n\(cleanArgs)"
    }
}
