import Foundation

// MARK: - Live Stall Detection (`stage-tool-renderers.tsx:294-346`)

public struct OrbitLiveStallState: Equatable, Hashable, Sendable {
    public let elapsedMs: Int64
    public let isSilentStall: Bool
    public let isThinkingStall: Bool
    public let showInterruptContinue: Bool

    public init(
        elapsedMs: Int64,
        isSilentStall: Bool,
        isThinkingStall: Bool,
        showInterruptContinue: Bool
    ) {
        self.elapsedMs = elapsedMs
        self.isSilentStall = isSilentStall
        self.isThinkingStall = isThinkingStall
        self.showInterruptContinue = showInterruptContinue
    }
}

// MARK: - Disclosure State LRU Store (`apps/desktop/src/lib/disclosure-state.ts`)

public struct OrbitDisclosureStateEntry: Codable, Equatable, Hashable, Sendable {
    public let expanded: Bool
    public let anchorSeq: Int64

    public init(expanded: Bool, anchorSeq: Int64) {
        self.expanded = expanded
        self.anchorSeq = anchorSeq
    }
}

/// Bounded 400-entry session-scoped LRU store for manual expand/collapse overrides across
/// optimistic turn confirmation (`anchorSeq == 0` -> positive `seq`), agent ID migration
/// (`opt_<req>` -> `ag_<id>`), and virtualization recycling.
/// Uses an O(1) monotonic `lastTouchTick: UInt64` instead of linear array shifts.
public struct OrbitDisclosureStateStore: Equatable, Sendable {
    public static let defaultMaxEntries = 400

    private struct Record: Equatable, Sendable {
        var entry: OrbitDisclosureStateEntry
        var lastTouchTick: UInt64
    }

    public let maxEntries: Int
    private var tickCounter: UInt64 = 0
    private var records: [String: Record] = [:]

    public init(maxEntries: Int = OrbitDisclosureStateStore.defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    public var count: Int { records.count }

    private static func buildKey(agentId: String, turnIndex: Int, workOrdinal: Int) -> String {
        "\(agentId)::t\(turnIndex)::w\(workOrdinal)"
    }

    private mutating func nextTick() -> UInt64 {
        tickCounter &+= 1
        return tickCounter
    }

    /// Looks up a saved manual override. Promotes optimistic entries (`entry.anchorSeq == 0`)
    /// once the daemon assigns a real positive `anchorSeq`, and refreshes LRU recency in O(1).
    public mutating func get(
        agentId: String,
        turnIndex: Int,
        workOrdinal: Int,
        anchorSeq: Int64
    ) -> Bool? {
        guard !agentId.isEmpty else { return nil }
        let key = Self.buildKey(agentId: agentId, turnIndex: turnIndex, workOrdinal: workOrdinal)
        guard var record = records[key] else { return nil }

        if record.entry.anchorSeq == anchorSeq {
            record.lastTouchTick = nextTick()
            records[key] = record
            return record.entry.expanded
        }
        if record.entry.anchorSeq == 0 && anchorSeq > 0 {
            record.entry = OrbitDisclosureStateEntry(expanded: record.entry.expanded, anchorSeq: anchorSeq)
            record.lastTouchTick = nextTick()
            records[key] = record
            return record.entry.expanded
        }
        return nil
    }

    /// Read-only inspection without mutating LRU order or promoting optimistic anchors.
    public func peek(
        agentId: String,
        turnIndex: Int,
        workOrdinal: Int,
        anchorSeq: Int64
    ) -> Bool? {
        guard !agentId.isEmpty else { return nil }
        let key = Self.buildKey(agentId: agentId, turnIndex: turnIndex, workOrdinal: workOrdinal)
        guard let record = records[key] else { return nil }
        if record.entry.anchorSeq == anchorSeq || (record.entry.anchorSeq == 0 && anchorSeq > 0) {
            return record.entry.expanded
        }
        return nil
    }

    public mutating func set(
        agentId: String,
        turnIndex: Int,
        workOrdinal: Int,
        anchorSeq: Int64,
        expanded: Bool
    ) {
        guard !agentId.isEmpty else { return }
        let key = Self.buildKey(agentId: agentId, turnIndex: turnIndex, workOrdinal: workOrdinal)
        let tick = nextTick()
        records[key] = Record(
            entry: OrbitDisclosureStateEntry(expanded: expanded, anchorSeq: anchorSeq),
            lastTouchTick: tick
        )
        while records.count > maxEntries {
            guard let oldestKey = records.min(by: { lhs, rhs in
                if lhs.value.lastTouchTick != rhs.value.lastTouchTick {
                    return lhs.value.lastTouchTick < rhs.value.lastTouchTick
                }
                return lhs.key < rhs.key
            })?.key else {
                break
            }
            records.removeValue(forKey: oldestKey)
        }
    }

    /// Migrates saved overrides when a new conversation transitions from `opt_<req>` to `ag_<id>`.
    public mutating func migrateAgent(from fromAgentId: String, to toAgentId: String) {
        guard !fromAgentId.isEmpty, !toAgentId.isEmpty, fromAgentId != toAgentId else { return }
        let prefix = "\(fromAgentId)::"
        let moving = records
            .filter { $0.key.hasPrefix(prefix) }
            .sorted { $0.value.lastTouchTick < $1.value.lastTouchTick }
        for (oldKey, record) in moving {
            records.removeValue(forKey: oldKey)
            let suffix = String(oldKey.dropFirst(prefix.count))
            let nextKey = "\(toAgentId)::\(suffix)"
            if records[nextKey] == nil {
                records[nextKey] = record
            }
        }
    }

    public mutating func clear() {
        records.removeAll()
        tickCounter = 0
    }
}

// MARK: - Rich Timer, Compaction, Account Switch & Agent Message Cleaning Types

public struct OrbitRichTimerToolCall: Equatable, Hashable, Sendable {
    public enum Action: String, Codable, Equatable, Hashable, Sendable {
        case create
        case cancel
        case list
    }

    public let action: Action
    public let durationSeconds: Double?
    public let cronExpression: String?
    public let condition: String?
    public let prompt: String?
    public let timerId: String?

    public init(
        action: Action,
        durationSeconds: Double? = nil,
        cronExpression: String? = nil,
        condition: String? = nil,
        prompt: String? = nil,
        timerId: String? = nil
    ) {
        self.action = action
        self.durationSeconds = durationSeconds
        self.cronExpression = cronExpression
        self.condition = condition
        self.prompt = prompt
        self.timerId = timerId
    }
}

public struct OrbitParsedCompactionLabel: Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Equatable, Hashable, Sendable {
        case `default`
        case auto
        case handoff
        case custom
    }

    public let kind: Kind
    public let meta: String?
    public let customText: String?

    public init(kind: Kind, meta: String? = nil, customText: String? = nil) {
        self.kind = kind
        self.meta = meta
        self.customText = customText
    }
}

public struct OrbitParsedAccountSwitchNotice: Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Equatable, Hashable, Sendable {
        case switched
        case reloaded
    }

    public let kind: Kind
    public let provider: String?
    public let account: String

    public init(kind: Kind, provider: String?, account: String) {
        self.kind = kind
        self.provider = provider
        self.account = account
    }
}


// MARK: - Stage Copy, Activity & Semantic Icon Parity Logic (Desktop Mirror)

public enum OrbitStageParityLogic {
    public static let thinkingSymbol = "brain"
    public static let failureSymbol = "exclamationmark.triangle"
    public static let earlierStepsSymbol = "chevron.up.chevron.down"
    public static let compactionSymbol = "arrow.down.and.line.horizontal.and.arrow.up"
    public static let wakeupSymbol = "arrow.clockwise"

    public enum LastLiveSegmentKind: Equatable, Sendable {
        case none
        case assistantMessage(isStreaming: Bool)
        case agentMessage
        case notice
        case wakeup(label: String)
        case liveCompaction
        case compaction
        case stepGroup
    }

    public static func isLiveCompactionSegment(key: String, label: String) -> Bool {
        if key.hasPrefix("compact-live-") {
            return true
        }
        let lower = label.lowercased()
        return lower.contains("compacting") || lower.contains("compaction requested")
    }

    public enum TrailingActivityResolution: Equatable, Sendable {
        case working
        case thinking
        case customStatus(String)
    }

    public enum SearchSubkind: Equatable, Sendable {
        case web
        case glob
        case grep
    }

    public enum GenericSubagentToolKind: Equatable, Sendable {
        case dispatch
        case message
    }

    public struct ParsedGenericToolName: Equatable, Sendable {
        public let serverName: String?
        public let actionLabel: String
        public let displayLabel: String

        public init(serverName: String?, actionLabel: String, displayLabel: String) {
            self.serverName = serverName
            self.actionLabel = actionLabel
            self.displayLabel = displayLabel
        }
    }

    public struct ParsedTimerToolCall: Equatable, Sendable {
        public enum Action: Equatable, Sendable {
            case create
            case cancel
            case list
        }

        public let action: Action
        public let durationSeconds: Double?
        public let cronExpression: String?

        public init(action: Action, durationSeconds: Double?, cronExpression: String?) {
            self.action = action
            self.durationSeconds = durationSeconds
            self.cronExpression = cronExpression
        }
    }

    public enum StageToolIconSemantic: String, Equatable, Sendable {
        case shell
        case fileRead
        case fileCreate
        case fileEdit
        case searchText
        case searchFiles
        case web
        case subagent
        case timer
        case message
        case plan
        case mcp
        case generic
    }

    private static let wakingBackgroundTaskRegex = try? NSRegularExpression(
        pattern: #"background[_\s]task"#,
        options: [.caseInsensitive]
    )
    private static let webSearchTitleRegex = try? NSRegularExpression(
        pattern: #"\b(?:web|internet|google|bing|url)\b"#,
        options: [.caseInsensitive]
    )
    private static let globSearchTitleRegex = try? NSRegularExpression(
        pattern: #"\b(?:glob|find files|file pattern|list files)\b"#,
        options: [.caseInsensitive]
    )
    private static let fileCreateTitleRegex = try? NSRegularExpression(
        pattern: #"^(?:create|created|write|wrote)\b"#,
        options: [.caseInsensitive]
    )
    private static let diffDevNullRegex = try? NSRegularExpression(
        pattern: #"---\s+/dev/null"#
    )
    private static let camelBoundaryRegex = try? NSRegularExpression(
        pattern: #"([a-z0-9])([A-Z])"#
    )
    private static let serverPluginPrefixRegex = try? NSRegularExpression(
        pattern: #"^plugin_[^_]+_"#,
        options: [.caseInsensitive]
    )
    private static let managedDispatchRegex = try? NSRegularExpression(
        pattern: #"^(?:(?:mcp )?orbit )?(?:create agent|spawn workspace peer)$"#,
        options: [.caseInsensitive]
    )
    private static let invokeSubagentPhraseRegex = try? NSRegularExpression(
        pattern: #"^(?:invoke|spawn)\s+subagent$"#,
        options: [.caseInsensitive]
    )

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex, !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func ensureTrailingEllipsis(_ text: String) -> String {
        text.hasSuffix("…") ? text : "\(text)…"
    }

    /// Single source of truth mirroring Desktop `stage-turn-card.tsx`:
    /// - Empty `lastSegment` (brand new turn before first event) -> `.working` (`Working…` / `处理中…`)
    /// - Non-hidden trailing `wakeup` label -> `.customStatus("<label>…")`
    /// - `agentStatusLabel` matching `/waking/i` (excluding `background_task` / `background task`) -> `.customStatus("<status>…")`
    /// - Any other non-streaming post-segment gap (after assistant prose, agent message, notice, compaction) -> `.thinking` (`Thinking…` / `思考中…`)
    public static func resolveTrailingActivity(
        isTurnActive: Bool,
        hasLiveBackgroundTasks: Bool,
        agentStatusLabel: String?,
        lastSegment: LastLiveSegmentKind
    ) -> TrailingActivityResolution? {
        guard isTurnActive else { return nil }
        if hasLiveBackgroundTasks || OrbitAgentLogic.isBackgroundWaitingStatusLabel(agentStatusLabel) {
            return nil
        }
        if case let .wakeup(label) = lastSegment,
           OrbitAgentLogic.isWaitingWakeupLabel(label) {
            return nil
        }
        switch lastSegment {
        case .stepGroup, .liveCompaction:
            return nil
        case let .assistantMessage(isStreaming):
            if isStreaming { return nil }
        case .none, .agentMessage, .notice, .wakeup, .compaction:
            break
        }

        if case .none = lastSegment {
            return .working
        }
        if case let .wakeup(label) = lastSegment {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !OrbitAgentLogic.isHiddenWakeupLabel(trimmed) {
                return .customStatus(ensureTrailingEllipsis(trimmed))
            }
        }
        if let status = agentStatusLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !status.isEmpty,
           status.range(of: "waking", options: .caseInsensitive) != nil,
           !matches(wakingBackgroundTaskRegex, in: status) {
            return .customStatus(ensureTrailingEllipsis(status))
        }
        return .thinking
    }

    /// Maps semantic tool kinds to restrained iOS 16+ SF Symbols aligned with Desktop Lucide icons.
    public static func sfSymbolName(for semantic: StageToolIconSemantic) -> String {
        switch semantic {
        case .shell:
            return "terminal"
        case .fileRead:
            return "doc.text"
        case .fileCreate:
            return "doc.badge.plus"
        case .fileEdit:
            return "pencil.line"
        case .searchText:
            return "magnifyingglass"
        case .searchFiles:
            return "doc.text.magnifyingglass"
        case .web:
            return "globe"
        case .subagent:
            return "arrow.triangle.branch"
        case .timer:
            return "timer"
        case .message:
            return "text.bubble"
        case .plan:
            return "list.bullet.clipboard"
        case .mcp, .generic:
            return "wrench"
        }
    }

    public static func classifySearchTool(query: String, summaryTitle: String) -> SearchSubkind {
        let titleTrimmed = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryTrimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerQuery = queryTrimmed.lowercased()
        if matches(webSearchTitleRegex, in: titleTrimmed)
            || lowerQuery.hasPrefix("http://")
            || lowerQuery.hasPrefix("https://") {
            return .web
        }
        let hasWhitespace = queryTrimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        if matches(globSearchTitleRegex, in: titleTrimmed)
            || (!hasWhitespace && (queryTrimmed.hasPrefix("*/") || queryTrimmed.hasPrefix("**/"))) {
            return .glob
        }
        return .grep
    }

    public static func isFileCreate(summaryTitle: String, unifiedDiff: String?) -> Bool {
        let trimmed = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if matches(fileCreateTitleRegex, in: trimmed) {
            return true
        }
        if let unifiedDiff, matches(diffDevNullRegex, in: unifiedDiff) {
            return true
        }
        return false
    }

    public static func basenameOfPath(_ filePath: String) -> String {
        var trimmed = filePath
        while trimmed.hasSuffix("/") || trimmed.hasSuffix("\\") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        return parts.last.map(String.init) ?? trimmed
    }

    private static func stripRunPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("run") else { return trimmed }
        let afterRun = trimmed.dropFirst(3)
        guard let first = afterRun.unicodeScalars.first,
              CharacterSet.whitespacesAndNewlines.contains(first) else {
            return trimmed
        }
        return afterRun.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedToolLeaf(_ toolName: String) -> String {
        let stripped = stripRunPrefix(toolName).lowercased()
        guard !stripped.isEmpty else { return "" }
        let replacedDunder = stripped.replacingOccurrences(of: "__", with: "/")
        let last = replacedDunder.split(whereSeparator: { $0 == ":" || $0 == "/" || $0 == "." }).last.map(String.init) ?? stripped
        return last
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "_")
    }

    public static func isTimerToolName(_ toolName: String) -> Bool {
        let leaf = normalizedToolLeaf(toolName)
        return leaf == "schedule"
            || leaf == "orbit_timer"
            || leaf == "mcp_orbit_orbit_timer"
            || leaf == "schedule_wakeup"
    }

    public static func classifyGenericSubagentTool(_ toolName: String) -> GenericSubagentToolKind? {
        let stripped = stripRunPrefix(toolName)
        guard !stripped.isEmpty else { return nil }
        let cleanForManaged = stripped
            .lowercased()
            .map { ch -> Character in
                if ch == "_" || ch == "/" || ch == ":" || ch == "." || ch.isWhitespace {
                    return " "
                }
                return ch
            }
        let collapsedManaged = String(cleanForManaged)
            .split(separator: " ")
            .joined(separator: " ")
        if matches(managedDispatchRegex, in: collapsedManaged)
            || matches(invokeSubagentPhraseRegex, in: stripped) {
            return .dispatch
        }
        guard let firstToken = stripped.split(whereSeparator: { $0.isWhitespace }).first else {
            return nil
        }
        let lowerFirst = String(firstToken).lowercased()
        let replacedDunder = lowerFirst.replacingOccurrences(of: "__", with: "/")
        let leaf = replacedDunder.split(whereSeparator: { $0 == ":" || $0 == "/" || $0 == "." }).last.map(String.init) ?? lowerFirst
        if leaf == "invoke_subagent" || leaf == "spawn_subagent" {
            return .dispatch
        }
        let cleanLeaf = leaf.replacingOccurrences(of: "_", with: " ")
        if matches(managedDispatchRegex, in: cleanLeaf) {
            return .dispatch
        }
        switch leaf {
        case "send_message", "sendmessage", "send_agent_prompt", "message_peer",
             "mcp_orbit_send_agent_prompt", "mcp_orbit_message_peer":
            return .message
        default:
            return nil
        }
    }

    private static func parseJsonObject(_ raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parsed
    }

    public static func parseTimerToolCall(toolName: String, argumentsJson: String = "") -> ParsedTimerToolCall? {
        guard let detailed = parseDetailedTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) else {
            return nil
        }
        let action: ParsedTimerToolCall.Action
        switch detailed.action {
        case .create: action = .create
        case .cancel: action = .cancel
        case .list: action = .list
        }
        return ParsedTimerToolCall(
            action: action,
            durationSeconds: detailed.durationSeconds,
            cronExpression: detailed.cronExpression
        )
    }

    public static func parseWaitAgentsToolCall(toolName: String, argumentsJson: String = "") -> Int? {
        let lower = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isWaitTool = lower == "wait_agents"
            || lower == "wait_subagents"
            || lower.hasSuffix("__wait_agents")
            || lower.hasSuffix("__wait_subagents")
            || lower.hasSuffix("_wait_agents")
            || lower.hasSuffix("_wait_subagents")
            || lower.hasSuffix("/wait_agents")
            || lower.hasSuffix("/wait_subagents")
        let isOrbitAgent = lower == "orbit_agent"
            || lower.hasSuffix("__orbit_agent")
            || lower.hasSuffix("_orbit_agent")
            || lower.hasSuffix("/orbit_agent")

        guard isWaitTool || isOrbitAgent else { return nil }
        let args = parseJsonObject(argumentsJson)
        if !isWaitTool {
            let action = (args?["action"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            guard action == "wait" || action == "await" else { return nil }
        }
        let ids = (args?["agent_ids"] as? [Any])?.compactMap { element -> String? in
            guard let str = element as? String else { return nil }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } ?? []
        return max(1, ids.count)
    }

    private static func humanizeIdentifier(_ raw: String) -> String {
        let spaced = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .map { ch -> Character in
                (ch == "." || ch == "_" || ch == "-") ? " " : ch
            }
        var text = String(spaced)
        if let regex = camelBoundaryRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1 $2")
        }
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard let first = collapsed.first else { return raw }
        return String(first).uppercased() + collapsed.dropFirst().lowercased()
    }

    private static let shortUpperAcronyms: Set<String> = ["gh", "pr", "ci", "db", "ui", "ai", "os", "ip"]

    private static func formatServerTitle(_ rawServer: String) -> String {
        var text = rawServer
        if let regex = serverPluginPrefixRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }
        let parts = text
            .map { ($0 == "." || $0 == "_" || $0 == "-") ? Character(" ") : $0 }
        let tokens = String(parts).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return rawServer }
        return tokens.map { part in
            if part.count <= 3 && shortUpperAcronyms.contains(part.lowercased()) {
                return part.uppercased()
            }
            guard let first = part.first else { return part }
            return String(first).uppercased() + part.dropFirst()
        }.joined(separator: " ")
    }

    public static func parseGenericToolName(_ rawName: String) -> ParsedGenericToolName {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ParsedGenericToolName(serverName: nil, actionLabel: "tool", displayLabel: "Tool")
        }
        if trimmed.hasPrefix("mcp__") {
            let rest = String(trimmed.dropFirst(5))
            let parts = rest.components(separatedBy: "__").filter { !$0.isEmpty }
            if parts.count >= 2 {
                let serverName = formatServerTitle(parts[0])
                let actionRaw = parts.dropFirst().joined(separator: " ")
                let actionLabel = humanizeIdentifier(actionRaw).lowercased()
                return ParsedGenericToolName(
                    serverName: serverName,
                    actionLabel: actionLabel,
                    displayLabel: "\(serverName): \(actionLabel)"
                )
            }
        }
        if let colonIdx = trimmed.firstIndex(of: ":"),
           colonIdx > trimmed.startIndex,
           trimmed.index(after: colonIdx) < trimmed.endIndex {
            let serverName = formatServerTitle(String(trimmed[..<colonIdx]))
            let actionLabel = humanizeIdentifier(String(trimmed[trimmed.index(after: colonIdx)...])).lowercased()
            return ParsedGenericToolName(
                serverName: serverName,
                actionLabel: actionLabel,
                displayLabel: "\(serverName): \(actionLabel)"
            )
        }
        let humanized = humanizeIdentifier(trimmed)
        return ParsedGenericToolName(
            serverName: nil,
            actionLabel: humanized.lowercased(),
            displayLabel: humanized
        )
    }

    public static func resolvedStageDurationParts(_ milliseconds: Int64) -> (hours: Int, minutes: Int, seconds: Int) {
        let totalSeconds = max(1, Int((Double(max(0, milliseconds)) / 1000.0).rounded()))
        if totalSeconds < 60 {
            return (0, 0, totalSeconds)
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes >= 60 {
            return (minutes / 60, minutes % 60, 0)
        }
        return (0, minutes, seconds)
    }
}


// MARK: - OrbitStageParityLogic Extensions (Augmenting existing OrbitStageParityLogic in OrbitIosLogic.swift)

public extension OrbitStageParityLogic {
    static let silentStallThresholdMs: Int64 = 90_000
    static let thinkingStallThresholdMs: Int64 = 90_000
    static let queuedNoProgressThresholdMs: Int64 = 30_000

    /// Mirrors `stage-tool-renderers.tsx:298-346`:
    /// 90s silent stall, 90s thinking stall, 30s queued-no-progress, and offline suppression guard.
    static func computeLiveStallState(
        nowMs: Int64,
        startedAtMs: Int64,
        lastActivityMs: Int64? = nil,
        lastVisibleProgressMs: Int64? = nil,
        isNetworkOffline: Bool = false,
        stallLabel: String? = "",
        queuedNotificationCount: Int = 0
    ) -> OrbitLiveStallState {
        let elapsedMs = max(0, nowMs - startedAtMs)
        let effectiveActivityMs = lastActivityMs ?? startedAtMs
        let effectiveVisibleProgressMs = lastVisibleProgressMs ?? effectiveActivityMs
        let silentMs = max(0, nowMs - effectiveActivityMs)
        let noProgressMs = max(0, nowMs - effectiveVisibleProgressMs)

        let isSilentStall =
            !isNetworkOffline
            && stallLabel != nil
            && silentMs >= silentStallThresholdMs

        let isThinkingStall: Bool
        if !isNetworkOffline,
           stallLabel != nil,
           !isSilentStall,
           let lastVisible = lastVisibleProgressMs,
           effectiveActivityMs > lastVisible,
           noProgressMs >= thinkingStallThresholdMs
        {
            isThinkingStall = true
        } else {
            isThinkingStall = false
        }

        let showInterruptContinue =
            !isNetworkOffline
            && queuedNotificationCount > 0
            && (isSilentStall || isThinkingStall || noProgressMs >= queuedNoProgressThresholdMs)

        return OrbitLiveStallState(
            elapsedMs: elapsedMs,
            isSilentStall: isSilentStall,
            isThinkingStall: isThinkingStall,
            showInterruptContinue: showInterruptContinue
        )
    }

    /// Detailed timer tool call parser extracting `condition`, `prompt`, and `timerId` in addition
    /// to `action`, `durationSeconds`, and `cronExpression` (`timeline-coalesce.ts:237-297`).
    static func parseDetailedTimerToolCall(
        toolName: String,
        argumentsJson: String = ""
    ) -> OrbitRichTimerToolCall? {
        guard isTimerToolName(toolName) else { return nil }
        let trimmed = argumentsJson.trimmingCharacters(in: .whitespacesAndNewlines)
        var args: [String: Any]?
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            args = parsed
        }

        let rawAction = (args?["action"] ?? args?["Action"]) as? String
        let normAction = rawAction?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let action: OrbitRichTimerToolCall.Action
        if normAction == "cancel" || normAction == "delete" {
            action = .cancel
        } else if normAction == "list" {
            action = .list
        } else {
            action = .create
        }

        let rawSeconds = args?["duration_seconds"] ?? args?["DurationSeconds"]
        let durationSeconds: Double? = {
            if let num = rawSeconds as? NSNumber, !(rawSeconds is Bool) {
                let val = num.doubleValue
                return val.isFinite && val > 0 ? val : nil
            }
            return nil
        }()

        func trimmedNonEmpty(_ key1: String, _ key2: String, _ key3: String? = nil) -> String? {
            let candidate = (args?[key1] ?? args?[key2] ?? (key3.flatMap { args?[$0] })) as? String
            let clean = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return clean.isEmpty ? nil : clean
        }

        let cronExpression = trimmedNonEmpty("cron_expression", "CronExpression")
        let rawCond = trimmedNonEmpty("timer_condition", "TimerCondition", "condition")
        let condition = rawCond?.lowercased() == "never" ? nil : rawCond
        let prompt = trimmedNonEmpty("prompt", "Prompt")
        let timerId = trimmedNonEmpty("timer_id", "TimerId")

        return OrbitRichTimerToolCall(
            action: action,
            durationSeconds: durationSeconds,
            cronExpression: cronExpression,
            condition: condition,
            prompt: prompt,
            timerId: timerId
        )
    }

    /// Mirrors `stage-step-group.tsx:1120-1151`.
    static func parseCompactionLabel(
        _ raw: String?,
        forceManual: Bool = false
    ) -> OrbitParsedCompactionLabel {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = trimmed.lowercased()
        if trimmed.isEmpty
            || lower == "context compacted"
            || lower.hasPrefix("compacting context")
            || lower == "compaction requested"
        {
            return OrbitParsedCompactionLabel(kind: .default, meta: nil, customText: nil)
        }

        var base = trimmed
        var meta: String?
        if let regex = StageParityRegexes.compactionTokenMeta {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, options: [], range: range),
               let baseRange = Range(match.range(at: 1), in: trimmed),
               let metaRange = Range(match.range(at: 2), in: trimmed)
            {
                base = trimmed[baseRange].trimmingCharacters(in: .whitespacesAndNewlines)
                let parsedMeta = trimmed[metaRange].trimmingCharacters(in: .whitespacesAndNewlines)
                meta = parsedMeta.isEmpty ? nil : parsedMeta
            }
        }

        let baseLower = base.lowercased()
        if baseLower == "context compacted automatically" {
            return OrbitParsedCompactionLabel(kind: forceManual ? .default : .auto, meta: meta, customText: nil)
        }
        if baseLower == "context compacted" {
            return OrbitParsedCompactionLabel(kind: .default, meta: meta, customText: nil)
        }
        if baseLower.hasPrefix("context compacted for summary handoff") {
            return OrbitParsedCompactionLabel(kind: .handoff, meta: meta, customText: nil)
        }
        return OrbitParsedCompactionLabel(kind: .custom, meta: meta, customText: base)
    }

    /// Mirrors `stage-helpers.ts:1717-1755`.
    static func parseAccountSwitchNotice(_ rawMessage: String?) -> OrbitParsedAccountSwitchNotice? {
        guard let rawMessage else { return nil }
        let trimChars = CharacterSet(charactersIn: "─—- \t\n\r")
        let unwrapped = rawMessage.trimmingCharacters(in: trimChars)
        guard !unwrapped.isEmpty else { return nil }

        let range = NSRange(unwrapped.startIndex..<unwrapped.endIndex, in: unwrapped)

        if let regex = StageParityRegexes.accountSwitchReloaded,
           let match = regex.firstMatch(in: unwrapped, options: [], range: range),
           let provRange = Range(match.range(at: 1), in: unwrapped),
           let acctRange = Range(match.range(at: 2), in: unwrapped)
        {
            let provider = unwrapped[provRange].trimmingCharacters(in: .whitespacesAndNewlines)
            let account = unwrapped[acctRange].trimmingCharacters(in: .whitespacesAndNewlines)
            if !provider.isEmpty && !account.isEmpty {
                return OrbitParsedAccountSwitchNotice(kind: .reloaded, provider: provider, account: account)
            }
        }

        if let regex = StageParityRegexes.accountSwitchProvider,
           let match = regex.firstMatch(in: unwrapped, options: [], range: range),
           let provRange = Range(match.range(at: 1), in: unwrapped),
           let acctRange = Range(match.range(at: 2), in: unwrapped)
        {
            let provider = unwrapped[provRange].trimmingCharacters(in: .whitespacesAndNewlines)
            let account = unwrapped[acctRange].trimmingCharacters(in: .whitespacesAndNewlines)
            if !provider.isEmpty && !account.isEmpty {
                return OrbitParsedAccountSwitchNotice(kind: .switched, provider: provider, account: account)
            }
        }

        if let regex = StageParityRegexes.accountSwitchContinue,
           let match = regex.firstMatch(in: unwrapped, options: [], range: range),
           let acctRange = Range(match.range(at: 1), in: unwrapped)
        {
            let account = unwrapped[acctRange].trimmingCharacters(in: .whitespacesAndNewlines)
            if !account.isEmpty {
                return OrbitParsedAccountSwitchNotice(kind: .switched, provider: nil, account: account)
            }
        }

        return nil
    }

}
