import Foundation
import OrbitAppleDesign

// MARK: - Tool Step Resolution, Unified Diff Fallback, Activity Wave & In-Stage Find

extension OrbitMacStageLogic {
    public static func formatTimerToolLabel(_ parsed: OrbitRichTimerToolCall) -> String {
        switch parsed.action {
        case .cancel:
            return OrbitL10n.tr("stage.timerCanceled", defaultValue: "Canceled timer")
        case .list:
            return OrbitL10n.tr("stage.timerList", defaultValue: "Listed timers")
        case .create:
            if let cron = parsed.cronExpression, !cron.isEmpty {
                return OrbitL10n.fmtKey("stage.timerScheduled", defaultValue: "Scheduled (%@)", cron)
            }
            if let seconds = parsed.durationSeconds, seconds > 0 {
                let dur = formatCompactDuration(ms: Int64(seconds * 1_000))
                return OrbitL10n.fmtKey("stage.timerDuration", defaultValue: "Timer (%@)", dur)
            }
            return OrbitL10n.tr("stage.timerArmed", defaultValue: "Armed timer")
        }
    }

    public static func resolveToolStep(
        status: FfiToolStatus,
        summaryTitle: String,
        detail: FfiToolCallDetail,
        descriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile],
        cwd: String
    ) -> OrbitStageResolvedToolStep {
        // Fast-path: mirror Tauri's `describeToolStep` (`timeline-coalesce.ts:395`):
        // only consume Rust core's precomputed English `step_descriptor` verbatim in English
        // for non-timer tools. For non-English locales, derive localized verbs/meta 1:1 with Tauri.
        if OrbitL10n.isEnglish, let descriptor, descriptor.iconKind != .timer {
            let target = descriptor.target.isEmpty ? "" : stripWorkspacePrefix(descriptor.target, cwd: cwd)
            let hasDiff = !diffFiles.isEmpty || {
                if case let .fileEdit(_, diff) = detail {
                    return !(diff?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                }
                return false
            }()
            let expandable = descriptor.hasExpandableDetail && {
                if case .fileEdit = detail { return hasDiff }
                return true
            }()
            return OrbitStageResolvedToolStep(
                kind: descriptor.kind,
                iconKind: descriptor.iconKind,
                verb: descriptor.verb,
                target: target,
                secondaryMeta: descriptor.secondaryMeta,
                openPath: descriptor.openPath,
                additions: descriptor.additions,
                deletions: descriptor.deletions,
                exitCode: descriptor.exitCode,
                isRunning: descriptor.isRunning || status == .running,
                isFailed: descriptor.isFailed || status == .failed,
                isDenied: descriptor.isDenied || status == .denied,
                hasExpandableDetail: expandable
            )
        }

        let isRunning = (descriptor?.isRunning ?? false) || status == .running
        let isFailed = (descriptor?.isFailed ?? false) || status == .failed
        let isDenied = (descriptor?.isDenied ?? false) || status == .denied
        let totalAdditions = descriptor?.additions ?? diffFiles.reduce(UInt32(0)) { $0 + $1.additions }
        let totalDeletions = descriptor?.deletions ?? diffFiles.reduce(UInt32(0)) { $0 + $1.deletions }

        switch detail {
        case let .shell(command, _, exitCode, outputPreview):
            let cleanCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
            let verb: String = {
                if isDenied { return OrbitL10n.tr("stage.commandStopped", defaultValue: "Stopped running the command") }
                if isFailed { return OrbitL10n.tr("stage.commandFailed", defaultValue: "Command failed") }
                if isRunning { return OrbitL10n.tr("sidebar.running", defaultValue: "Running") }
                return OrbitL10n.tr("stage.ran", defaultValue: "Ran")
            }()
            return OrbitStageResolvedToolStep(
                kind: .shell,
                iconKind: descriptor?.iconKind ?? .shell,
                verb: verb,
                target: cleanCmd.isEmpty ? OrbitL10n.tr("stage.command", defaultValue: "command") : cleanCmd,
                secondaryMeta: nil,
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: descriptor?.exitCode ?? exitCode,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: !cleanCmd.isEmpty || !(outputPreview?.isEmpty ?? true)
            )
        case let .fileRead(path, startLine, endLine):
            let rel = stripWorkspacePrefix(path, cwd: cwd)
            let rangeMeta: String? = {
                if let startLine, let endLine { return "L\(startLine)–\(endLine)" }
                if let startLine {
                    return OrbitL10n.fmtKey("stage.fromLine", defaultValue: "from L%d", Int(startLine))
                }
                return nil
            }()
            let verb: String = {
                if isDenied { return OrbitL10n.tr("stage.readDeclined", defaultValue: "Declined read") }
                if isFailed { return OrbitL10n.tr("stage.readFailed", defaultValue: "Couldn't read") }
                if isRunning { return OrbitL10n.tr("stage.reading", defaultValue: "Reading") }
                return OrbitL10n.tr("overview.fileActionRead", defaultValue: "Read")
            }()
            return OrbitStageResolvedToolStep(
                kind: .fileRead,
                iconKind: descriptor?.iconKind ?? .fileRead,
                verb: verb,
                target: rel.isEmpty ? OrbitL10n.tr("stage.file", defaultValue: "file") : rel,
                secondaryMeta: rangeMeta,
                openPath: path.isEmpty ? descriptor?.openPath : path,
                additions: totalAdditions,
                deletions: totalDeletions,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: false
            )
        case let .fileEdit(path, unifiedDiff):
            let isCreate = descriptor?.kind == .fileCreate
                || OrbitStageParityLogic.isFileCreate(summaryTitle: summaryTitle, unifiedDiff: unifiedDiff)
            let rel = stripWorkspacePrefix(path, cwd: cwd)
            let hasDiff = !(diffFiles.first?.lines.isEmpty ?? true)
                || !(unifiedDiff?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let verb: String = {
                if isDenied { return OrbitL10n.tr("stage.editDeclined", defaultValue: "Declined edit") }
                if isFailed {
                    return isCreate
                        ? OrbitL10n.tr("stage.createFailed", defaultValue: "Failed to create")
                        : OrbitL10n.tr("stage.editFailed", defaultValue: "Failed to edit")
                }
                if isRunning {
                    return isCreate
                        ? OrbitL10n.tr("stage.creating", defaultValue: "Creating")
                        : OrbitL10n.tr("stage.editing", defaultValue: "Editing")
                }
                return isCreate
                    ? OrbitL10n.tr("overview.fileActionCreated", defaultValue: "Created")
                    : OrbitL10n.tr("overview.fileActionEdited", defaultValue: "Edited")
            }()
            return OrbitStageResolvedToolStep(
                kind: isCreate ? .fileCreate : .fileEdit,
                iconKind: descriptor?.iconKind ?? (isCreate ? .fileCreate : .fileEdit),
                verb: verb,
                target: rel.isEmpty ? OrbitL10n.tr("stage.file", defaultValue: "file") : rel,
                secondaryMeta: nil,
                openPath: path.isEmpty ? descriptor?.openPath : path,
                additions: totalAdditions,
                deletions: totalDeletions,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: hasDiff
            )
        case let .search(query, scope):
            let subkind = OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: summaryTitle)
            let iconKind: FfiToolIconKind = {
                if let icon = descriptor?.iconKind { return icon }
                switch subkind {
                case .web: return .web
                case .glob: return .searchFiles
                case .grep: return .searchText
                }
            }()
            let verb: String = {
                switch subkind {
                case .web:
                    if isFailed { return OrbitL10n.tr("stage.webSearchFailed", defaultValue: "Failed to search the web") }
                    if isRunning { return OrbitL10n.tr("stage.searchingWeb", defaultValue: "Searching the web") }
                    return OrbitL10n.tr("stage.searchedWeb", defaultValue: "Searched the web")
                case .glob:
                    if isFailed { return OrbitL10n.tr("stage.findFilesFailed", defaultValue: "Failed to find files") }
                    if isRunning { return OrbitL10n.tr("stage.findingFiles", defaultValue: "Looking for files") }
                    return OrbitL10n.tr("stage.foundFiles", defaultValue: "Looked for files")
                case .grep:
                    if isFailed { return OrbitL10n.tr("stage.searchFailed", defaultValue: "Search failed") }
                    if isRunning { return OrbitL10n.tr("stage.searching", defaultValue: "Searching") }
                    return OrbitL10n.tr("stage.searched", defaultValue: "Searched")
                }
            }()
            let scopeMeta: String? = {
                guard let scope, !scope.isEmpty else { return nil }
                let relScope = stripWorkspacePrefix(scope, cwd: cwd)
                guard !relScope.isEmpty else { return nil }
                return OrbitL10n.fmtKey("stage.inScope", defaultValue: "in %@", relScope)
            }()
            return OrbitStageResolvedToolStep(
                kind: .search,
                iconKind: iconKind,
                verb: verb,
                target: query.isEmpty ? summaryTitle : query,
                secondaryMeta: scopeMeta,
                openPath: nil,
                additions: totalAdditions,
                deletions: totalDeletions,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: false
            )
        case let .subagent(_, role, promptPreview):
            let verb: String = {
                if isDenied { return OrbitL10n.tr("stage.subagentStopped", defaultValue: "Stopped subagent") }
                if isFailed { return OrbitL10n.tr("stage.subagentFailed", defaultValue: "Subagent failed") }
                if isRunning { return OrbitL10n.tr("stage.subagentRunning", defaultValue: "Running subagent") }
                return OrbitL10n.tr("stage.subagentRan", defaultValue: "Ran subagent")
            }()
            return OrbitStageResolvedToolStep(
                kind: .subagent,
                iconKind: descriptor?.iconKind ?? .subagent,
                verb: verb,
                target: role.isEmpty ? promptPreview : role,
                secondaryMeta: nil,
                openPath: nil,
                additions: totalAdditions,
                deletions: totalDeletions,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: !promptPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        case let .generic(toolName, argumentsJson):
            let trimmedArgs = argumentsJson.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasArgs = !trimmedArgs.isEmpty && trimmedArgs != "{}" && trimmedArgs != "null"

            if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(
                toolName: toolName,
                argumentsJson: argumentsJson
            ) {
                let verb: String = {
                    if isDenied { return OrbitL10n.tr("stage.waitSubagentDeclined", defaultValue: "Cancelled subagent wait") }
                    if isFailed { return OrbitL10n.tr("stage.waitSubagentFailed", defaultValue: "Subagent wait failed") }
                    if isRunning {
                        return waitCount <= 1
                            ? OrbitL10n.tr("stage.waitingForSubagent", defaultValue: "Waiting for subagent")
                            : OrbitL10n.fmtKey("stage.waitingForSubagents", defaultValue: "Waiting for %d subagents", waitCount)
                    }
                    return waitCount <= 1
                        ? OrbitL10n.tr("stage.waitedForSubagent", defaultValue: "Waited for subagent")
                        : OrbitL10n.fmtKey("stage.waitedForSubagents", defaultValue: "Waited for %d subagents", waitCount)
                }()
                return OrbitStageResolvedToolStep(
                    kind: .generic,
                    iconKind: descriptor?.iconKind ?? .subagent,
                    verb: verb,
                    target: "",
                    secondaryMeta: nil,
                    openPath: nil,
                    additions: totalAdditions,
                    deletions: totalDeletions,
                    exitCode: nil,
                    isRunning: isRunning,
                    isFailed: isFailed,
                    isDenied: isDenied,
                    hasExpandableDetail: hasArgs
                )
            }

            if let parsedTimer = OrbitStageParityLogic.parseDetailedTimerToolCall(
                toolName: toolName,
                argumentsJson: argumentsJson
            ) {
                let baseLabel = formatTimerToolLabel(parsedTimer)
                let verb: String = {
                    if isDenied { return OrbitL10n.fmtKey("stage.toolDeclined", defaultValue: "Declined %@", baseLabel) }
                    if isFailed { return OrbitL10n.fmtKey("stage.toolFailed", defaultValue: "%@ failed", baseLabel) }
                    return baseLabel
                }()
                let hasStructuredDetail = (parsedTimer.prompt != nil)
                    || (parsedTimer.cronExpression != nil)
                    || (parsedTimer.durationSeconds != nil)
                    || (parsedTimer.condition != nil)
                    || (parsedTimer.timerId != nil)
                return OrbitStageResolvedToolStep(
                    kind: .generic,
                    iconKind: .timer,
                    verb: verb,
                    target: "",
                    secondaryMeta: nil,
                    openPath: nil,
                    additions: totalAdditions,
                    deletions: totalDeletions,
                    exitCode: nil,
                    isRunning: isRunning,
                    isFailed: isFailed,
                    isDenied: isDenied,
                    hasExpandableDetail: parsedTimer.action != .list && hasStructuredDetail
                )
            }

            let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
            let rawTitle = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let target: String = {
                guard !rawTitle.isEmpty,
                      rawTitle.lowercased() != toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      rawTitle.lowercased() != parsed.displayLabel.lowercased() else {
                    return ""
                }
                return rawTitle
            }()
            let tool = toolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? OrbitL10n.tr("approval.tool", defaultValue: "Tool")
                : parsed.displayLabel
            let verb: String = {
                if isDenied { return OrbitL10n.fmtKey("stage.toolDeclined", defaultValue: "Declined %@", tool) }
                if isFailed { return OrbitL10n.fmtKey("stage.toolFailed", defaultValue: "%@ failed", tool) }
                return tool
            }()
            return OrbitStageResolvedToolStep(
                kind: .generic,
                iconKind: descriptor?.iconKind ?? (parsed.serverName != nil ? .mcp : .generic),
                verb: verb,
                target: target,
                secondaryMeta: nil,
                openPath: nil,
                additions: totalAdditions,
                deletions: totalDeletions,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: hasArgs
            )
        }
    }

    // MARK: - Localized Work-Chunk Summary & Wakeup Labels (1:1 with Tauri `turn-delegation-split.ts`)

    public struct LocalizedWorkSummary: Equatable, Sendable {
        public let label: String
        public let liveLabel: String
        public let labelIncludesFailure: Bool
    }

    /// Mirrors Tauri's `summarizeWorkChunk` + `buildLiveStepStatus` (`turn-delegation-split.ts:555-1026`).
    /// Used when `!OrbitL10n.isEnglish` so Rust-projected English step-group summaries render in
    /// natural Chinese/Japanese matching Tauri 1:1.
    public static func localizeWorkSummary(
        items: [FfiTimelineItem],
        thoughtDurationMs: Int64? = nil
    ) -> LocalizedWorkSummary {
        struct ToolCallItem {
            let status: FfiToolStatus
            let summaryTitle: String
            let detail: FfiToolCallDetail
        }

        var toolCalls: [ToolCallItem] = []
        var thoughtCount = 0
        var narrationCount = 0
        var permissionCount = 0
        var questionCount = 0

        for it in items {
            switch it {
            case .assistantThinking:
                thoughtCount += 1
            case let .assistantMessage(_, _, text, _, _, _):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    narrationCount += 1
                }
            case .permissionRequest:
                permissionCount += 1
            case .questionRequest:
                questionCount += 1
            case let .toolCall(_, _, status, summaryTitle, _, detail, _, _, _):
                toolCalls.append(ToolCallItem(status: status, summaryTitle: summaryTitle, detail: detail))
            default:
                break
            }
        }

        let activeTail: FfiTimelineItem? = {
            for it in items.reversed() {
                if case let .toolCall(_, _, status, _, _, _, _, _, _) = it, status == .running {
                    return it
                }
            }
            return items.last
        }()
        let liveLabel = buildLiveStepStatus(activeTail)

        func summarizeSingle(_ tc: ToolCallItem) -> (String, Bool) {
            if tc.status == .denied {
                if case .shell = tc.detail {
                    return (OrbitL10n.tr("stage.commandStopped", defaultValue: "Stopped running the command"), true)
                }
                return (OrbitL10n.tr("stage.declined", defaultValue: "You declined"), true)
            }
            let failed = tc.status == .failed
            func withFailed(_ base: String) -> (String, Bool) {
                failed
                    ? (OrbitL10n.fmtKey("stage.failedSummary", defaultValue: "%@ (failed)", base), true)
                    : (base, false)
            }

            switch tc.detail {
            case let .fileRead(path, _, _):
                let name = OrbitStageParityLogic.basenameOfPath(path)
                return withFailed(
                    name.isEmpty
                        ? OrbitL10n.tr("stage.readFile", defaultValue: "Read a file")
                        : OrbitL10n.fmtKey("stage.readPath", defaultValue: "Read %@", name)
                )
            case let .fileEdit(path, unifiedDiff):
                let isCreate = OrbitStageParityLogic.isFileCreate(summaryTitle: tc.summaryTitle, unifiedDiff: unifiedDiff)
                let name = OrbitStageParityLogic.basenameOfPath(path)
                if name.isEmpty {
                    return withFailed(
                        isCreate
                            ? OrbitL10n.tr("stage.createdFile", defaultValue: "Created a file")
                            : OrbitL10n.tr("stage.editedFile", defaultValue: "Edited a file")
                    )
                }
                return withFailed(
                    isCreate
                        ? OrbitL10n.fmtKey("stage.createdPath", defaultValue: "Created %@", name)
                        : OrbitL10n.fmtKey("stage.editedPath", defaultValue: "Edited %@", name)
                )
            case let .search(query, _):
                let sub = OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: tc.summaryTitle)
                switch sub {
                case .web:
                    return failed
                        ? (OrbitL10n.tr("stage.webSearchFailed", defaultValue: "Failed to search the web"), true)
                        : (OrbitL10n.tr("stage.searchedWeb", defaultValue: "Searched the web"), false)
                case .glob:
                    return withFailed(OrbitL10n.tr("stage.foundFiles", defaultValue: "Looked for files"))
                case .grep:
                    return withFailed(OrbitL10n.tr("stage.searchedFiles", defaultValue: "Searched files"))
                }
            case .shell:
                return failed
                    ? (OrbitL10n.tr("stage.commandFailed", defaultValue: "Command failed"), true)
                    : (OrbitL10n.tr("stage.ranCommand", defaultValue: "Ran a command"), false)
            case .subagent:
                return withFailed(OrbitL10n.tr("stage.ranAgent", defaultValue: "Ran an agent"))
            case let .generic(toolName, argumentsJson):
                if let parsedTimer = OrbitStageParityLogic.parseDetailedTimerToolCall(
                    toolName: toolName,
                    argumentsJson: argumentsJson
                ) {
                    return withFailed(formatTimerToolLabel(parsedTimer))
                }
                let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
                if let serverName = parsed.serverName, !serverName.isEmpty {
                    return withFailed(
                        OrbitL10n.fmtKey("stage.usedIntegration", defaultValue: "Used %@ integration", serverName)
                    )
                }
                if !parsed.displayLabel.isEmpty && parsed.displayLabel != "Tool" {
                    return withFailed(
                        OrbitL10n.fmtKey("stage.usedNamedTool", defaultValue: "Used %@", parsed.displayLabel)
                    )
                }
                return failed
                    ? (OrbitL10n.tr("sidePanel.scriptFailed", defaultValue: "Failed"), true)
                    : (OrbitL10n.tr("stage.usedTool", defaultValue: "Used a tool"), false)
            }
        }

        var labelIncludesFailure = false
        var label = ""

        let deniedCount = toolCalls.filter { $0.status == .denied }.count
        if toolCalls.isEmpty {
            if thoughtCount > 0 {
                label = formatThoughtSummaryLabel(durationMs: thoughtDurationMs, thoughtCount: thoughtCount)
            } else if questionCount > 0 {
                label = questionCount == 1
                    ? OrbitL10n.tr("stage.askedQuestion", defaultValue: "Asked a question")
                    : OrbitL10n.fmtKey("stage.askedQuestions", defaultValue: "Asked %d questions", questionCount)
            } else if permissionCount > 0 {
                label = OrbitL10n.tr("stage.checkedPermissions", defaultValue: "Checked permissions")
            } else if narrationCount > 0 {
                label = narrationCount == 1
                    ? OrbitL10n.fmtKey("stage.noteCount", defaultValue: "%d note", narrationCount)
                    : OrbitL10n.fmtKey("stage.notesCount", defaultValue: "%d notes", narrationCount)
            } else {
                label = OrbitL10n.tr("stage.completedSteps", defaultValue: "Completed steps")
            }
        } else if toolCalls.count == 1 {
            let (singleLabel, incFail) = summarizeSingle(toolCalls[0])
            label = singleLabel
            labelIncludesFailure = incFail
        } else if deniedCount == toolCalls.count {
            label = OrbitL10n.tr("stage.declined", defaultValue: "You declined")
            labelIncludesFailure = true
        } else {
            var editedPaths: [String] = []
            var editPathless = 0
            var editCalls = 0
            var createdPaths: [String] = []
            var createPathless = 0
            var createCalls = 0
            var readPaths: [String] = []
            var readPathless = 0
            var readCalls = 0
            var commandCount = 0
            var grepCount = 0
            var globCount = 0
            var webSearchCount = 0
            var subagentCount = 0
            var mcpServers: [String] = []
            var mcpCallCount = 0
            var otherToolCount = 0
            var firstSeen: [String: Int] = [:]

            func markSeen(_ key: String) {
                if firstSeen[key] == nil { firstSeen[key] = firstSeen.count }
            }
            func pushUnique(_ list: inout [String], _ value: String) {
                if !list.contains(value) { list.append(value) }
            }

            for tc in toolCalls {
                switch tc.detail {
                case let .fileEdit(path, unifiedDiff):
                    if OrbitStageParityLogic.isFileCreate(summaryTitle: tc.summaryTitle, unifiedDiff: unifiedDiff) {
                        markSeen("create")
                        createCalls += 1
                        if !path.isEmpty { pushUnique(&createdPaths, path) } else { createPathless += 1 }
                    } else {
                        markSeen("edit")
                        editCalls += 1
                        if !path.isEmpty { pushUnique(&editedPaths, path) } else { editPathless += 1 }
                    }
                case let .fileRead(path, _, _):
                    markSeen("explore")
                    readCalls += 1
                    if !path.isEmpty { pushUnique(&readPaths, path) } else { readPathless += 1 }
                case let .search(query, _):
                    let sub = OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: tc.summaryTitle)
                    switch sub {
                    case .web:
                        markSeen("search_web")
                        webSearchCount += 1
                    case .glob:
                        markSeen("explore")
                        globCount += 1
                    case .grep:
                        markSeen("explore")
                        grepCount += 1
                    }
                case .shell:
                    markSeen("shell")
                    commandCount += 1
                case .subagent:
                    markSeen("subagent")
                    subagentCount += 1
                case let .generic(toolName, _):
                    let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
                    if let server = parsed.serverName, !server.isEmpty {
                        markSeen("mcp")
                        mcpCallCount += 1
                        pushUnique(&mcpServers, server)
                    } else {
                        markSeen("other")
                        otherToolCount += 1
                    }
                }
            }

            let editedFileCount = editedPaths.count + editPathless
            let createdFileCount = createdPaths.count + createPathless
            let readFileCount = readPaths.count + readPathless
            let isSoleCategory = firstSeen.count == 1

            struct Bucket {
                let label: String
                let tier: Int
                let rawCallCount: Int
                let firstOrder: Int
            }
            var buckets: [Bucket] = []

            if editedFileCount > 0 {
                let soleName = (isSoleCategory && editedPaths.count == 1)
                    ? OrbitStageParityLogic.basenameOfPath(editedPaths[0]) : ""
                let bLabel = !soleName.isEmpty
                    ? OrbitL10n.fmtKey("stage.editedPath", defaultValue: "Edited %@", soleName)
                    : (editedFileCount == 1
                        ? OrbitL10n.tr("stage.editedFile", defaultValue: "Edited a file")
                        : OrbitL10n.tr("stage.editedFiles", defaultValue: "Edited files"))
                buckets.append(Bucket(label: bLabel, tier: 1, rawCallCount: editCalls, firstOrder: firstSeen["edit"] ?? 0))
            }

            if createdFileCount > 0 {
                let soleName = (isSoleCategory && createdPaths.count == 1)
                    ? OrbitStageParityLogic.basenameOfPath(createdPaths[0]) : ""
                let bLabel = !soleName.isEmpty
                    ? OrbitL10n.fmtKey("stage.createdPath", defaultValue: "Created %@", soleName)
                    : (createdFileCount == 1
                        ? OrbitL10n.tr("stage.createdFile", defaultValue: "Created a file")
                        : OrbitL10n.tr("stage.createdFiles", defaultValue: "Created files"))
                buckets.append(Bucket(label: bLabel, tier: 1, rawCallCount: createCalls, firstOrder: firstSeen["create"] ?? 0))
            }

            if subagentCount > 0 {
                let bLabel = subagentCount == 1
                    ? OrbitL10n.tr("stage.ranAgent", defaultValue: "Ran an agent")
                    : OrbitL10n.tr("stage.ranAgents", defaultValue: "Ran agents")
                buckets.append(Bucket(label: bLabel, tier: 2, rawCallCount: subagentCount, firstOrder: firstSeen["subagent"] ?? 0))
            }

            if !mcpServers.isEmpty {
                let bLabel = mcpServers.count == 1
                    ? OrbitL10n.fmtKey("stage.usedIntegration", defaultValue: "Used %@ integration", mcpServers[0])
                    : OrbitL10n.tr("stage.usedIntegrations", defaultValue: "Used integrations")
                buckets.append(Bucket(label: bLabel, tier: 2, rawCallCount: mcpCallCount, firstOrder: firstSeen["mcp"] ?? 0))
            }

            if readFileCount > 0 || grepCount > 0 || globCount > 0 {
                let exploreCalls = readCalls + grepCount + globCount
                let bLabel: String
                if readFileCount > 0 {
                    let soleName = (isSoleCategory && readPaths.count == 1 && grepCount == 0 && globCount == 0)
                        ? OrbitStageParityLogic.basenameOfPath(readPaths[0]) : ""
                    if !soleName.isEmpty {
                        bLabel = OrbitL10n.fmtKey("stage.readPath", defaultValue: "Read %@", soleName)
                    } else if readFileCount == 1 && grepCount == 0 && globCount == 0 {
                        bLabel = OrbitL10n.tr("stage.readFile", defaultValue: "Read a file")
                    } else {
                        bLabel = OrbitL10n.tr("stage.readFiles", defaultValue: "Read files")
                    }
                } else if grepCount > 0 {
                    bLabel = OrbitL10n.tr("stage.searchedFiles", defaultValue: "Searched files")
                } else {
                    bLabel = OrbitL10n.tr("stage.foundFiles", defaultValue: "Looked for files")
                }
                buckets.append(Bucket(label: bLabel, tier: 3, rawCallCount: exploreCalls, firstOrder: firstSeen["explore"] ?? 0))
            }

            if webSearchCount > 0 {
                buckets.append(Bucket(
                    label: OrbitL10n.tr("stage.searchedWeb", defaultValue: "Searched the web"),
                    tier: 3,
                    rawCallCount: webSearchCount,
                    firstOrder: firstSeen["search_web"] ?? 0
                ))
            }

            if commandCount > 0 {
                let bLabel = commandCount == 1
                    ? OrbitL10n.tr("stage.ranCommand", defaultValue: "Ran a command")
                    : OrbitL10n.tr("stage.ranCommands", defaultValue: "Ran commands")
                buckets.append(Bucket(label: bLabel, tier: 4, rawCallCount: commandCount, firstOrder: firstSeen["shell"] ?? 0))
            }

            if otherToolCount > 0 {
                let bLabel = otherToolCount == 1
                    ? OrbitL10n.tr("stage.usedTool", defaultValue: "Used a tool")
                    : OrbitL10n.tr("stage.usedTools", defaultValue: "Used tools")
                buckets.append(Bucket(label: bLabel, tier: 4, rawCallCount: otherToolCount, firstOrder: firstSeen["other"] ?? 0))
            }

            buckets.sort {
                if $0.tier != $1.tier { return $0.tier < $1.tier }
                if $0.rawCallCount != $1.rawCallCount { return $0.rawCallCount > $1.rawCallCount }
                return $0.firstOrder < $1.firstOrder
            }

            let isEn = OrbitL10n.isEnglish
            let joined = buckets.enumerated().map { idx, bucket -> String in
                guard idx > 0, isEn, let first = bucket.label.first else {
                    return bucket.label
                }
                return first.lowercased() + bucket.label.dropFirst()
            }.joined(separator: isEn ? ", " : "、")

            label = joined.isEmpty ? OrbitL10n.tr("stage.usedTools", defaultValue: "Used tools") : joined
        }

        return LocalizedWorkSummary(
            label: label,
            liveLabel: liveLabel,
            labelIncludesFailure: labelIncludesFailure
        )
    }

    private static func buildLiveStepStatus(_ item: FfiTimelineItem?) -> String {
        guard let item else {
            return OrbitL10n.tr("stage.working", defaultValue: "Working…")
        }
        switch item {
        case .assistantThinking:
            return OrbitL10n.tr("stage.thinkingPending", defaultValue: "Thinking…")
        case let .toolCall(_, _, _, summaryTitle, _, detail, _, _, _):
            switch detail {
            case let .fileRead(path, _, _):
                let name = OrbitStageParityLogic.basenameOfPath(path)
                return name.isEmpty
                    ? OrbitL10n.tr("stage.readingFile", defaultValue: "Reading a file…")
                    : OrbitL10n.fmtKey("stage.readingPath", defaultValue: "Reading %@…", name)
            case let .fileEdit(path, unifiedDiff):
                let isCreate = OrbitStageParityLogic.isFileCreate(summaryTitle: summaryTitle, unifiedDiff: unifiedDiff)
                let name = OrbitStageParityLogic.basenameOfPath(path)
                if name.isEmpty {
                    return isCreate
                        ? OrbitL10n.tr("stage.creatingFile", defaultValue: "Creating a file…")
                        : OrbitL10n.tr("stage.editingFile", defaultValue: "Editing a file…")
                }
                return isCreate
                    ? OrbitL10n.fmtKey("stage.creatingPath", defaultValue: "Creating %@…", name)
                    : OrbitL10n.fmtKey("stage.editingPath", defaultValue: "Editing %@…", name)
            case let .search(query, _):
                let sub = OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: summaryTitle)
                switch sub {
                case .web:
                    return OrbitL10n.tr("stage.searchingWeb", defaultValue: "Searching the web") + "…"
                case .glob:
                    return OrbitL10n.tr("stage.findingFiles", defaultValue: "Looking for files") + "…"
                case .grep:
                    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        .components(separatedBy: .whitespacesAndNewlines)
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    if !q.isEmpty && q.count <= 28 {
                        return OrbitL10n.fmtKey("stage.searchingFor", defaultValue: "Searching \"%@\"…", q)
                    }
                    return OrbitL10n.tr("stage.searchingFiles", defaultValue: "Searching files…")
                }
            case let .shell(command, _, _, _):
                let firstLine = command
                    .components(separatedBy: .newlines)
                    .map {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines)
                            .components(separatedBy: .whitespacesAndNewlines)
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                    }
                    .first { !$0.isEmpty } ?? ""
                guard !firstLine.isEmpty else {
                    return OrbitL10n.tr("stage.runningCommand", defaultValue: "Running a command…")
                }
                var shortCmd = String(firstLine.prefix(36)).trimmingCharacters(in: .whitespaces)
                if shortCmd.hasSuffix("…") { shortCmd.removeLast() }
                return OrbitL10n.fmtKey("stage.runningTarget", defaultValue: "Running %@…", shortCmd)
            case let .subagent(_, role, _):
                let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                if !cleanRole.isEmpty && cleanRole.count <= 28 {
                    return OrbitL10n.fmtKey("stage.runningTarget", defaultValue: "Running %@…", cleanRole)
                }
                return OrbitL10n.tr("stage.subagentRunning", defaultValue: "Running subagent") + "…"
            case let .generic(toolName, argumentsJson):
                if let parsedTimer = OrbitStageParityLogic.parseDetailedTimerToolCall(
                    toolName: toolName,
                    argumentsJson: argumentsJson
                ) {
                    return formatTimerToolLabel(parsedTimer)
                }
                let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
                let name = parsed.serverName ?? (toolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : parsed.displayLabel)
                if let name, !name.isEmpty {
                    return OrbitL10n.fmtKey("stage.usingNamedTool", defaultValue: "Using %@…", name)
                }
                return OrbitL10n.tr("stage.usingTool", defaultValue: "Using a tool…")
            }
        default:
            return OrbitL10n.tr("stage.working", defaultValue: "Working…")
        }
    }

    /// Localizes Rust-projected English wakeup milestone labels (`stage.heartbeat`, `stage.resumedFromBackground`).
    public static func localizeWakeupLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if lower == "heartbeat wakeup" {
            return OrbitL10n.tr("stage.heartbeat", defaultValue: "Heartbeat wakeup")
        }
        if lower == "resumed from background task" {
            return OrbitL10n.tr("stage.resumedFromBackground", defaultValue: "Resumed from background task")
        }
        if lower == "resumed from background timer" {
            return OrbitL10n.tr("Resumed from background timer")
        }
        return trimmed
    }

    public static func sfSymbol(for iconKind: FfiToolIconKind) -> String {
        switch iconKind {
        case .shell: return "terminal"
        case .fileRead: return "doc.text"
        case .fileCreate: return "doc.badge.plus"
        case .fileEdit: return "pencil.line"
        case .searchText: return "magnifyingglass"
        case .searchFiles: return "doc.text.magnifyingglass"
        case .web: return "globe"
        case .subagent: return "arrow.triangle.branch"
        case .timer: return "timer"
        case .message: return "bubble.left"
        case .plan: return "list.bullet.clipboard"
        case .mcp: return "puzzlepiece.extension"
        case .generic: return "wrench.and.screwdriver"
        }
    }

    /// Canonical Lucide glyph mapping for Stage conversation step traces (1:1 with Tauri Desktop `stage-tool-renderers.tsx`).
    public static func lucideGlyph(for iconKind: FfiToolIconKind) -> OrbitLucideGlyph {
        switch iconKind {
        case .shell: return .terminal
        case .fileRead: return .fileText
        case .fileCreate: return .filePlus2
        case .fileEdit: return .filePenLine
        case .searchText: return .search
        case .searchFiles: return .fileSearch
        case .web: return .globe
        case .subagent: return .gitBranch
        case .timer: return .timer
        case .message: return .messageSquareText
        case .plan: return .scrollText
        case .mcp: return .blocks
        case .generic: return .wrench
        }
    }

    public static func sfSymbol(for badgeKind: OrbitStagePromptBadgeKind) -> String {
        switch badgeKind {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext"
        case .file: return "doc.text"
        case .folder: return "folder"
        case .gitDiff: return "arrow.left.arrow.right.square"
        case .slash: return "command"
        case .skill: return "sparkles"
        case .command, .terminal: return "terminal"
        case .pr: return "arrow.triangle.pull"
        case .web: return "globe"
        case .quote: return "text.quote"
        case .paste: return "doc.on.clipboard"
        case .element: return "scope"
        case .other: return "paperclip"
        }
    }

    /// Canonical Lucide glyph mapping for Prompt attachment badges (1:1 with Tauri Desktop `stage-prompt-controls.tsx`).
    public static func lucideGlyph(
        for badgeKind: OrbitStagePromptBadgeKind,
        label: String = ""
    ) -> OrbitLucideGlyph {
        switch badgeKind {
        case .image: return .fileImage
        case .video: return .film
        case .audio: return .music
        case .pdf: return .fileText
        case .file: return .fileText
        case .folder: return .folder
        case .gitDiff:
            return label.localizedCaseInsensitiveContains("staged") ? .gitCompareArrows : .fileDiff
        case .slash: return .command
        case .skill: return .sparkles
        case .command, .terminal: return .squareTerminal
        case .pr: return .gitPullRequest
        case .web: return .globe
        case .quote: return .quote
        case .paste: return .fileText
        case .element: return .crosshair
        case .other: return .paperclip
        }
    }

    /// Parses raw unified diff string into `FfiDiffLine` items when `item.diffFiles` has no pre-parsed lines.
    final class DiffLinesBox: NSObject {
        let byteCost: Int
        let prefix64: String
        let suffix64: String
        let sampleHash: Int
        let lines: [FfiDiffLine]

        init(byteCost: Int, prefix64: String, suffix64: String, sampleHash: Int, lines: [FfiDiffLine]) {
            self.byteCost = byteCost
            self.prefix64 = prefix64
            self.suffix64 = suffix64
            self.sampleHash = sampleHash
            self.lines = lines
        }
    }

    static let unifiedDiffCache: NSCache<NSString, DiffLinesBox> = {
        let cache = NSCache<NSString, DiffLinesBox>()
        cache.countLimit = 128
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    public static func parseUnifiedDiffFallback(_ rawDiff: String) -> [FfiDiffLine] {
        ensureCachePurgeHookRegistered()
        guard !rawDiff.isEmpty else { return [] }
        let fp = contentFingerprint(for: rawDiff)
        if let cached = unifiedDiffCache.object(forKey: fp.key),
           cached.byteCost == fp.byteCost,
           cached.sampleHash == fp.sampleHash,
           cached.prefix64 == fp.prefix64,
           cached.suffix64 == fp.suffix64 {
            return cached.lines
        }
        var result: [FfiDiffLine] = []
        rawDiff.enumerateLines { rawLine, _ in
            if rawLine.hasPrefix("+++") || rawLine.hasPrefix("---") || rawLine.hasPrefix("diff --git") || rawLine.hasPrefix("index ") {
                return
            }
            if rawLine.hasPrefix("@@") {
                result.append(FfiDiffLine(kind: .hunkHeader, oldLine: nil, newLine: nil, content: rawLine))
            } else if rawLine.hasPrefix("+") {
                result.append(FfiDiffLine(kind: .added, oldLine: nil, newLine: nil, content: String(rawLine.dropFirst())))
            } else if rawLine.hasPrefix("-") {
                result.append(FfiDiffLine(kind: .removed, oldLine: nil, newLine: nil, content: String(rawLine.dropFirst())))
            } else if rawLine.hasPrefix(" ") {
                result.append(FfiDiffLine(kind: .context, oldLine: nil, newLine: nil, content: String(rawLine.dropFirst())))
            } else if !rawLine.isEmpty {
                result.append(FfiDiffLine(kind: .context, oldLine: nil, newLine: nil, content: rawLine))
            }
        }
        let box = DiffLinesBox(
            byteCost: fp.byteCost,
            prefix64: fp.prefix64,
            suffix64: fp.suffix64,
            sampleHash: fp.sampleHash,
            lines: result
        )
        unifiedDiffCache.setObject(box, forKey: fp.key, cost: max(1, min(fp.byteCost, 512_000)))
        return result
    }

    // MARK: - Stage Activity Wave (Background Subagents / Tasks / Timers / Goal)

    public static func resolveActivityWave(
        isForegroundRunning: Bool,
        runningSubagentCount: Int,
        runningBackgroundTaskCount: Int,
        armedTimerCount: Int,
        hasActiveGoal: Bool
    ) -> OrbitStageActivityWaveModel? {
        guard !isForegroundRunning else { return nil }
        var parts: [String] = []
        if runningSubagentCount > 0 {
            parts.append(
                runningSubagentCount == 1
                    ? OrbitL10n.tr("stage.activitySubagentRunningOne", defaultValue: "1 subagent running")
                    : OrbitL10n.fmtKey("stage.activitySubagentRunningMany", defaultValue: "%d subagents running", runningSubagentCount)
            )
        }
        if runningBackgroundTaskCount > 0 {
            parts.append(
                runningBackgroundTaskCount == 1
                    ? OrbitL10n.tr("stage.activityBgTaskRunningOne", defaultValue: "1 background task running")
                    : OrbitL10n.fmtKey("stage.activityBgTaskRunningMany", defaultValue: "%d background tasks running", runningBackgroundTaskCount)
            )
        }
        if armedTimerCount > 0 {
            parts.append(
                armedTimerCount == 1
                    ? OrbitL10n.tr("stage.activityTimerWaitingOne", defaultValue: "1 timer waiting")
                    : OrbitL10n.fmtKey("stage.activityTimerWaitingMany", defaultValue: "%d timers waiting", armedTimerCount)
            )
        }
        if hasActiveGoal && parts.isEmpty {
            parts.append(OrbitL10n.tr("stage.activityGoalActive", defaultValue: "Goal active"))
        }
        guard !parts.isEmpty else { return nil }
        let hasRunning = runningSubagentCount > 0 || runningBackgroundTaskCount > 0
        return OrbitStageActivityWaveModel(
            headline: parts.joined(separator: " · "),
            detail: OrbitL10n.tr("Open Overview for live status"),
            hasRunningWork: hasRunning
        )
    }

    // MARK: - In-Stage Find (`⌘F`)

    /// Single-pass in-stage search that captures the first preview snippet AND counts per-turn
    /// occurrences up to `maxOccurrencesPerTurn` without allocating intermediate chunk arrays.
    public static func findMatchesWithOccurrences(
        query: String,
        in turns: [FfiStageTurn],
        maxOccurrencesPerTurn: Int = 25
    ) -> [OrbitStageTurnFindSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxOccurrencesPerTurn > 0 else { return [] }
        let cap = maxOccurrencesPerTurn
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var results: [OrbitStageTurnFindSummary] = []

        for (index, turn) in turns.enumerated() {
            var count = 0
            var firstPreview: String?

            func scan(_ raw: String?) {
                guard count < cap, let raw, !raw.isEmpty else { return }
                var searchStart = raw.startIndex
                while count < cap,
                      let range = raw.range(of: trimmed, options: options, range: searchStart..<raw.endIndex) {
                    if firstPreview == nil {
                        let preview = raw
                            .replacingOccurrences(of: "\n", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        firstPreview = preview.count > 80 ? String(preview.prefix(79)) + "…" : preview
                    }
                    count += 1
                    searchStart = range.upperBound
                }
            }

            if let prompt = turn.userPrompt {
                scan(extractPromptPresentation(from: prompt).cleanText)
            }
            if count < cap, let agentMsg = turn.agentMessage, !isSuppressedStageAgentMessage(agentMsg) {
                scan(extractPromptPresentation(from: agentMsg).cleanText)
            }
            if count < cap {
                for seg in visibleStageSegments(for: turn) {
                    guard count < cap else { break }
                    switch seg {
                    case let .assistantMessage(_, item):
                        if case let .assistantMessage(_, _, text, _, _, _) = item {
                            scan(text)
                        }
                    case let .stepGroup(_, _, items, summary, _, _, _, _, _, _, _, _):
                        scan(summary.label)
                        for item in items {
                            guard count < cap else { break }
                            switch item {
                            case let .assistantThinking(_, _, text, _, _):
                                scan(text)
                            case let .assistantMessage(_, _, text, _, _, _):
                                scan(text)
                            case let .toolCall(_, _, _, title, previewBody, detail, _, _, _):
                                scan(title)
                                scan(previewBody)
                                switch detail {
                                case let .shell(command, _, _, outputPreview):
                                    scan(command)
                                    scan(outputPreview)
                                case let .fileRead(path, _, _):
                                    scan(path)
                                case let .fileEdit(path, unifiedDiff):
                                    scan(path)
                                    scan(unifiedDiff)
                                case let .search(q, scope):
                                    scan(q)
                                    scan(scope)
                                case let .subagent(_, role, promptPreview):
                                    scan(role)
                                    scan(promptPreview)
                                case let .generic(toolName, argumentsJson):
                                    scan(toolName)
                                    scan(argumentsJson)
                                }
                            default:
                                break
                            }
                        }
                    case let .notice(_, item):
                        if case let .notice(_, _, message, retry, _) = item {
                            scan(message)
                            scan(retry?.summary)
                            scan(retry?.detail)
                        }
                    case let .agentMessage(_, item):
                        if !isSuppressedStageAgentMessage(item),
                           case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, cleanText, _, _) = item {
                            scan(cleanText ?? text)
                        }
                    case let .compaction(_, label):
                        scan(label)
                    case let .wakeup(_, label):
                        scan(label)
                    }
                }
            }

            if count > 0 {
                results.append(
                    OrbitStageTurnFindSummary(
                        turnKey: turn.key,
                        turnIndex: index,
                        anchorSeq: turn.anchorSeq,
                        preview: firstPreview ?? "",
                        occurrenceCount: count
                    )
                )
            }
        }
        return results
    }

    public static func findMatches(query: String, in turns: [FfiStageTurn]) -> [OrbitStageFindMatch] {
        findMatchesWithOccurrences(query: query, in: turns, maxOccurrencesPerTurn: 1).map { summary in
            OrbitStageFindMatch(
                id: "\(summary.turnKey)#\(summary.turnIndex)",
                turnKey: summary.turnKey,
                turnIndex: summary.turnIndex,
                preview: summary.preview
            )
        }
    }
}
