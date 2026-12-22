import Foundation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Stage Turn Indexing, Subagent Presence & Lazy Search Text Cache

extension OrbitStageStore {
    /// O(1) monotonic structural version for `turnKey`, bumped strictly when that turn's content
    /// changes so SwiftUI `.equatable()` skips all historical turns without deep recursive `FfiStageTurn ==`.
    public func turnVersion(for turnKey: String) -> UInt64 {
        indexMaps.turnVersion(for: turnKey)
    }

    /// O(1) index lookup for `turnKey` in `turns`, immune to index shifts across head prepends.
    public func turnIndex(forKey turnKey: String) -> Int? {
        guard let idx = indexMaps.turnIndex(for: turnKey),
              idx >= 0, idx < turns.count,
              turns[idx].key == turnKey else {
            return nil
        }
        return idx
    }

    /// Precomputed O(1) check whether a turn references live subagent wait/peer tools.
    public func turnNeedsLiveSubagents(for turnKey: String) -> Bool {
        indexMaps.subagentBearingTurnKeys.contains(turnKey)
    }

    /// Precomputed O(1) check whether a turn contains an inline `<agent-embed` directive in
    /// any assistant reply, eliminating 30Hz case-insensitive text scans across mounted turns.
    public func turnHasInlineAgentEmbed(for turnKey: String) -> Bool {
        indexMaps.inlineAgentEmbedTurnKeys.contains(turnKey)
    }

    /// Lazily computes and memoizes the flattened searchable text for `turn` on demand
    /// (e.g. when Stage Find `⌘F` is open), avoiding synchronous string concatenation on
    /// `@MainActor` during 32ms streaming `refreshDelta` ticks.
    public func searchText(for turn: FfiStageTurn) -> String {
        if !indexMaps.dirtySearchTurnKeys.contains(turn.key),
           let cached = indexMaps.turnSearchIndexByKey[turn.key] {
            return cached
        }
        let built = Self.buildTurnSearchText(for: turn)
        if !turn.key.isEmpty {
            indexMaps.turnSearchIndexByKey[turn.key] = built
            indexMaps.dirtySearchTurnKeys.remove(turn.key)
        }
        return built
    }

    /// Alias for `searchText(for:)` matching Stage Find query call sites.
    public func turnSearchText(for turn: FfiStageTurn) -> String {
        searchText(for: turn)
    }

    /// Lazily resolves and caches searchable text by `turnKey` in O(1) via `turnIndexByKey`.
    public func turnSearchText(for turnKey: String) -> String {
        if !indexMaps.dirtySearchTurnKeys.contains(turnKey),
           let cached = indexMaps.turnSearchIndexByKey[turnKey] {
            return cached
        }
        if let idx = indexMaps.turnIndex(for: turnKey),
           idx >= 0, idx < turns.count,
           turns[idx].key == turnKey {
            return searchText(for: turns[idx])
        }
        guard let turn = turns.first(where: { $0.key == turnKey }) else {
            return ""
        }
        return searchText(for: turn)
    }

    /// Builds a flattened searchable string across a turn's prompt, replies, thinking blocks,
    /// step summaries, tool parameters/outputs/diffs, notices, compactions, and wakeups.
    public static func buildTurnSearchText(for turn: FfiStageTurn) -> String {
        var chunks: [String] = []
        chunks.reserveCapacity(16)

        func appendChunk(_ raw: String?) {
            guard let raw, !raw.isEmpty else { return }
            chunks.append(raw)
        }

        func appendTimelineItem(_ item: FfiTimelineItem) {
            switch item {
            case let .userPrompt(_, _, text, displayText, _, _, _, _, _):
                let primary = displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : displayText
                appendChunk(OrbitStageParityLogic.stripLeadingOrbitProtocolBlocks(primary).text)
            case let .assistantThinking(_, _, text, _, _):
                appendChunk(text)
            case let .assistantMessage(_, _, text, _, _, _):
                appendChunk(text)
            case let .toolCall(_, _, _, summaryTitle, previewBody, detail, _, _, _):
                appendChunk(summaryTitle)
                appendChunk(previewBody)
                switch detail {
                case let .shell(command, _, _, outputPreview):
                    appendChunk(command)
                    appendChunk(outputPreview)
                case let .fileRead(path, _, _):
                    appendChunk(path)
                case let .fileEdit(path, unifiedDiff):
                    appendChunk(path)
                    appendChunk(unifiedDiff)
                case let .search(query, scope):
                    appendChunk(query)
                    appendChunk(scope)
                case let .subagent(_, role, promptPreview):
                    appendChunk(role)
                    appendChunk(promptPreview)
                case let .generic(toolName, argumentsJson):
                    appendChunk(toolName)
                    appendChunk(argumentsJson)
                }
            case let .notice(_, _, message, retry, _):
                appendChunk(message)
                appendChunk(retry?.summary)
                appendChunk(retry?.detail)
            case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, visibility, cleanText, _, _):
                if visibility != .hidden {
                    appendChunk(cleanText ?? OrbitStageParityLogic.extractCleanAgentMessageBody(text))
                }
            case .permissionRequest, .questionRequest:
                break
            }
        }

        if let prompt = turn.userPrompt {
            appendTimelineItem(prompt)
        }
        if let agentMsg = turn.agentMessage {
            appendTimelineItem(agentMsg)
        }

        let segments: [FfiTurnLiveSegment] = {
            if let display = turn.displaySegments, !display.isEmpty {
                return display
            }
            return turn.liveSegments
        }()

        if !segments.isEmpty {
            for seg in segments {
                switch seg {
                case let .assistantMessage(_, item),
                     let .agentMessage(_, item),
                     let .notice(_, item):
                    appendTimelineItem(item)
                case let .stepGroup(_, _, items, summary, _, _, _, _, _, _, _, _):
                    appendChunk(summary.label)
                    for item in items {
                        appendTimelineItem(item)
                    }
                case let .compaction(_, label),
                     let .wakeup(_, label):
                    appendChunk(label)
                }
            }
        } else {
            for item in turn.foldedSteps {
                appendTimelineItem(item)
            }
            if let reply = turn.terminalReply ?? turn.lastAssistantReply {
                appendTimelineItem(reply)
            }
            for notice in turn.notices {
                appendTimelineItem(notice)
            }
            for compaction in turn.compactions {
                appendChunk(compaction.label)
            }
        }

        return chunks.joined(separator: "\n")
    }

    internal static func computeTurnNeedsLiveSubagents(_ turn: FfiStageTurn) -> Bool {
        func itemNeedsLiveSubagents(_ item: FfiTimelineItem) -> Bool {
            switch item {
            case .agentMessage:
                return true
            case let .toolCall(_, _, _, _, _, detail, stepDescriptor, _, _):
                if stepDescriptor?.iconKind == .subagent { return true }
                switch detail {
                case .subagent:
                    return true
                case let .generic(toolName, argumentsJson):
                    return OrbitStageParityLogic.parseWaitAgentsToolCall(
                        toolName: toolName,
                        argumentsJson: argumentsJson
                    ) != nil || OrbitStageParityLogic.classifyGenericSubagentTool(toolName) != nil
                default:
                    return false
                }
            default:
                return false
            }
        }

        if turn.agentMessage != nil {
            return true
        }
        let segments: [FfiTurnLiveSegment] = {
            if let display = turn.displaySegments, !display.isEmpty {
                return display
            }
            return turn.liveSegments
        }()
        if segments.isEmpty {
            return turn.foldedSteps.contains(where: itemNeedsLiveSubagents)
        }
        for seg in segments {
            switch seg {
            case .agentMessage:
                return true
            case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _):
                if items.contains(where: itemNeedsLiveSubagents) {
                    return true
                }
            default:
                continue
            }
        }
        return false
    }

    internal static func computeTurnHasInlineAgentEmbed(_ turn: FfiStageTurn) -> Bool {
        func itemHasEmbed(_ item: FfiTimelineItem) -> Bool {
            guard case let .assistantMessage(_, _, text, _, _, _) = item else { return false }
            return text.contains("<") && text.range(of: "<agent-embed", options: .caseInsensitive) != nil
        }

        let segments: [FfiTurnLiveSegment] = {
            if let display = turn.displaySegments, !display.isEmpty {
                return display
            }
            return turn.liveSegments
        }()
        if segments.isEmpty {
            if let reply = turn.terminalReply ?? turn.lastAssistantReply {
                return itemHasEmbed(reply)
            }
            return false
        }
        for seg in segments {
            if case let .assistantMessage(_, item) = seg, itemHasEmbed(item) {
                return true
            }
        }
        return false
    }

    internal static func outlineSignature(for turn: FfiStageTurn) -> Int {
        var hasher = Hasher()
        hasher.combine(turn.key)
        hasher.combine(turn.isCompactionCommand)
        hasher.combine(turn.hasError || turn.workSummaryIncludesFailure)
        hasher.combine(!turn.turnDiffs.isEmpty)
        if case let .userPrompt(_, _, text, displayText, _, _, _, _, _)? = turn.userPrompt {
            hasher.combine(displayText.isEmpty ? text.prefix(64) : displayText.prefix(64))
        } else {
            hasher.combine(0)
        }
        return hasher.finalize()
    }
}
