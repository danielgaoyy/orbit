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
public struct OrbitDisclosureStateStore: Equatable, Sendable {
    public static let defaultMaxEntries = 400

    public let maxEntries: Int
    private var order: [String] = []
    private var entries: [String: OrbitDisclosureStateEntry] = [:]

    public init(maxEntries: Int = OrbitDisclosureStateStore.defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    public var count: Int { entries.count }

    private static func buildKey(agentId: String, turnIndex: Int, workOrdinal: Int) -> String {
        "\(agentId)::t\(turnIndex)::w\(workOrdinal)"
    }

    private mutating func touchKey(_ key: String) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }

    /// Looks up a saved manual override. Promotes optimistic entries (`entry.anchorSeq == 0`)
    /// once the daemon assigns a real positive `anchorSeq`, and refreshes LRU recency.
    public mutating func get(
        agentId: String,
        turnIndex: Int,
        workOrdinal: Int,
        anchorSeq: Int64
    ) -> Bool? {
        guard !agentId.isEmpty else { return nil }
        let key = Self.buildKey(agentId: agentId, turnIndex: turnIndex, workOrdinal: workOrdinal)
        guard let entry = entries[key] else { return nil }

        if entry.anchorSeq == anchorSeq {
            touchKey(key)
            return entry.expanded
        }
        if entry.anchorSeq == 0 && anchorSeq > 0 {
            let promoted = OrbitDisclosureStateEntry(expanded: entry.expanded, anchorSeq: anchorSeq)
            entries[key] = promoted
            touchKey(key)
            return promoted.expanded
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
        guard let entry = entries[key] else { return nil }
        if entry.anchorSeq == anchorSeq || (entry.anchorSeq == 0 && anchorSeq > 0) {
            return entry.expanded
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
        entries[key] = OrbitDisclosureStateEntry(expanded: expanded, anchorSeq: anchorSeq)
        touchKey(key)
        while order.count > maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    /// Migrates saved overrides when a new conversation transitions from `opt_<req>` to `ag_<id>`.
    public mutating func migrateAgent(from fromAgentId: String, to toAgentId: String) {
        guard !fromAgentId.isEmpty, !toAgentId.isEmpty, fromAgentId != toAgentId else { return }
        let prefix = "\(fromAgentId)::"
        let movingKeys = order.filter { $0.hasPrefix(prefix) }
        for oldKey in movingKeys {
            guard let entry = entries.removeValue(forKey: oldKey) else { continue }
            if let oldIdx = order.firstIndex(of: oldKey) {
                order.remove(at: oldIdx)
            }
            let suffix = String(oldKey.dropFirst(prefix.count))
            let nextKey = "\(toAgentId)::\(suffix)"
            if entries[nextKey] == nil {
                entries[nextKey] = entry
                order.append(nextKey)
            }
        }
    }

    public mutating func clear() {
        order.removeAll()
        entries.removeAll()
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

public struct OrbitParsedSystemEnvelope: Equatable, Hashable, Sendable {
    public let kind: String?
    public let sourceAgentId: String?
    public let sourceHostId: String?
    public let sourceTitle: String?
    public let event: String?
    public let messageId: String?
    public let body: String

    public init(
        kind: String?,
        sourceAgentId: String?,
        sourceHostId: String?,
        sourceTitle: String?,
        event: String?,
        messageId: String?,
        body: String
    ) {
        self.kind = kind
        self.sourceAgentId = sourceAgentId
        self.sourceHostId = sourceHostId
        self.sourceTitle = sourceTitle
        self.event = event
        self.messageId = messageId
        self.body = body
    }
}

public struct OrbitDirectAgentMessagePresentation: Equatable, Hashable, Sendable {
    public let cleanText: String
    public let isSystemNoise: Bool
    public let strippedEnvelope: Bool
    public let sourceAgentId: String?
    public let sourceHostId: String?
    public let sourceTitle: String?
    public let event: String?

    public init(
        cleanText: String,
        isSystemNoise: Bool,
        strippedEnvelope: Bool,
        sourceAgentId: String?,
        sourceHostId: String?,
        sourceTitle: String?,
        event: String?
    ) {
        self.cleanText = cleanText
        self.isSystemNoise = isSystemNoise
        self.strippedEnvelope = strippedEnvelope
        self.sourceAgentId = sourceAgentId
        self.sourceHostId = sourceHostId
        self.sourceTitle = sourceTitle
        self.event = event
    }
}

public struct OrbitRunnableShellSnippet: Equatable, Hashable, Sendable {
    public let runnable: Bool
    public let cleanedCommand: String
    public let isMultiline: Bool
    public let isPotentiallyDestructive: Bool
    public let safeToAutoExecute: Bool

    public init(
        runnable: Bool,
        cleanedCommand: String,
        isMultiline: Bool,
        isPotentiallyDestructive: Bool,
        safeToAutoExecute: Bool
    ) {
        self.runnable = runnable
        self.cleanedCommand = cleanedCommand
        self.isMultiline = isMultiline
        self.isPotentiallyDestructive = isPotentiallyDestructive
        self.safeToAutoExecute = safeToAutoExecute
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

    // MARK: - Agent Message Cleaning (`apps/desktop/src/lib/agent-message-clean.ts`)

    private static func unescapeBasicXml(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    static func extractCleanAgentMessageBody(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = normalizeLineEndings(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        var unwrappedOrbitEnvelope = false
        if let regex = StageParityRegexes.fullOrbitSystemEnvelope {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = regex.firstMatch(in: text, options: [], range: range),
               let innerRange = Range(match.range(at: 1), in: text)
            {
                text = unescapeBasicXml(String(text[innerRange])).trimmingCharacters(in: .whitespacesAndNewlines)
                unwrappedOrbitEnvelope = true
            }
        }
        if !unwrappedOrbitEnvelope,
           StageParityRegexes.matches(StageParityRegexes.leadingOrbitSystemOpen, in: text)
        {
            text = StageParityRegexes.replace(StageParityRegexes.leadingOrbitSystemOpenWithSpace, in: text, with: "")
            text = StageParityRegexes.replace(StageParityRegexes.trailingOrbitSystemClose, in: text, with: "")
            text = unescapeBasicXml(text).trimmingCharacters(in: .whitespacesAndNewlines)
            unwrappedOrbitEnvelope = true
        }
        if !unwrappedOrbitEnvelope,
           StageParityRegexes.matches(StageParityRegexes.anyOrbitSystemTag, in: text)
        {
            text = StageParityRegexes.replace(StageParityRegexes.orbitSystemOpenGlobal, in: text, with: "")
            text = StageParityRegexes.replace(StageParityRegexes.orbitSystemCloseGlobal, in: text, with: "")
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Remove structured `<permission-request>...</permission-request>` blocks.
        text = StageParityRegexes.replace(StageParityRegexes.permissionRequestClosed, in: text, with: "")
        text = StageParityRegexes.replace(StageParityRegexes.permissionRequestOpenTail, in: text, with: "")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract `<agent-response>` payload while preserving preceding `Error:` lines.
        if let openRegex = StageParityRegexes.agentResponseOpen {
            let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
            if let openMatch = openRegex.firstMatch(in: text, options: [], range: fullRange),
               let openRange = Range(openMatch.range, in: text)
            {
                let before = String(text[..<openRange.lowerBound])
                let afterOpen = String(text[openRange.upperBound...])
                let responseInner: String
                if let closeRegex = StageParityRegexes.agentResponseClose,
                   let closeMatch = closeRegex.firstMatch(
                       in: afterOpen,
                       options: [],
                       range: NSRange(afterOpen.startIndex..<afterOpen.endIndex, in: afterOpen)
                   ),
                   let closeRange = Range(closeMatch.range, in: afterOpen)
                {
                    responseInner = String(afterOpen[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    responseInner = afterOpen.trimmingCharacters(in: .whitespacesAndNewlines)
                }

                let errorLines = before
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { StageParityRegexes.matches(StageParityRegexes.errorLine, in: $0) }

                var parts: [String] = []
                if !errorLines.isEmpty { parts.append(errorLines.joined(separator: "\n")) }
                if !responseInner.isEmpty { parts.append(responseInner) }
                text = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                text = StageParityRegexes.replace(StageParityRegexes.agentResponseClose, in: text, with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                var cursor = 0
                var strippedHeader = false
                while cursor < lines.count {
                    let trimmed = lines[cursor].trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        cursor += 1
                        continue
                    }
                    if !strippedHeader && StageParityRegexes.matches(StageParityRegexes.agentHeaderLine, in: trimmed) {
                        strippedHeader = true
                        cursor += 1
                        continue
                    }
                    if strippedHeader && StageParityRegexes.matches(StageParityRegexes.hostHeaderLine, in: trimmed) {
                        cursor += 1
                        continue
                    }
                    if strippedHeader && StageParityRegexes.matches(StageParityRegexes.permissionHintLine, in: trimmed) {
                        cursor += 1
                        continue
                    }
                    break
                }
                text = lines.dropFirst(cursor).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !strippedHeader && StageParityRegexes.matches(StageParityRegexes.agentHeaderInlinePrefix, in: text) {
                    text = StageParityRegexes.replace(StageParityRegexes.agentHeaderInlinePrefix, in: text, with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        if StageParityRegexes.matches(StageParityRegexes.truncationFooter, in: text) {
            var withoutFooter = StageParityRegexes.replace(StageParityRegexes.truncationFooter, in: text, with: "")
            while withoutFooter.last?.isWhitespace == true {
                withoutFooter.removeLast()
            }
            if !withoutFooter.isEmpty && !withoutFooter.hasSuffix("...") && !withoutFooter.hasSuffix("…") {
                text = withoutFooter + "…"
            } else {
                text = withoutFooter
            }
        }

        return StageParityRegexes.replace(StageParityRegexes.tripleNewlines, in: text, with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripLeadingOrbitProtocolBlocks(_ raw: String) -> (text: String, stripped: Bool) {
        let protocolTags: [(open: String, close: String)] = [
            ("orbit-context", "</orbit-context>"),
            ("orbit-workspace", "</orbit-workspace>"),
            ("orbit-workspace-delta", "</orbit-workspace-delta>"),
            ("orbit-fleet-state", "</orbit-fleet-state>"),
            ("orbit-fleet-delta", "</orbit-fleet-delta>"),
            ("WORKSPACE_RULES", "</WORKSPACE_RULES>"),
            ("WORKFLOW_INSTRUCTION", "</WORKFLOW_INSTRUCTION>"),
            ("ATTACHED_CONTEXT", "</ATTACHED_CONTEXT>"),
        ]

        var rest = normalizeLineEndings(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        var stripped = false

        while rest.hasPrefix("<") {
            var matched = false
            for (tagName, closeTag) in protocolTags {
                let prefix = "<\(tagName)"
                guard rest.hasPrefix(prefix) else { continue }
                let afterIdx = rest.index(rest.startIndex, offsetBy: prefix.count)
                if afterIdx < rest.endIndex {
                    let afterCh = rest[afterIdx]
                    guard afterCh == ">" || afterCh == " " || afterCh == "\n" || afterCh == "\t" else {
                        continue
                    }
                } else {
                    continue
                }
                if let closeRange = rest.range(of: closeTag) {
                    var tail = rest[closeRange.upperBound...]
                    while let first = tail.first, first.isWhitespace {
                        tail = tail.dropFirst()
                    }
                    rest = String(tail)
                } else {
                    rest = ""
                }
                stripped = true
                matched = true
                break
            }
            if !matched { break }
        }

        if let regex = StageParityRegexes.userRequestWrapper {
            let range = NSRange(rest.startIndex..<rest.endIndex, in: rest)
            if let match = regex.firstMatch(in: rest, options: [], range: range),
               let innerRange = Range(match.range(at: 1), in: rest)
            {
                rest = String(rest[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
            }
        }

        return (rest.trimmingCharacters(in: .whitespacesAndNewlines), stripped)
    }

    static func parseOrbitSystemEnvelope(_ raw: String) -> OrbitParsedSystemEnvelope? {
        guard !raw.isEmpty else { return nil }
        let afterLeading = stripLeadingOrbitProtocolBlocks(raw).text
        guard let openRegex = StageParityRegexes.orbitSystemEnvelopeOpen else { return nil }
        let fullRange = NSRange(afterLeading.startIndex..<afterLeading.endIndex, in: afterLeading)
        guard let openMatch = openRegex.firstMatch(in: afterLeading, options: [], range: fullRange),
              let openRange = Range(openMatch.range, in: afterLeading)
        else {
            return nil
        }

        var attrs: [String: String] = [:]
        if openMatch.range(at: 1).location != NSNotFound,
           let attrRange = Range(openMatch.range(at: 1), in: afterLeading),
           let attrRegex = StageParityRegexes.xmlAttr
        {
            let attrText = String(afterLeading[attrRange])
            let matches = attrRegex.matches(
                in: attrText,
                options: [],
                range: NSRange(attrText.startIndex..<attrText.endIndex, in: attrText)
            )
            for m in matches {
                if let kRange = Range(m.range(at: 1), in: attrText),
                   let vRange = Range(m.range(at: 2), in: attrText)
                {
                    attrs[String(attrText[kRange])] = unescapeBasicXml(String(attrText[vRange]))
                }
            }
        }

        var inner = String(afterLeading[openRange.upperBound...])
        inner = StageParityRegexes.replace(StageParityRegexes.trailingOrbitSystemClose, in: inner, with: "")
        let unescaped = unescapeBasicXml(inner).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = stripLeadingOrbitProtocolBlocks(unescaped).text

        func nonEmpty(_ key: String) -> String? {
            guard let v = attrs[key], !v.isEmpty else { return nil }
            return v
        }

        return OrbitParsedSystemEnvelope(
            kind: attrs["kind"],
            sourceAgentId: nonEmpty("source-agent-id"),
            sourceHostId: nonEmpty("source-host-id"),
            sourceTitle: nonEmpty("source-agent-title"),
            event: nonEmpty("event"),
            messageId: nonEmpty("message-id"),
            body: cleanBody
        )
    }

    static func extractDirectAgentMessagePresentation(
        _ raw: String,
        sourceAgentId baseSourceAgentId: String? = nil,
        sourceHostId baseSourceHostId: String? = nil,
        sourceTitle baseSourceTitle: String? = nil,
        event baseEvent: String? = nil
    ) -> OrbitDirectAgentMessagePresentation {
        let systemNoiseEvents: Set<String> = [
            "finished", "completed", "canceled", "cancelled",
            "stopped", "heartbeat", "finish_notification",
        ]

        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return OrbitDirectAgentMessagePresentation(
                cleanText: "",
                isSystemNoise: true,
                strippedEnvelope: false,
                sourceAgentId: baseSourceAgentId,
                sourceHostId: baseSourceHostId,
                sourceTitle: baseSourceTitle,
                event: baseEvent
            )
        }

        let envelope = parseOrbitSystemEnvelope(raw)
        let sourceAgentId = (baseSourceAgentId?.isEmpty == false ? baseSourceAgentId : nil) ?? envelope?.sourceAgentId
        let sourceHostId = (baseSourceHostId?.isEmpty == false ? baseSourceHostId : nil) ?? envelope?.sourceHostId
        let sourceTitle = (baseSourceTitle?.isEmpty == false ? baseSourceTitle : nil) ?? envelope?.sourceTitle
        let event = (baseEvent?.isEmpty == false ? baseEvent : nil) ?? envelope?.event

        let normEvent = event?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if envelope?.kind == "agent-notification"
            || envelope?.kind == "heartbeat"
            || systemNoiseEvents.contains(normEvent)
        {
            return OrbitDirectAgentMessagePresentation(
                cleanText: "",
                isSystemNoise: true,
                strippedEnvelope: true,
                sourceAgentId: sourceAgentId,
                sourceHostId: sourceHostId,
                sourceTitle: sourceTitle,
                event: event
            )
        }

        var cleanText: String
        var strippedEnvelope: Bool
        if let envelope {
            cleanText = envelope.body
            strippedEnvelope = true
        } else {
            let stripped = stripLeadingOrbitProtocolBlocks(raw)
            cleanText = stripped.text
            strippedEnvelope = stripped.stripped
        }

        if StageParityRegexes.matches(StageParityRegexes.permissionRequestTagStart, in: cleanText) {
            cleanText = StageParityRegexes.replace(StageParityRegexes.permissionRequestClosed, in: cleanText, with: "")
            cleanText = StageParityRegexes.replace(StageParityRegexes.permissionRequestOpenTail, in: cleanText, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            strippedEnvelope = true
        }

        if cleanText.isEmpty {
            return OrbitDirectAgentMessagePresentation(
                cleanText: "",
                isSystemNoise: true,
                strippedEnvelope: strippedEnvelope,
                sourceAgentId: sourceAgentId,
                sourceHostId: sourceHostId,
                sourceTitle: sourceTitle,
                event: event
            )
        }

        return OrbitDirectAgentMessagePresentation(
            cleanText: cleanText,
            isSystemNoise: false,
            strippedEnvelope: strippedEnvelope,
            sourceAgentId: sourceAgentId,
            sourceHostId: sourceHostId,
            sourceTitle: sourceTitle,
            event: event
        )
    }

    static func formatCleanAgentMessagePreview(_ cleanBody: String) -> String {
        guard !cleanBody.isEmpty else { return "" }
        let lines = cleanBody.split(separator: "\n", omittingEmptySubsequences: false)
        guard let firstMeaningful = lines
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty && !StageParityRegexes.matches(StageParityRegexes.horizontalRuleLine, in: $0) })
        else {
            return ""
        }

        var text = firstMeaningful
        text = StageParityRegexes.replace(StageParityRegexes.mdHeadingPrefix, in: text, with: "")
        text = StageParityRegexes.replace(StageParityRegexes.mdBulletPrefix, in: text, with: "")
        text = StageParityRegexes.replace(StageParityRegexes.mdNumberPrefix, in: text, with: "")
        text = StageParityRegexes.replace(StageParityRegexes.mdBold, in: text, with: "$1")
        text = StageParityRegexes.replace(StageParityRegexes.mdInlineCode, in: text, with: "$1")
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: - Runnable Shell Snippet Classifier (`apps/desktop/src/lib/markdown-helpers.ts`)

    static let runnableShellLanguages: Set<String> = [
        "sh", "bash", "zsh", "shell", "fish", "powershell", "pwsh", "cmd",
    ]

    static func classifyRunnableShellSnippet(
        language: String,
        rawCode: String
    ) -> OrbitRunnableShellSnippet {
        let trimmedLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedDot = trimmedLang.hasPrefix(".") ? String(trimmedLang.dropFirst()) : trimmedLang
        let normLang = strippedDot.split(whereSeparator: { $0.isWhitespace || $0 == "," }).first.map(String.init) ?? ""
        guard runnableShellLanguages.contains(normLang) else {
            return OrbitRunnableShellSnippet(
                runnable: false,
                cleanedCommand: "",
                isMultiline: false,
                isPotentiallyDestructive: false,
                safeToAutoExecute: false
            )
        }

        let normalized = rawCode
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")

        var lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { sub -> String in
                var s = String(sub)
                while let last = s.last, last == " " || last == "\t" {
                    s.removeLast()
                }
                return s
            }
        while let first = lines.first, first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.removeLast()
        }
        guard !lines.isEmpty else {
            return OrbitRunnableShellSnippet(
                runnable: false,
                cleanedCommand: "",
                isMultiline: false,
                isPotentiallyDestructive: false,
                safeToAutoExecute: false
            )
        }

        if lines.count == 1 {
            lines[0] = StageParityRegexes.replace(StageParityRegexes.shellPromptPrefix, in: lines[0], with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let cleanedCommand = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedCommand.isEmpty || cleanedCommand.hasPrefix("#") {
            return OrbitRunnableShellSnippet(
                runnable: false,
                cleanedCommand: "",
                isMultiline: false,
                isPotentiallyDestructive: false,
                safeToAutoExecute: false
            )
        }

        let isMultiline = cleanedCommand.contains("\n")
        let isDestructive = StageParityRegexes.matches(StageParityRegexes.destructiveShell, in: cleanedCommand)
        let hasControlCharsInCleaned = cleanedCommand.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v <= 0x1F || (v >= 0x7F && v <= 0x9F) || v == 0x2028 || v == 0x2029
        }
        let hasUnsafeControlInRaw: Bool = {
            let scalars = Array(rawCode.unicodeScalars)
            for idx in 0..<scalars.count {
                let v = scalars[idx].value
                if v == 0x0D { // bare CR not followed by LF
                    if idx + 1 >= scalars.count || scalars[idx + 1].value != 0x0A {
                        return true
                    }
                } else if (v <= 0x09) || v == 0x0B || v == 0x0C || (v >= 0x0E && v <= 0x1F)
                    || (v >= 0x7F && v <= 0x9F) || v == 0x2028 || v == 0x2029
                {
                    return true
                }
            }
            return false
        }()

        let safeToAutoExecute = !hasControlCharsInCleaned && !isDestructive && !hasUnsafeControlInRaw
        return OrbitRunnableShellSnippet(
            runnable: true,
            cleanedCommand: cleanedCommand,
            isMultiline: isMultiline,
            isPotentiallyDestructive: isDestructive,
            safeToAutoExecute: safeToAutoExecute
        )
    }
}

private enum StageParityRegexes {
    static let compactionTokenMeta = try? NSRegularExpression(
        pattern: #"^(.*?)\s*\(from\s+([^)]+)\)\s*$"#,
        options: [.caseInsensitive]
    )
    static let accountSwitchReloaded = try? NSRegularExpression(
        pattern: #"^reloaded\s+(.+?)\s+credentials\s*[·•]\s*(.+)$"#,
        options: [.caseInsensitive]
    )
    static let accountSwitchProvider = try? NSRegularExpression(
        pattern: #"^switched to\s+(.+?)\s*[·•]\s*(.+)$"#,
        options: [.caseInsensitive]
    )
    static let accountSwitchContinue = try? NSRegularExpression(
        pattern: #"^switched to\s+(.+?)\s+to continue this conversation$"#,
        options: [.caseInsensitive]
    )
    static let fullOrbitSystemEnvelope = try? NSRegularExpression(
        pattern: #"^<orbit-system\b[^>]*>\s*\n?([\s\S]*?)\n?\s*</orbit-system>$"#,
        options: [.caseInsensitive]
    )
    static let leadingOrbitSystemOpen = try? NSRegularExpression(
        pattern: #"^<orbit-system\b"#,
        options: [.caseInsensitive]
    )
    static let leadingOrbitSystemOpenWithSpace = try? NSRegularExpression(
        pattern: #"^<orbit-system\b[^>]*>\s*"#,
        options: [.caseInsensitive]
    )
    static let trailingOrbitSystemClose = try? NSRegularExpression(
        pattern: #"\s*</orbit-system>\s*$"#,
        options: [.caseInsensitive]
    )
    static let anyOrbitSystemTag = try? NSRegularExpression(
        pattern: #"</?orbit-system\b"#,
        options: [.caseInsensitive]
    )
    static let orbitSystemOpenGlobal = try? NSRegularExpression(
        pattern: #"<orbit-system\b[^>]*>"#,
        options: [.caseInsensitive]
    )
    static let orbitSystemCloseGlobal = try? NSRegularExpression(
        pattern: #"</orbit-system>"#,
        options: [.caseInsensitive]
    )
    static let permissionRequestClosed = try? NSRegularExpression(
        pattern: #"<permission-request\b[^>]*>[\s\S]*?</permission-request>"#,
        options: [.caseInsensitive]
    )
    static let permissionRequestOpenTail = try? NSRegularExpression(
        pattern: #"<permission-request\b[^>]*>[\s\S]*$"#,
        options: [.caseInsensitive]
    )
    static let permissionRequestTagStart = try? NSRegularExpression(
        pattern: #"<permission-request\b"#,
        options: [.caseInsensitive]
    )
    static let agentResponseOpen = try? NSRegularExpression(
        pattern: #"<agent-response\b[^>]*>"#,
        options: [.caseInsensitive]
    )
    static let agentResponseClose = try? NSRegularExpression(
        pattern: #"</agent-response>"#,
        options: [.caseInsensitive]
    )
    static let errorLine = try? NSRegularExpression(pattern: #"^Error:\s+\S"#, options: [.caseInsensitive])
    static let agentHeaderLine = try? NSRegularExpression(
        pattern: #"^Agent\s+\S+(?:\s+\(.*\))?\s+(?:finished|completed|failed|canceled|cancelled|stopped|errored|exited|needs\s+permission)\.?\s*$"#,
        options: [.caseInsensitive]
    )
    static let agentHeaderInlinePrefix = try? NSRegularExpression(
        pattern: #"^Agent\s+\S+(?:\s+\(.*?\))?\s+(?:finished|completed|failed|canceled|cancelled|stopped|errored|exited|needs\s+permission)\.\s*"#,
        options: [.caseInsensitive]
    )
    static let hostHeaderLine = try? NSRegularExpression(pattern: #"^Host:\s+\S+$"#, options: [.caseInsensitive])
    static let permissionHintLine = try? NSRegularExpression(
        pattern: #"^Respond\s+with\s+`?respond_to_permission`?.*$"#,
        options: [.caseInsensitive]
    )
    static let truncationFooter = try? NSRegularExpression(
        pattern: #"\n?\[truncated\s+\d+\s+chars;\s*use\s+get_agent_activity[^\]]*\]\s*$"#,
        options: [.caseInsensitive]
    )
    static let tripleNewlines = try? NSRegularExpression(pattern: #"\n{3,}"#)
    static let userRequestWrapper = try? NSRegularExpression(pattern: #"^<USER_REQUEST>\s*([\s\S]*?)\s*</USER_REQUEST>$"#)
    static let orbitSystemEnvelopeOpen = try? NSRegularExpression(
        pattern: #"^<orbit-system(?:\s+([^>]*))?>"#,
        options: [.caseInsensitive]
    )
    static let xmlAttr = try? NSRegularExpression(pattern: #"([a-zA-Z0-9_-]+)\s*=\s*"([^"]*)""#)
    static let horizontalRuleLine = try? NSRegularExpression(pattern: #"^[-*_]{3,}$"#)
    static let mdHeadingPrefix = try? NSRegularExpression(pattern: #"^#{1,6}\s+"#)
    static let mdBulletPrefix = try? NSRegularExpression(pattern: #"^[-*+]\s+"#)
    static let mdNumberPrefix = try? NSRegularExpression(pattern: #"^\d+\.\s+"#)
    static let mdBold = try? NSRegularExpression(pattern: #"\*\*([^*]+)\*\*"#)
    static let mdInlineCode = try? NSRegularExpression(pattern: #"`([^`]+)`"#)
    static let shellPromptPrefix = try? NSRegularExpression(pattern: #"^\s*(?:\$|%)\s+(?=\S)"#)
    static let destructiveShell = try? NSRegularExpression(
        pattern: #"(?:^|[;&|]\s*)(?:sudo\s+|rm\s+-[a-zA-Z]*[rf]|mkfs\b|dd\s+if=|shutdown\b|reboot\b|halt\b|poweroff\b|chmod\s+-R\s+777\b|chown\s+-R\b|git\s+reset\s+--hard\b|git\s+clean\s+-[a-zA-Z]*f|git\s+push\s+(?:--force|-f)\b|:\(\)\s*\{)|>\s*/dev/(?:sd|nvme|disk|hd)"#,
        options: [.caseInsensitive]
    )

    static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex, !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    static func replace(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex, !text.isEmpty else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

// MARK: - CommonMark-Aware Inline Artifact Directives (`inline-artifact-directives.ts`)

public struct OrbitParsedInlineArtifactDirective: Equatable, Hashable, Sendable {
    public let id: String?
    public let title: String?
    public let resourceUri: String?
    /// UTF-16 offset into the source message text.
    public let index: Int

    public init(id: String?, title: String?, resourceUri: String?, index: Int) {
        self.id = id
        self.title = title
        self.resourceUri = resourceUri
        self.index = index
    }
}

public enum OrbitInlineArtifactDirectives {
    private static func splitPreservingNewlines(_ text: String) -> [String] {
        var lines: [String] = []
        var start = text.startIndex
        var i = start
        while i < text.endIndex {
            let ch = text[i]
            if ch == "\n" || ch == "\r\n" || ch == "\r" {
                let next = text.index(after: i)
                lines.append(String(text[start..<next]))
                start = next
                i = next
            } else {
                i = text.index(after: i)
            }
        }
        if start < text.endIndex {
            lines.append(String(text[start..<text.endIndex]))
        }
        return lines
    }

    private static func stripMarkdownCodeRegions(_ text: String) -> String {
        let lines = splitPreservingNewlines(text)
        var kept: [String] = []
        kept.reserveCapacity(lines.count)
        var fenceChar: Character?
        var fenceLen = 0

        for line in lines {
            var trimmed = line[...]
            while let first = trimmed.first, first == " " || first == "\t" {
                trimmed = trimmed.dropFirst()
            }
            if let activeFence = fenceChar {
                var run = 0
                var idx = trimmed.startIndex
                while idx < trimmed.endIndex && trimmed[idx] == activeFence {
                    run += 1
                    idx = trimmed.index(after: idx)
                }
                if run >= fenceLen && trimmed[idx...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    fenceChar = nil
                    fenceLen = 0
                }
                kept.append(String(repeating: " ", count: line.utf16.count))
                continue
            }
            if let ch = trimmed.first, ch == "`" || ch == "~" {
                var run = 0
                var idx = trimmed.startIndex
                while idx < trimmed.endIndex && trimmed[idx] == ch {
                    run += 1
                    idx = trimmed.index(after: idx)
                }
                let info = trimmed[idx...]
                if run >= 3 && !(ch == "`" && info.contains("`")) {
                    fenceChar = ch
                    fenceLen = run
                    kept.append(String(repeating: " ", count: line.utf16.count))
                    continue
                }
            }
            kept.append(line)
        }

        let withoutFences = kept.joined()
        let units = Array(withoutFences.utf16)
        var outUnits: [UInt16] = []
        outUnits.reserveCapacity(units.count)
        var i = 0
        while i < units.count {
            if units[i] != 96 /* ` */ {
                outUnits.append(units[i])
                i += 1
                continue
            }
            let openStart = i
            while i < units.count && units[i] == 96 { i += 1 }
            let tickLen = i - openStart
            var scan = i
            var closeEnd = -1
            while scan < units.count {
                if units[scan] == 96 {
                    let runStart = scan
                    while scan < units.count && units[scan] == 96 { scan += 1 }
                    if scan - runStart == tickLen {
                        closeEnd = scan
                        break
                    }
                } else {
                    scan += 1
                }
            }
            if closeEnd != -1 {
                for _ in openStart..<closeEnd {
                    outUnits.append(32)
                }
                i = closeEnd
            } else {
                for k in openStart..<i {
                    outUnits.append(units[k])
                }
            }
        }
        return String(decoding: outUnits, as: UTF16.self)
    }

    private static func findQuotedTagEnd(in units: [UInt16], start: Int, maxLen: Int = 4096) -> Int? {
        var quote: UInt16?
        let end = min(units.count, start + maxLen)
        var i = start
        while i < end {
            let ch = units[i]
            if let activeQuote = quote {
                if ch == activeQuote { quote = nil }
            } else if ch == 34 /* " */ || ch == 39 /* ' */ {
                quote = ch
            } else if ch == 62 /* > */ {
                return i
            }
            i += 1
        }
        return nil
    }

    private static func isAsciiSpace(_ unit: UInt16) -> Bool {
        unit == 32 || unit == 9 || unit == 10 || unit == 13 || unit == 11 || unit == 12
    }

    private static func parseDirectiveAttributes(_ rawAttrs: String) -> [String: String] {
        let units = Array(rawAttrs.utf16)
        let n = units.count
        var attrs: [String: String] = [:]
        var i = 0

        func slice(_ s: Int, _ e: Int) -> String {
            String(decoding: units[s..<e], as: UTF16.self)
        }

        while i < n {
            while i < n && isAsciiSpace(units[i]) { i += 1 }
            if i >= n { break }
            let keyStart = i
            while i < n && !isAsciiSpace(units[i]) && units[i] != 61 /* = */ && units[i] != 47 /* / */ {
                i += 1
            }
            let key = slice(keyStart, i).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key.isEmpty {
                i += 1
                continue
            }
            while i < n && isAsciiSpace(units[i]) { i += 1 }
            if i >= n || units[i] != 61 /* = */ {
                attrs[key] = "true"
                continue
            }
            i += 1
            while i < n && isAsciiSpace(units[i]) { i += 1 }
            if i >= n { break }
            let val: String
            if units[i] == 34 /* " */ || units[i] == 39 /* ' */ {
                let q = units[i]
                i += 1
                let valStart = i
                while i < n && units[i] != q { i += 1 }
                val = slice(valStart, i)
                if i < n { i += 1 }
            } else {
                let valStart = i
                while i < n && !isAsciiSpace(units[i]) { i += 1 }
                val = slice(valStart, i)
            }
            attrs[key] = val
        }
        return attrs
    }

    private static func indexOfUnits(_ needle: [UInt16], in haystack: [UInt16], from start: Int) -> Int? {
        guard !needle.isEmpty, start >= 0, start + needle.count <= haystack.count else { return nil }
        let limit = haystack.count - needle.count
        for i in start...limit {
            var matched = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched { return i }
        }
        return nil
    }

    /// Zero-allocation ASCII case-insensitive substring probe so 30Hz streaming prose skips
    /// allocating a full lowercased copy of a 50KB message on every tick.
    private static func containsAsciiCaseInsensitive(_ haystack: String, needleAsciiLower: [UInt8]) -> Bool {
        let utf8 = haystack.utf8
        let n = needleAsciiLower.count
        guard n > 0, utf8.count >= n else { return false }
        let firstNeedle = needleAsciiLower[0]
        var start = utf8.startIndex
        var remaining = utf8.count
        while remaining >= n {
            var b = utf8[start]
            if b >= 65 && b <= 90 { b &+= 32 }
            if b == firstNeedle {
                var idx = utf8.index(after: start)
                var j = 1
                var matched = true
                while j < n {
                    var cb = utf8[idx]
                    if cb >= 65 && cb <= 90 { cb &+= 32 }
                    if cb != needleAsciiLower[j] {
                        matched = false
                        break
                    }
                    idx = utf8.index(after: idx)
                    j += 1
                }
                if matched { return true }
            }
            start = utf8.index(after: start)
            remaining -= 1
        }
        return false
    }

    private static let orbitArtifactTagBytes: [UInt8] = Array("<orbit-artifact".utf8)
    private static let agentEmbedTagBytes: [UInt8] = Array("<agent-embed".utf8)

    /// Extracts `<orbit-artifact>` / `<agent-embed>` directives ignoring fenced & inline code blocks.
    public static func extract(from text: String) -> [OrbitParsedInlineArtifactDirective] {
        guard containsAsciiCaseInsensitive(text, needleAsciiLower: orbitArtifactTagBytes)
            || containsAsciiCaseInsensitive(text, needleAsciiLower: agentEmbedTagBytes) else {
            return []
        }

        let scrubbed = stripMarkdownCodeRegions(text)
        let scrubbedUnits = Array(scrubbed.utf16)
        let lowerUnits = scrubbedUnits.map { u -> UInt16 in
            (u >= 65 && u <= 90) ? (u + 32) : u
        }

        let tagNeedles: [(name: String, units: [UInt16])] = [
            ("orbit-artifact", Array("<orbit-artifact".utf16)),
            ("agent-embed", Array("<agent-embed".utf16)),
        ]

        var out: [OrbitParsedInlineArtifactDirective] = []
        var cursor = 0

        while cursor < lowerUnits.count && out.count < 16 {
            var bestIdx = -1
            var bestTagLen = 0
            for (_, needle) in tagNeedles {
                var from = cursor
                while let idx = indexOfUnits(needle, in: lowerUnits, from: from) {
                    let afterPos = idx + needle.count
                    let boundaryOk: Bool
                    if afterPos >= lowerUnits.count {
                        boundaryOk = true
                    } else {
                        let after = lowerUnits[afterPos]
                        boundaryOk = isAsciiSpace(after) || after == 62 /* > */ || after == 47 /* / */
                    }
                    if boundaryOk {
                        if bestIdx == -1 || idx < bestIdx {
                            bestIdx = idx
                            bestTagLen = needle.count
                        }
                        break
                    }
                    from = afterPos
                }
            }
            if bestIdx == -1 { break }

            let attrStart = bestIdx + bestTagLen
            guard let tagEnd = findQuotedTagEnd(in: scrubbedUnits, start: attrStart) else {
                cursor = attrStart
                continue
            }

            let rawAttrs = String(decoding: scrubbedUnits[attrStart..<tagEnd], as: UTF16.self)
            let attrs = parseDirectiveAttributes(rawAttrs)

            func pick(_ keys: String...) -> String? {
                for key in keys {
                    if let val = attrs[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                        return val
                    }
                }
                return nil
            }

            out.append(
                OrbitParsedInlineArtifactDirective(
                    id: pick("id", "artifact_id"),
                    title: pick("title", "name"),
                    resourceUri: pick("resource_uri", "resourceuri", "uri", "src"),
                    index: bestIdx
                )
            )
            cursor = tagEnd + 1
        }
        return out
    }
}

// MARK: - Link Target Parser & Suffix Resolution (`apps/desktop/src/lib/file-links.ts`)

public enum OrbitParsedLinkTarget: Equatable, Hashable, Sendable {
    case anchor(fragment: String)
    case external(url: String)
    case browser(url: String)
    case file(rawPath: String, startLine: Int?, endLine: Int?, column: Int?)
}

public enum OrbitLinkTargetParser {
    private static let disallowedSchemes: Set<String> = [
        "javascript:", "data:", "vbscript:", "blob:", "about:",
    ]
    private static let editorFileSchemes: Set<String> = [
        "vscode:", "vscode-insiders:", "zed:", "cursor:",
    ]
    private static let lineHashRegex = try? NSRegularExpression(
        pattern: #"^L?(\d+)(?:[C:](\d+))?(?:\s*[-–—]\s*L?(\d+)(?:[C:](\d+))?)?$"#,
        options: [.caseInsensitive]
    )
    private static let rangeColonRegex = try? NSRegularExpression(
        pattern: #"^(.*?):L?(\d+)(?::(\d+))?\s*[-–—]\s*L?(\d+)(?::(\d+))?$"#,
        options: [.caseInsensitive]
    )
    private static let lineColRegex = try? NSRegularExpression(
        pattern: #"^(.*?):L?(\d+):(\d+)$"#,
        options: [.caseInsensitive]
    )
    private static let singleLineRegex = try? NSRegularExpression(
        pattern: #"^(.*?):L?(\d+)$"#,
        options: [.caseInsensitive]
    )
    private static let schemeRegex = try? NSRegularExpression(
        pattern: #"^([a-zA-Z][a-zA-Z0-9+.-]*):"#
    )

    private static func safeDecodePercent(_ value: String) -> String {
        guard value.contains("%") else { return value }
        return value.removingPercentEncoding ?? value
    }

    private static func parsePositiveInt(_ raw: String?) -> Int? {
        guard let raw, let n = Int(raw), n > 0 else { return nil }
        return n
    }

    public static func normalizeLineRange(
        startLine: Int?,
        endLine: Int?
    ) -> (startLine: Int?, endLine: Int?) {
        let start = (startLine ?? 0) > 0 ? startLine : nil
        let end = (endLine ?? 0) > 0 ? endLine : nil
        guard let s = start else {
            return end != nil ? (end, nil) : (nil, nil)
        }
        guard let e = end, e != s else {
            return (s, nil)
        }
        return e > s ? (s, e) : (e, s)
    }

    public static func formatLineRangeLabel(startLine: Int?, endLine: Int?) -> String? {
        let range = normalizeLineRange(startLine: startLine, endLine: endLine)
        guard let start = range.startLine else { return nil }
        if let end = range.endLine, end > start {
            return "L\(start)–\(end)"
        }
        return "L\(start)"
    }

    private static func parseLineHash(_ rawHash: String) -> (startLine: Int?, endLine: Int?, column: Int?)? {
        let hash = rawHash.hasPrefix("#") ? String(rawHash.dropFirst()) : rawHash
        let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let regex = lineHashRegex else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, options: [], range: range),
              let startRange = Range(match.range(at: 1), in: trimmed),
              let start = parsePositiveInt(String(trimmed[startRange]))
        else {
            return nil
        }
        let col: Int? = match.range(at: 2).location != NSNotFound
            ? Range(match.range(at: 2), in: trimmed).flatMap { parsePositiveInt(String(trimmed[$0])) }
            : nil
        let end: Int? = match.range(at: 3).location != NSNotFound
            ? Range(match.range(at: 3), in: trimmed).flatMap { parsePositiveInt(String(trimmed[$0])) }
            : nil
        let norm = normalizeLineRange(startLine: start, endLine: end)
        return (norm.startLine, norm.endLine, col)
    }

    private static func stripPathLineSuffix(
        _ rawPath: String
    ) -> (path: String, startLine: Int?, endLine: Int?, column: Int?) {
        if let hashIdx = rawPath.firstIndex(of: "#"), hashIdx > rawPath.startIndex {
            let base = String(rawPath[..<hashIdx])
            let fragment = String(rawPath[rawPath.index(after: hashIdx)...])
            let hashRange = parseLineHash(fragment)
            let stripped = stripPathLineSuffix(base)
            if let hashRange {
                return (stripped.path, hashRange.startLine, hashRange.endLine, hashRange.column)
            }
            return stripped
        }

        let nsRange = NSRange(rawPath.startIndex..<rawPath.endIndex, in: rawPath)

        if let regex = rangeColonRegex,
           let match = regex.firstMatch(in: rawPath, options: [], range: nsRange),
           let pathRange = Range(match.range(at: 1), in: rawPath),
           !rawPath[pathRange].isEmpty,
           let startRange = Range(match.range(at: 2), in: rawPath),
           let start = parsePositiveInt(String(rawPath[startRange]))
        {
            let col: Int? = match.range(at: 3).location != NSNotFound
                ? Range(match.range(at: 3), in: rawPath).flatMap { parsePositiveInt(String(rawPath[$0])) }
                : nil
            let end: Int? = match.range(at: 4).location != NSNotFound
                ? Range(match.range(at: 4), in: rawPath).flatMap { parsePositiveInt(String(rawPath[$0])) }
                : nil
            let norm = normalizeLineRange(startLine: start, endLine: end)
            return (String(rawPath[pathRange]), norm.startLine, norm.endLine, col)
        }

        if let regex = lineColRegex,
           let match = regex.firstMatch(in: rawPath, options: [], range: nsRange),
           let pathRange = Range(match.range(at: 1), in: rawPath),
           !rawPath[pathRange].isEmpty,
           let startRange = Range(match.range(at: 2), in: rawPath),
           let colRange = Range(match.range(at: 3), in: rawPath),
           let start = parsePositiveInt(String(rawPath[startRange]))
        {
            let col = parsePositiveInt(String(rawPath[colRange]))
            return (String(rawPath[pathRange]), start, nil, col)
        }

        if let regex = singleLineRegex,
           let match = regex.firstMatch(in: rawPath, options: [], range: nsRange),
           let pathRange = Range(match.range(at: 1), in: rawPath),
           !rawPath[pathRange].isEmpty,
           let startRange = Range(match.range(at: 2), in: rawPath),
           let start = parsePositiveInt(String(rawPath[startRange]))
        {
            return (String(rawPath[pathRange]), start, nil, nil)
        }

        return (rawPath, nil, nil, nil)
    }

    private static func isLocalHostname(_ hostname: String) -> Bool {
        let host = hostname.lowercased()
        return host == "localhost"
            || host == "127.0.0.1"
            || host == "0.0.0.0"
            || host == "::1"
            || host == "[::1]"
            || host.hasSuffix(".localhost")
    }

    private static func hasWindowsDrivePrefix(_ value: String) -> Bool {
        let chars = Array(value)
        guard chars.count >= 3, chars[0].isASCII && chars[0].isLetter, chars[1] == ":" else {
            return false
        }
        return chars[2] == "/" || chars[2] == "\\"
    }

    private static func stripLeadingSlashBeforeWindowsDrive(_ pathname: String) -> String {
        if pathname.hasPrefix("/") {
            let dropped = String(pathname.dropFirst())
            if hasWindowsDrivePrefix(dropped) {
                return dropped
            }
        }
        return pathname
    }

    public static func parse(_ rawHref: String) -> OrbitParsedLinkTarget? {
        var trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(#"\\?\unc\"#) {
            trimmed = "//" + trimmed.dropFirst(8)
        } else if trimmed.hasPrefix(#"\\?\"#) {
            trimmed = String(trimmed.dropFirst(4))
        }
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("#") {
            return .anchor(fragment: String(trimmed.dropFirst()))
        }

        let hasWinDrive = hasWindowsDrivePrefix(trimmed)
        if !hasWinDrive, let regex = schemeRegex {
            let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, options: [], range: nsRange),
               let schemeRange = Range(match.range(at: 1), in: trimmed)
            {
                let scheme = "\(trimmed[schemeRange].lowercased()):"
                if disallowedSchemes.contains(scheme) {
                    return nil
                }
                if scheme == "mailto:" {
                    return .external(url: trimmed)
                }
                if scheme == "http:" || scheme == "https:" {
                    guard let comps = URLComponents(string: trimmed), let host = comps.host, !host.isEmpty else {
                        return nil
                    }
                    return isLocalHostname(host) ? .browser(url: trimmed) : .external(url: trimmed)
                }
                if scheme == "file:" {
                    if let comps = URLComponents(string: trimmed) {
                        let hashInfo = comps.fragment.flatMap { parseLineHash($0) }
                        var pathname = safeDecodePercent(comps.percentEncodedPath)
                        if let host = comps.host, !host.isEmpty, host.lowercased() != "localhost" {
                            pathname = "//\(host)\(pathname)"
                        }
                        pathname = stripLeadingSlashBeforeWindowsDrive(pathname)
                        let stripped = stripPathLineSuffix(pathname)
                        let range = normalizeLineRange(
                            startLine: hashInfo?.startLine ?? stripped.startLine,
                            endLine: hashInfo?.endLine ?? stripped.endLine
                        )
                        guard !stripped.path.isEmpty else { return nil }
                        return .file(
                            rawPath: stripped.path,
                            startLine: range.startLine,
                            endLine: range.endLine,
                            column: hashInfo?.column ?? stripped.column
                        )
                    } else {
                        let withoutPrefix = safeDecodePercent(String(trimmed.dropFirst("file://".count)))
                        let stripped = stripPathLineSuffix(withoutPrefix)
                        guard !stripped.path.isEmpty else { return nil }
                        return .file(
                            rawPath: stripped.path,
                            startLine: stripped.startLine,
                            endLine: stripped.endLine,
                            column: stripped.column
                        )
                    }
                }
                if editorFileSchemes.contains(scheme) {
                    guard let comps = URLComponents(string: trimmed),
                          comps.host?.lowercased() == "file"
                    else {
                        return nil
                    }
                    let hashInfo = comps.fragment.flatMap { parseLineHash($0) }
                    var pathname = safeDecodePercent(comps.percentEncodedPath)
                    if pathname.hasPrefix("//") {
                        pathname = String(pathname.dropFirst())
                    }
                    pathname = stripLeadingSlashBeforeWindowsDrive(pathname)
                    let stripped = stripPathLineSuffix(pathname)
                    let range = normalizeLineRange(
                        startLine: hashInfo?.startLine ?? stripped.startLine,
                        endLine: hashInfo?.endLine ?? stripped.endLine
                    )
                    guard !stripped.path.isEmpty else { return nil }
                    return .file(
                        rawPath: stripped.path,
                        startLine: range.startLine,
                        endLine: range.endLine,
                        column: hashInfo?.column ?? stripped.column
                    )
                }
                if trimmed.contains("://") {
                    return nil
                }
            }
        }

        let stripped = stripPathLineSuffix(trimmed)
        let decodedPath = safeDecodePercent(stripped.path).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decodedPath.isEmpty else { return nil }
        return .file(
            rawPath: decodedPath,
            startLine: stripped.startLine,
            endLine: stripped.endLine,
            column: stripped.column
        )
    }

    private static func slashPath(_ value: String) -> String {
        var s = value.replacingOccurrences(of: "\\", with: "/")
        if s.lowercased().hasPrefix("//?/unc/") {
            s = "//" + s.dropFirst(8)
        } else if s.hasPrefix("//?/") && hasWindowsDrivePrefix(String(s.dropFirst(4))) {
            s = String(s.dropFirst(4))
        }
        return s
    }

    private static func isAbsoluteHostPath(_ value: String) -> Bool {
        let s = slashPath(value)
        return s.hasPrefix("/") || hasWindowsDrivePrefix(s)
    }

    private static func normalizeHostPath(_ value: String) -> String {
        let path = slashPath(value)
        let root: String
        if path.hasPrefix("~/") {
            root = "~/"
        } else if hasWindowsDrivePrefix(path) {
            root = String(path.prefix(3))
        } else if path.hasPrefix("//") {
            let parts = path.dropFirst(2).split(separator: "/", omittingEmptySubsequences: true)
            if parts.count >= 2 {
                root = "//\(parts[0])/\(parts[1])/"
            } else {
                root = "//"
            }
        } else if path.hasPrefix("/") {
            root = "/"
        } else {
            root = ""
        }

        let tail = String(path.dropFirst(min(root.count, path.count)))
        var parts: [String] = []
        for seg in tail.split(separator: "/", omittingEmptySubsequences: true) {
            let s = String(seg)
            if s == "." { continue }
            if s == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if root.isEmpty {
                    parts.append(s)
                }
            } else {
                parts.append(s)
            }
        }
        return root + parts.joined(separator: "/")
    }

    public static func resolvePathAgainstBase(
        linkPath: String,
        baseFilePath: String?
    ) -> (direct: String, fallback: String) {
        let path = slashPath(linkPath.trimmingCharacters(in: .whitespacesAndNewlines))
        let clean = isAbsoluteHostPath(path) ? normalizeHostPath(path) : path
        let base = slashPath(baseFilePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        guard let slashIdx = base.lastIndex(of: "/"),
              !isAbsoluteHostPath(clean),
              !clean.hasPrefix("~/")
        else {
            return (clean, clean)
        }
        let prefix = String(base[...slashIdx])
        let direct = normalizeHostPath(prefix + clean)
        return (direct.isEmpty ? clean : direct, clean)
    }

    public static func normalizeWorkspacePathCandidate(_ rawPath: String, cwd: String? = nil) -> String {
        let path = slashPath(rawPath.trimmingCharacters(in: .whitespacesAndNewlines))
        let clean = isAbsoluteHostPath(path) ? normalizeHostPath(path) : path
        guard !clean.isEmpty else { return clean }
        if clean.hasPrefix("./") {
            return String(clean.dropFirst(2))
        }
        if let cwd, cwd != "~" {
            var cleanCwd = slashPath(cwd.trimmingCharacters(in: .whitespacesAndNewlines))
            while cleanCwd.hasSuffix("/") { cleanCwd.removeLast() }
            if !cleanCwd.isEmpty {
                let caseInsensitive = hasWindowsDrivePrefix(cleanCwd) || cleanCwd.hasPrefix("//")
                let candidateKey = caseInsensitive ? clean.lowercased() : clean
                let prefixKey = (caseInsensitive ? cleanCwd.lowercased() : cleanCwd) + "/"
                if candidateKey.hasPrefix(prefixKey) {
                    return String(clean.dropFirst(cleanCwd.count + 1))
                }
            }
        }
        return clean
    }

    /// Finds a unique workspace file matching `candidate` exactly or by `/<candidate>` suffix.
    public static func resolveUniqueWorkspaceFileSuffix(
        candidate: String,
        workspaceFiles: [String]
    ) -> String? {
        guard !workspaceFiles.isEmpty else { return nil }
        var clean = candidate
        if clean.hasPrefix("./") { clean = String(clean.dropFirst(2)) }
        while clean.hasPrefix("/") { clean.removeFirst() }
        guard !clean.isEmpty else { return nil }

        if workspaceFiles.contains(clean) {
            return clean
        }

        let suffix = "/\(clean)"
        var matched: String?
        for file in workspaceFiles {
            if file == clean || file.hasSuffix(suffix) {
                if let existing = matched, existing != file {
                    return nil // Ambiguous suffix
                }
                matched = file
            }
        }
        return matched
    }
}

// MARK: - Subagent Tree Ordering, Lineages, CJK-Safe Matcher & Plan Notice/Title Helpers

public struct OrbitSubagentLineageStep: Codable, Equatable, Hashable, Sendable {
    public let hostId: String
    public let hostName: String
    public let agentId: String
    public let title: String

    public init(hostId: String, hostName: String, agentId: String, title: String) {
        self.hostId = hostId
        self.hostName = hostName
        self.agentId = agentId
        self.title = title
    }
}

public enum OrbitSubagentStatusKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case awaitingPermission = "awaiting_permission"
    case running
    case failed
    case canceled
    case completed

    public var sortPriority: Int {
        switch self {
        case .awaitingPermission: return 0
        case .running: return 1
        case .failed, .canceled, .completed: return 2
        }
    }

    public var isActive: Bool {
        self == .running || self == .awaitingPermission
    }
}

public struct OrbitSubagentTreeNode: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { key }
    public let key: String
    public let callId: String
    public let title: String
    public let status: OrbitSubagentStatusKind
    public let childHostId: String
    public let childAgentId: String?
    public let parentHostId: String?
    public let parentAgentId: String?
    public let depth: Int
    public let sortOrder: Int64
    public let lineage: [OrbitSubagentLineageStep]

    public init(
        key: String,
        callId: String,
        title: String,
        status: OrbitSubagentStatusKind,
        childHostId: String,
        childAgentId: String? = nil,
        parentHostId: String? = nil,
        parentAgentId: String? = nil,
        depth: Int = 1,
        sortOrder: Int64 = 0,
        lineage: [OrbitSubagentLineageStep] = []
    ) {
        self.key = key
        self.callId = callId
        self.title = title
        self.status = status
        self.childHostId = childHostId
        self.childAgentId = childAgentId
        self.parentHostId = parentHostId
        self.parentAgentId = parentAgentId
        self.depth = max(1, min(OrbitSubagentTreeLogic.maxLineageDepth, depth))
        self.sortOrder = sortOrder
        self.lineage = lineage
    }
}

public struct OrbitSubagentAgentLink: Equatable, Hashable, Sendable {
    public let hostId: String
    public let agentId: String
    public let title: String
    public let parentHostId: String?
    public let parentAgentId: String?

    public init(
        hostId: String,
        agentId: String,
        title: String,
        parentHostId: String? = nil,
        parentAgentId: String? = nil
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.parentHostId = parentHostId
        self.parentAgentId = parentAgentId
    }
}

public enum OrbitSubagentTextSegment: Equatable, Hashable, Sendable {
    case text(String)
    case subagent(text: String, node: OrbitSubagentTreeNode)
}

/// Compiled CJK-safe longest-first subagent name matcher (`subagents.ts:1391-1473`).
/// Precompiles its immutable `NSRegularExpression` once at initialization so inline Markdown span
/// rendering never recompiles ICU regexes on `@MainActor`.
public struct OrbitSubagentNameMatcher: @unchecked Sendable {
    private let byLower: [String: OrbitSubagentTreeNode]
    private let compiledRegex: NSRegularExpression?
    public let signature: Int

    fileprivate init(byLower: [String: OrbitSubagentTreeNode], pattern: String) {
        self.byLower = byLower
        self.compiledRegex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        var hasher = Hasher()
        hasher.combine(pattern)
        hasher.combine(byLower.count)
        self.signature = hasher.finalize()
    }

    public func matchExact(_ raw: String) -> OrbitSubagentTreeNode? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("@") {
            trimmed.removeFirst()
        }
        let lower = trimmed.lowercased()
        guard !lower.isEmpty else { return nil }
        return byLower[lower]
    }

    private static func isAsciiWordUnit(_ unit: UInt16?) -> Bool {
        guard let u = unit else { return false }
        return (u >= 65 && u <= 90)
            || (u >= 97 && u <= 122)
            || (u >= 48 && u <= 57)
            || u == 95 // _
    }

    public func splitText(_ text: String) -> [OrbitSubagentTextSegment] {
        guard !text.isEmpty, let regex = compiledRegex else { return [.text(text)] }
        let fullNsRange = NSRange(location: 0, length: (text as NSString).length)
        let matches = regex.matches(in: text, options: [], range: fullNsRange)
        guard !matches.isEmpty else { return [.text(text)] }

        let units = Array(text.utf16)
        let utf16 = text.utf16
        func sliceUtf16(_ start: Int, _ end: Int) -> String {
            let s = utf16.index(utf16.startIndex, offsetBy: max(0, min(units.count, start)))
            let e = utf16.index(utf16.startIndex, offsetBy: max(0, min(units.count, end)))
            return String(utf16[s..<e]) ?? ""
        }

        var out: [OrbitSubagentTextSegment] = []
        var cursor = 0

        for match in matches {
            let start = match.range.location
            let end = start + match.range.length
            guard start >= cursor, start < end, end <= units.count else { continue }

            let firstUnit = units[start]
            let lastUnit = units[end - 1]
            let prevUnit: UInt16? = start > 0 ? units[start - 1] : nil
            let nextUnit: UInt16? = end < units.count ? units[end] : nil
            let afterNextUnit: UInt16? = end + 1 < units.count ? units[end + 1] : nil

            if Self.isAsciiWordUnit(firstUnit)
                && (Self.isAsciiWordUnit(prevUnit) || prevUnit == 47 || prevUnit == 45 || prevUnit == 46)
            {
                continue
            }
            if Self.isAsciiWordUnit(lastUnit)
                && (Self.isAsciiWordUnit(nextUnit)
                    || nextUnit == 47
                    || nextUnit == 45
                    || (nextUnit == 46 && Self.isAsciiWordUnit(afterNextUnit)))
            {
                continue
            }

            let matchedText = sliceUtf16(start, end)
            guard let node = byLower[matchedText.lowercased()] else { continue }

            if start > cursor {
                out.append(.text(sliceUtf16(cursor, start)))
            }
            out.append(.subagent(text: matchedText, node: node))
            cursor = end
        }

        if out.isEmpty {
            return [.text(text)]
        }
        if cursor < units.count {
            out.append(.text(sliceUtf16(cursor, units.count)))
        }
        return out
    }
}

public enum OrbitSubagentTreeLogic {
    public static let maxLineageDepth = 8

    public static let genericSubagentTitles: Set<String> = [
        "subagent", "agent", "research", "self", "task",
        "worker", "assistant", "default", "helper", "peer",
    ]

    private static let genericPlanTitles: Set<String> = [
        "exitplanmode",
        "exit_plan_mode",
        "plan approval",
        "review implementation plan",
        "approve tool execution",
    ]

    private static let planNoticeRegex = try? NSRegularExpression(pattern: #"^Plan:\n\[[x~ !-]\] "#)

    /// Deterministic depth-8 cycle-safe DFS pre-order tree ordering (`subagents.ts:779-829`).
    public static func orderSubagentTree(_ items: [OrbitSubagentTreeNode]) -> [OrbitSubagentTreeNode] {
        func compareNodes(_ a: OrbitSubagentTreeNode, _ b: OrbitSubagentTreeNode) -> Bool {
            if a.status.sortPriority != b.status.sortPriority {
                return a.status.sortPriority < b.status.sortPriority
            }
            if a.sortOrder != b.sortOrder {
                return a.sortOrder > b.sortOrder
            }
            return a.key < b.key
        }

        let hasNested = items.contains { $0.depth > 1 }
        if !hasNested {
            return items.sorted(by: compareNodes)
        }

        let knownNodeIds = Set(items.compactMap(\.childAgentId))
        var grouped: [String: [OrbitSubagentTreeNode]] = [:]
        var roots: [OrbitSubagentTreeNode] = []

        for item in items {
            if item.depth > 1, let pId = item.parentAgentId, knownNodeIds.contains(pId) {
                grouped[pId, default: []].append(item)
            } else {
                roots.append(item)
            }
        }

        roots.sort(by: compareNodes)
        for key in grouped.keys {
            grouped[key]?.sort(by: compareNodes)
        }

        var ordered: [OrbitSubagentTreeNode] = []
        ordered.reserveCapacity(items.count)
        var emitted = Set<String>()

        func emitSubtree(_ item: OrbitSubagentTreeNode, depth: Int) {
            guard depth <= maxLineageDepth else { return }
            guard emitted.insert(item.key).inserted else { return }
            ordered.append(item)
            if let childId = item.childAgentId, let children = grouped[childId] {
                for child in children {
                    emitSubtree(child, depth: depth + 1)
                }
            }
        }

        for root in roots {
            emitSubtree(root, depth: 1)
        }
        for item in items where !emitted.contains(item.key) {
            ordered.append(item)
        }
        return ordered
    }

    /// Cycle-safe depth-bounded (`<= 8`) ancestor breadcrumb chain (`Root -> ... -> Current`).
    public static func resolveAncestorLineage(
        hostId: String,
        agentId: String,
        agents: [OrbitSubagentAgentLink],
        hostNames: [String: String] = [:]
    ) -> [OrbitSubagentLineageStep] {
        guard !hostId.isEmpty, !agentId.isEmpty else { return [] }

        var byComposite: [String: OrbitSubagentAgentLink] = [:]
        var byAgentId: [String: OrbitSubagentAgentLink] = [:]
        for ag in agents {
            byComposite["\(ag.hostId)::\(ag.agentId)"] = ag
            if byAgentId[ag.agentId] == nil {
                byAgentId[ag.agentId] = ag
            }
        }

        var chain: [OrbitSubagentLineageStep] = []
        var visited = Set<String>()
        var curHostId = hostId
        var curAgentId = agentId

        for _ in 0...maxLineageDepth {
            let key = "\(curHostId)::\(curAgentId)"
            guard visited.insert(key).inserted else { break }
            guard let found = byComposite[key] ?? byAgentId[curAgentId] else { break }

            chain.append(
                OrbitSubagentLineageStep(
                    hostId: found.hostId,
                    hostName: hostNames[found.hostId] ?? found.hostId,
                    agentId: found.agentId,
                    title: found.title.isEmpty ? found.agentId : found.title
                )
            )
            guard let nextParentId = found.parentAgentId, !nextParentId.isEmpty else { break }
            curHostId = (found.parentHostId?.isEmpty == false ? found.parentHostId : nil) ?? found.hostId
            curAgentId = nextParentId
        }

        return chain.reversed()
    }

    public static func buildSubagentNameMatcher(
        subagents: [OrbitSubagentTreeNode]
    ) -> OrbitSubagentNameMatcher? {
        guard !subagents.isEmpty else { return nil }
        var byLower: [String: OrbitSubagentTreeNode] = [:]
        for sa in subagents {
            let trimmed = sa.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3 else { continue }
            let lower = trimmed.lowercased()
            guard !genericSubagentTitles.contains(lower) else { continue }
            if byLower[lower] == nil {
                byLower[lower] = sa
            }
        }
        guard !byLower.isEmpty else { return nil }

        let entries = byLower.keys.sorted { $0.utf16.count > $1.utf16.count }
        let pattern = entries.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return OrbitSubagentNameMatcher(byLower: byLower, pattern: pattern)
    }

    /// Scheme B rule distinguishing delegated prompts from ordinary human prompts (`subagents-track.tsx:429-437`).
    public static func shouldRenderUserPromptAsDelegatedDirective(
        isProviderSubagent: Bool,
        turnIndex: Int,
        hasParentAgent: Bool,
        badgeCount: Int
    ) -> Bool {
        if isProviderSubagent { return true }
        return turnIndex == 0 && hasParentAgent && badgeCount == 0
    }

    /// Matches redundant `Plan:\n[x] ...` notices suppressed when structured plan steps exist.
    public static func isPlanNoticeMessage(_ message: String) -> Bool {
        guard let regex = planNoticeRegex, !message.isEmpty else { return false }
        let range = NSRange(message.startIndex..<message.endIndex, in: message)
        return regex.firstMatch(in: message, options: [], range: range) != nil
    }

    /// Filters out redundant plan notice segments when structured plan steps are active (`stage-turn-card.tsx:80-88`).
    public static func filterPlanNoticeSegments<T>(
        _ segments: [T],
        hasPlanSteps: Bool,
        noticeMessage: (T) -> String?
    ) -> [T] {
        guard hasPlanSteps else { return segments }
        return segments.filter { seg in
            guard let msg = noticeMessage(seg) else { return true }
            return !isPlanNoticeMessage(msg)
        }
    }

    /// Resolves a clean plan review header title, skipping generic ExitPlanMode boilerplate (`plan-review-card-model.ts:95-110`).
    public static func resolvePlanReviewHeaderTitle(
        planTitle: String?,
        title: String?,
        fallbackTitle: String
    ) -> String {
        for raw in [planTitle, title] {
            let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if genericPlanTitles.contains(lower) || lower.hasPrefix("claude wants to use exitplanmode") {
                continue
            }
            return trimmed
        }
        return fallbackTitle
    }
}
