import Foundation

// MARK: - Stage Semantic Icon Mapping & Status Label Localization (Desktop Mirror)

enum OrbitStageLocalization {
    static func trailingActivityLabel(
        rawSegments: [FfiTurnLiveSegment],
        isTurnActive: Bool,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool
    ) -> String? {
        let lastKind: OrbitStageParityLogic.LastLiveSegmentKind = {
            switch rawSegments.last {
            case .none:
                return .none
            case let .assistantMessage(_, item):
                if case let .assistantMessage(_, _, _, isMsgStreaming, _, _) = item {
                    return .assistantMessage(isStreaming: isMsgStreaming)
                }
                return .assistantMessage(isStreaming: false)
            case .agentMessage:
                return .agentMessage
            case .notice:
                return .notice
            case let .wakeup(_, label):
                return .wakeup(label: label)
            case let .compaction(key, label):
                return OrbitStageParityLogic.isLiveCompactionSegment(key: key, label: label)
                    ? .liveCompaction
                    : .compaction
            case .stepGroup:
                return .stepGroup
            }
        }()

        guard let resolution = OrbitStageParityLogic.resolveTrailingActivity(
            isTurnActive: isTurnActive,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            agentStatusLabel: agentStatusLabel,
            lastSegment: lastKind
        ) else {
            return nil
        }

        switch resolution {
        case .working:
            return OrbitL10n.tr("Working…")
        case .thinking:
            return OrbitL10n.tr("Thinking…")
        case let .customStatus(raw):
            return localizeKnownStatusWithEllipsis(raw)
        }
    }

    static func toolIconSemantic(
        descriptor: FfiToolStepDescriptor?,
        detail: FfiToolCallDetail,
        summaryTitle: String
    ) -> OrbitStageParityLogic.StageToolIconSemantic {
        if let iconKind = descriptor?.iconKind {
            switch iconKind {
            case .shell:
                return .shell
            case .fileRead:
                return .fileRead
            case .fileCreate:
                return .fileCreate
            case .fileEdit:
                return .fileEdit
            case .searchText:
                return .searchText
            case .searchFiles:
                return .searchFiles
            case .web:
                return .web
            case .subagent:
                return .subagent
            case .timer:
                return .timer
            case .message:
                return .message
            case .plan:
                return .plan
            case .mcp:
                return .mcp
            case .generic:
                if case let .generic(toolName, argumentsJson) = detail {
                    if OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                        return .timer
                    }
                    if let sub = OrbitStageParityLogic.classifyGenericSubagentTool(toolName) {
                        return sub == .dispatch ? .subagent : .message
                    }
                    if OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                        return .subagent
                    }
                }
                return .generic
            }
        }

        switch detail {
        case .shell:
            return .shell
        case .fileRead:
            return .fileRead
        case let .fileEdit(_, unifiedDiff):
            return OrbitStageParityLogic.isFileCreate(summaryTitle: summaryTitle, unifiedDiff: unifiedDiff)
                ? .fileCreate
                : .fileEdit
        case let .search(query, _):
            switch OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: summaryTitle) {
            case .web: return .web
            case .glob: return .searchFiles
            case .grep: return .searchText
            }
        case .subagent:
            return .subagent
        case let .generic(toolName, argumentsJson):
            if OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                return .timer
            }
            if let sub = OrbitStageParityLogic.classifyGenericSubagentTool(toolName) {
                return sub == .dispatch ? .subagent : .message
            }
            if OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                return .subagent
            }
            return .generic
        }
    }

    static func toolIconSymbol(
        descriptor: FfiToolStepDescriptor?,
        detail: FfiToolCallDetail,
        summaryTitle: String
    ) -> String {
        OrbitStageParityLogic.sfSymbolName(
            for: toolIconSemantic(descriptor: descriptor, detail: detail, summaryTitle: summaryTitle)
        )
    }

    /// Mirrors Desktop `TurnActivityDisclosure`: picks the last running `toolCall`, else the tail `toolCall`,
    /// returning `nil` when thinking/empty so the caller shows pulsing `brain`.
    static func activeLiveToolIconSymbol(in items: [FfiTimelineItem]) -> String? {
        guard !items.isEmpty else { return nil }
        for item in items.reversed() {
            if case let .toolCall(_, _, status, summaryTitle, _, detail, descriptor, _, _) = item,
               (descriptor?.isRunning ?? (status == .running)) {
                return toolIconSymbol(descriptor: descriptor, detail: detail, summaryTitle: summaryTitle)
            }
        }
        if case let .toolCall(_, _, _, summaryTitle, _, detail, descriptor, _, _)? = items.last {
            return toolIconSymbol(descriptor: descriptor, detail: detail, summaryTitle: summaryTitle)
        }
        return nil
    }

    static func formatTimerToolLabel(_ parsed: OrbitStageParityLogic.ParsedTimerToolCall) -> String {
        switch parsed.action {
        case .cancel:
            return OrbitL10n.tr("Canceled timer")
        case .list:
            return OrbitL10n.tr("Listed timers")
        case .create:
            if let cron = parsed.cronExpression {
                return OrbitL10n.fmt("Scheduled (%@)", cron)
            }
            if let seconds = parsed.durationSeconds {
                let ms = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: seconds)
                return OrbitL10n.fmt("Timer (%@)", OrbitFormatters.formatStageDuration(ms))
            }
            return OrbitL10n.tr("Armed timer")
        }
    }

    static func localizeCompactionLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return OrbitL10n.tr("Context compacted")
        }
        if trimmed == "Compacting context…" || trimmed == "Compacting context..." {
            return OrbitL10n.tr("Compacting context…")
        }
        let prefixes: [(String, String)] = [
            ("Context compacted for summary handoff on the next turn", OrbitL10n.tr("Context compacted for next turn")),
            ("Context compacted automatically", OrbitL10n.tr("Context compacted automatically")),
            ("Context compacted for next turn", OrbitL10n.tr("Context compacted for next turn")),
            ("Context compacted", OrbitL10n.tr("Context compacted")),
        ]
        for (enPrefix, localized) in prefixes {
            if trimmed == enPrefix {
                return localized
            }
            if trimmed.hasPrefix(enPrefix) {
                let rest = String(trimmed.dropFirst(enPrefix.count))
                return "\(localized)\(rest)"
            }
        }
        return trimmed
    }

    static func localizeWakeupLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return OrbitL10n.tr("Resumed")
        }
        switch trimmed {
        case "Heartbeat wakeup":
            return OrbitL10n.tr("Heartbeat wakeup")
        case "Resumed from background task":
            return OrbitL10n.tr("Resumed from background task")
        default:
            if trimmed.hasPrefix("Resumed from ") {
                let source = String(trimmed.dropFirst("Resumed from ".count))
                return OrbitL10n.fmt("Resumed from %@", OrbitL10n.tr(source))
            }
            return OrbitL10n.tr(trimmed)
        }
    }

    private static func localizeKnownStatusWithEllipsis(_ raw: String) -> String {
        let hasEllipsis = raw.hasSuffix("…")
        let base = hasEllipsis ? String(raw.dropLast()) : raw
        let localized = localizeWakeupLabel(base)
        return localized.hasSuffix("…") ? localized : "\(localized)…"
    }

    static func localizeKnownLiveFallback(_ raw: String) -> String {
        switch raw {
        case "Working…", "Working...":
            return OrbitL10n.tr("Working…")
        case "Thinking…", "Thinking...":
            return OrbitL10n.tr("Thinking…")
        case "Running a command…":
            return OrbitL10n.tr("Running a command…")
        case "Reading a file…":
            return OrbitL10n.tr("Reading a file…")
        case "Editing a file…":
            return OrbitL10n.tr("Editing a file…")
        case "Creating a file…":
            return OrbitL10n.tr("Creating a file…")
        case "Searching files…":
            return OrbitL10n.tr("Searching files…")
        case "Using a tool…":
            return OrbitL10n.tr("Using a tool…")
        default:
            return raw
        }
    }

    static func localizeKnownSummaryFallback(_ raw: String) -> String {
        switch raw {
        case "Worked":
            return OrbitL10n.tr("Worked")
        case "Completed steps":
            return OrbitL10n.tr("Completed steps")
        case "Thought about it":
            return OrbitL10n.tr("Thought about it")
        case "Thought process":
            return OrbitL10n.tr("Thought process")
        case "Ran a command":
            return OrbitL10n.tr("Ran a command")
        case "Ran commands":
            return OrbitL10n.tr("Ran commands")
        case "Read a file":
            return OrbitL10n.tr("Read a file")
        case "Read files":
            return OrbitL10n.tr("Read files")
        case "Edited a file":
            return OrbitL10n.tr("Edited a file")
        case "Edited files":
            return OrbitL10n.tr("Edited files")
        case "Created a file":
            return OrbitL10n.tr("Created a file")
        case "Created files":
            return OrbitL10n.tr("Created files")
        case "Searched files":
            return OrbitL10n.tr("Searched files")
        case "Searched the web":
            return OrbitL10n.tr("Searched the web")
        case "Looked for files":
            return OrbitL10n.tr("Looked for files")
        case "Ran an agent":
            return OrbitL10n.tr("Ran an agent")
        case "Ran agents":
            return OrbitL10n.tr("Ran agents")
        case "Used a tool":
            return OrbitL10n.tr("Used a tool")
        case "Used tools":
            return OrbitL10n.tr("Used tools")
        case "Used integrations":
            return OrbitL10n.tr("Used integrations")
        case "Checked permissions":
            return OrbitL10n.tr("Checked permissions")
        case "Asked a question":
            return OrbitL10n.tr("Asked a question")
        case "You declined":
            return OrbitL10n.tr("You declined")
        case "Command failed":
            return OrbitL10n.tr("Command failed")
        case "Stopped running the command":
            return OrbitL10n.tr("Stopped running the command")
        default:
            return raw
        }
    }
}
