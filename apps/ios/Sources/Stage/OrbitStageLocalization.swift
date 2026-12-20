import Foundation

// MARK: - Stage Step & Work-Chunk Localization (Desktop Mirror)

extension OrbitStageLocalization {
    static func localizedLiveStepLabel(
        items: [FfiTimelineItem],
        rawLiveLabel: String,
        fallbackLiveLabel: String
    ) -> String {
        if !items.isEmpty {
            let activeTail: FfiTimelineItem? = items.last(where: { item in
                if case let .toolCall(_, _, status, _, _, _, descriptor, _, _) = item {
                    return descriptor?.isRunning ?? (status == .running)
                }
                return false
            }) ?? items.last(where: { item in
                switch item {
                case let .permissionRequest(_, _, _, _, _, _, resolvedDecision, _, _, _, _):
                    return resolvedDecision == nil
                case let .questionRequest(_, _, _, resolvedAnswers, _):
                    return resolvedAnswers == nil
                default:
                    return false
                }
            }) ?? items.last(where: { item in
                switch item {
                case .toolCall, .assistantThinking:
                    return true
                default:
                    return false
                }
            }) ?? items.last

            let isTimerTail: Bool = {
                guard case let .toolCall(_, _, _, _, _, .generic(toolName, args), _, _, _)? = activeTail else {
                    return false
                }
                return OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: args) != nil
            }()

            if !OrbitL10n.isEnglish || isTimerTail {
                return buildLiveStepStatus(activeTail)
            }
        }

        let trimmedRaw = rawLiveLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRaw.isEmpty {
            return localizeKnownLiveFallback(trimmedRaw)
        }
        let trimmedFallback = fallbackLiveLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFallback.isEmpty {
            return localizeKnownLiveFallback(trimmedFallback)
        }
        return OrbitL10n.tr("Working…")
    }

    private static func buildLiveStepStatus(_ item: FfiTimelineItem?) -> String {
        guard let item else { return OrbitL10n.tr("Working…") }
        switch item {
        case .assistantThinking:
            return OrbitL10n.tr("Thinking…")
        case let .toolCall(_, _, _, summaryTitle, _, detail, _, _, _):
            switch detail {
            case let .fileRead(path, _, _):
                let name = OrbitStageParityLogic.basenameOfPath(path)
                return name.isEmpty
                    ? OrbitL10n.tr("Reading a file…")
                    : OrbitL10n.fmt("Reading %@…", name)
            case let .fileEdit(path, unifiedDiff):
                let isCreate = OrbitStageParityLogic.isFileCreate(summaryTitle: summaryTitle, unifiedDiff: unifiedDiff)
                let name = OrbitStageParityLogic.basenameOfPath(path)
                if name.isEmpty {
                    return isCreate ? OrbitL10n.tr("Creating a file…") : OrbitL10n.tr("Editing a file…")
                }
                return isCreate
                    ? OrbitL10n.fmt("Creating %@…", name)
                    : OrbitL10n.fmt("Editing %@…", name)
            case let .search(query, _):
                switch OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: summaryTitle) {
                case .web:
                    return "\(OrbitL10n.tr("Searching the web"))…"
                case .glob:
                    return "\(OrbitL10n.tr("Looking for files"))…"
                case .grep:
                    let cleanQ = query
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .split(whereSeparator: { $0.isWhitespace })
                        .joined(separator: " ")
                    if !cleanQ.isEmpty && cleanQ.count <= 28 {
                        return OrbitL10n.fmt("Searching \"%@\"…", cleanQ)
                    }
                    return OrbitL10n.tr("Searching files…")
                }
            case let .shell(command, _, _, _):
                let firstLine = command
                    .components(separatedBy: .newlines)
                    .map { line in
                        line
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .split(whereSeparator: { $0.isWhitespace })
                            .joined(separator: " ")
                    }
                    .first(where: { !$0.isEmpty }) ?? ""
                guard !firstLine.isEmpty else {
                    return OrbitL10n.tr("Running a command…")
                }
                var shortCmd = String(firstLine.prefix(36)).trimmingCharacters(in: .whitespaces)
                if shortCmd.hasSuffix("…") {
                    shortCmd.removeLast()
                }
                return OrbitL10n.fmt("Running %@…", shortCmd)
            case let .subagent(_, role, _):
                let cleanRole = role
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: { $0.isWhitespace })
                    .joined(separator: " ")
                if !cleanRole.isEmpty && cleanRole.count <= 28 {
                    return OrbitL10n.fmt("Running %@…", cleanRole)
                }
                return "\(OrbitL10n.tr("Running subagent"))…"
            case let .generic(toolName, argumentsJson):
                if let parsedTimer = OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                    return formatTimerToolLabel(parsedTimer)
                }
                if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                    let base = waitCount <= 1
                        ? OrbitL10n.tr("Waiting for subagent")
                        : OrbitL10n.fmt("Waiting for %d subagents", waitCount)
                    return "\(base)…"
                }
                let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
                let trimmedTool = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let server = parsed.serverName, !server.isEmpty {
                    return OrbitL10n.fmt("Using %@…", server)
                }
                if !trimmedTool.isEmpty && !parsed.displayLabel.isEmpty {
                    return OrbitL10n.fmt("Using %@…", parsed.displayLabel)
                }
                return OrbitL10n.tr("Using a tool…")
            }
        case let .permissionRequest(_, _, _, _, _, _, resolvedDecision, _, _, _, _):
            return resolvedDecision == nil ? OrbitL10n.tr("Waiting for approval…") : OrbitL10n.tr("Thinking…")
        case let .questionRequest(_, _, _, resolvedAnswers, _):
            return resolvedAnswers == nil ? OrbitL10n.tr("Waiting for answer…") : OrbitL10n.tr("Thinking…")
        default:
            return OrbitL10n.tr("Working…")
        }
    }

    private struct WorkToolCallInfo {
        let status: FfiToolStatus
        let summaryTitle: String
        let detail: FfiToolCallDetail
    }

    static func summarizeWorkChunk(
        items: [FfiTimelineItem],
        thoughtDurationMs: Int64?
    ) -> (label: String, labelIncludesFailure: Bool, includesDuration: Bool) {
        var toolCalls: [WorkToolCallInfo] = []
        var thoughtCount = 0
        var narrationCount = 0
        var permissionCount = 0
        var questionCount = 0

        for item in items {
            switch item {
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
                toolCalls.append(WorkToolCallInfo(status: status, summaryTitle: summaryTitle, detail: detail))
            default:
                break
            }
        }

        if toolCalls.isEmpty {
            if thoughtCount > 0 {
                let thought = OrbitFormatters.formatThoughtSummaryLabel(
                    durationMs: thoughtDurationMs,
                    thoughtCount: thoughtCount
                )
                return (thought.label, false, thought.includesDuration)
            }
            if questionCount > 0 {
                let lbl = questionCount == 1
                    ? OrbitL10n.tr("Asked a question")
                    : OrbitL10n.fmt("Asked %d questions", questionCount)
                return (lbl, false, false)
            }
            if permissionCount > 0 {
                return (OrbitL10n.tr("Checked permissions"), false, false)
            }
            if narrationCount > 0 {
                let lbl = narrationCount == 1
                    ? OrbitL10n.fmt("%d note", narrationCount)
                    : OrbitL10n.fmt("%d notes", narrationCount)
                return (lbl, false, false)
            }
            return (OrbitL10n.tr("Completed steps"), false, false)
        }

        if toolCalls.count == 1 {
            let single = summarizeSingleToolCall(toolCalls[0])
            return (single.0, single.1, false)
        }

        var deniedCount = 0
        var firstSeen: [String: Int] = [:]
        var seenOrder = 0
        func markSeen(_ key: String) {
            if firstSeen[key] == nil {
                firstSeen[key] = seenOrder
                seenOrder += 1
            }
        }
        func pushUnique(_ list: inout [String], _ value: String) {
            if !list.contains(value) { list.append(value) }
        }

        var editedPaths: [String] = []
        var editPathless = 0
        var editCalls = 0
        var createdPaths: [String] = []
        var createPathless = 0
        var createCalls = 0
        var readPaths: [String] = []
        var readPathless = 0
        var readCalls = 0
        var grepCount = 0
        var globCount = 0
        var webSearchCount = 0
        var commandCount = 0
        var subagentCount = 0
        var mcpServers: [String] = []
        var mcpCallCount = 0
        var otherToolCount = 0

        for tc in toolCalls {
            if tc.status == .denied { deniedCount += 1 }
            switch tc.detail {
            case let .fileEdit(path, unifiedDiff):
                let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                if OrbitStageParityLogic.isFileCreate(summaryTitle: tc.summaryTitle, unifiedDiff: unifiedDiff) {
                    markSeen("create")
                    createCalls += 1
                    if cleanPath.isEmpty { createPathless += 1 } else { pushUnique(&createdPaths, cleanPath) }
                } else {
                    markSeen("edit")
                    editCalls += 1
                    if cleanPath.isEmpty { editPathless += 1 } else { pushUnique(&editedPaths, cleanPath) }
                }
            case let .fileRead(path, _, _):
                markSeen("explore")
                readCalls += 1
                let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleanPath.isEmpty { readPathless += 1 } else { pushUnique(&readPaths, cleanPath) }
            case let .search(query, _):
                switch OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: tc.summaryTitle) {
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

        if deniedCount == toolCalls.count {
            return (OrbitL10n.tr("You declined"), true, false)
        }

        struct Bucket {
            let label: String
            let tier: Int
            let rawCallCount: Int
            let firstOrder: Int
        }

        let isSoleCategory = firstSeen.count == 1
        var buckets: [Bucket] = []

        let editedFileCount = editedPaths.count + editPathless
        if editedFileCount > 0 {
            let soleName = isSoleCategory && editedPaths.count == 1
                ? OrbitStageParityLogic.basenameOfPath(editedPaths[0])
                : ""
            let lbl = !soleName.isEmpty
                ? OrbitL10n.fmt("Edited %@", soleName)
                : (editedFileCount == 1 ? OrbitL10n.tr("Edited a file") : OrbitL10n.tr("Edited files"))
            buckets.append(Bucket(label: lbl, tier: 1, rawCallCount: editCalls, firstOrder: firstSeen["edit"] ?? 0))
        }

        let createdFileCount = createdPaths.count + createPathless
        if createdFileCount > 0 {
            let soleName = isSoleCategory && createdPaths.count == 1
                ? OrbitStageParityLogic.basenameOfPath(createdPaths[0])
                : ""
            let lbl = !soleName.isEmpty
                ? OrbitL10n.fmt("Created %@", soleName)
                : (createdFileCount == 1 ? OrbitL10n.tr("Created a file") : OrbitL10n.tr("Created files"))
            buckets.append(Bucket(label: lbl, tier: 1, rawCallCount: createCalls, firstOrder: firstSeen["create"] ?? 0))
        }

        if subagentCount > 0 {
            let lbl = subagentCount == 1 ? OrbitL10n.tr("Ran an agent") : OrbitL10n.tr("Ran agents")
            buckets.append(Bucket(label: lbl, tier: 2, rawCallCount: subagentCount, firstOrder: firstSeen["subagent"] ?? 0))
        }

        if !mcpServers.isEmpty {
            let lbl = mcpServers.count == 1
                ? OrbitL10n.fmt("Used %@ integration", mcpServers[0])
                : OrbitL10n.tr("Used integrations")
            buckets.append(Bucket(label: lbl, tier: 2, rawCallCount: mcpCallCount, firstOrder: firstSeen["mcp"] ?? 0))
        }

        let readFileCount = readPaths.count + readPathless
        if readFileCount > 0 || grepCount > 0 || globCount > 0 {
            let exploreCalls = readCalls + grepCount + globCount
            let exploreLabel: String
            if readFileCount > 0 {
                let soleName = isSoleCategory && readPaths.count == 1 && grepCount == 0 && globCount == 0
                    ? OrbitStageParityLogic.basenameOfPath(readPaths[0])
                    : ""
                if !soleName.isEmpty {
                    exploreLabel = OrbitL10n.fmt("Read %@", soleName)
                } else if readFileCount == 1 && grepCount == 0 && globCount == 0 {
                    exploreLabel = OrbitL10n.tr("Read a file")
                } else {
                    exploreLabel = OrbitL10n.tr("Read files")
                }
            } else if grepCount > 0 {
                exploreLabel = OrbitL10n.tr("Searched files")
            } else {
                exploreLabel = OrbitL10n.tr("Looked for files")
            }
            buckets.append(Bucket(label: exploreLabel, tier: 3, rawCallCount: exploreCalls, firstOrder: firstSeen["explore"] ?? 0))
        }

        if webSearchCount > 0 {
            buckets.append(Bucket(label: OrbitL10n.tr("Searched the web"), tier: 3, rawCallCount: webSearchCount, firstOrder: firstSeen["search_web"] ?? 0))
        }

        if commandCount > 0 {
            let lbl = commandCount == 1 ? OrbitL10n.tr("Ran a command") : OrbitL10n.tr("Ran commands")
            buckets.append(Bucket(label: lbl, tier: 4, rawCallCount: commandCount, firstOrder: firstSeen["shell"] ?? 0))
        }

        if otherToolCount > 0 {
            let lbl = otherToolCount == 1 ? OrbitL10n.tr("Used a tool") : OrbitL10n.tr("Used tools")
            buckets.append(Bucket(label: lbl, tier: 4, rawCallCount: otherToolCount, firstOrder: firstSeen["other"] ?? 0))
        }

        buckets.sort { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.rawCallCount != b.rawCallCount { return a.rawCallCount > b.rawCallCount }
            return a.firstOrder < b.firstOrder
        }

        let isEnglish = OrbitL10n.isEnglish
        let joined = buckets.enumerated().map { idx, bucket -> String in
            if idx == 0 || !isEnglish || bucket.label.isEmpty {
                return bucket.label
            }
            return bucket.label.prefix(1).lowercased() + bucket.label.dropFirst()
        }.joined(separator: isEnglish ? ", " : "、")

        return (joined.isEmpty ? OrbitL10n.tr("Used tools") : joined, false, false)
    }

    private static func summarizeSingleToolCall(_ tc: WorkToolCallInfo) -> (String, Bool) {
        if tc.status == .denied {
            if case .shell = tc.detail {
                return (OrbitL10n.tr("Stopped running the command"), true)
            }
            return (OrbitL10n.tr("You declined"), true)
        }
        let failed = tc.status == .failed
        func withFailed(_ base: String) -> (String, Bool) {
            failed ? (OrbitL10n.fmt("%@ (failed)", base), true) : (base, false)
        }

        switch tc.detail {
        case let .fileRead(path, _, _):
            let name = OrbitStageParityLogic.basenameOfPath(path)
            return withFailed(name.isEmpty ? OrbitL10n.tr("Read a file") : OrbitL10n.fmt("Read %@", name))
        case let .fileEdit(path, unifiedDiff):
            let isCreate = OrbitStageParityLogic.isFileCreate(summaryTitle: tc.summaryTitle, unifiedDiff: unifiedDiff)
            let name = OrbitStageParityLogic.basenameOfPath(path)
            if name.isEmpty {
                return withFailed(isCreate ? OrbitL10n.tr("Created a file") : OrbitL10n.tr("Edited a file"))
            }
            return withFailed(isCreate ? OrbitL10n.fmt("Created %@", name) : OrbitL10n.fmt("Edited %@", name))
        case let .search(query, _):
            switch OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: tc.summaryTitle) {
            case .web:
                return failed ? (OrbitL10n.tr("Failed to search the web"), true) : (OrbitL10n.tr("Searched the web"), false)
            case .glob:
                return withFailed(OrbitL10n.tr("Looked for files"))
            case .grep:
                return withFailed(OrbitL10n.tr("Searched files"))
            }
        case .shell:
            return failed ? (OrbitL10n.tr("Command failed"), true) : (OrbitL10n.tr("Ran a command"), false)
        case .subagent:
            return withFailed(OrbitL10n.tr("Ran an agent"))
        case let .generic(toolName, argumentsJson):
            if let parsedTimer = OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                return withFailed(formatTimerToolLabel(parsedTimer))
            }
            if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                let lbl = failed
                    ? OrbitL10n.tr("Subagent wait failed")
                    : (waitCount <= 1
                        ? OrbitL10n.tr("Waited for subagent")
                        : OrbitL10n.fmt("Waited for %d subagents", waitCount))
                return (lbl, failed)
            }
            let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
            if let server = parsed.serverName, !server.isEmpty {
                return withFailed(OrbitL10n.fmt("Used %@ integration", server))
            }
            if !parsed.displayLabel.isEmpty && parsed.displayLabel != "Tool" {
                return withFailed(OrbitL10n.fmt("Used %@", parsed.displayLabel))
            }
            return failed ? (OrbitL10n.tr("Failed"), true) : (OrbitL10n.tr("Used a tool"), false)
        }
    }

    /// Mirrors Desktop `describeToolStep`: consumes Rust core's precomputed descriptor verbatim in English
    /// (except structured timer tools), and formats localized verbs/meta in non-English locales.
    static func localizedToolStep(
        status: FfiToolStatus,
        isRunning: Bool,
        isFailed: Bool,
        isDenied: Bool,
        summaryTitle: String,
        detail: FfiToolCallDetail,
        descriptor: FfiToolStepDescriptor?,
        cwd: String
    ) -> (verb: String, target: String, secondaryMeta: String?) {
        if OrbitL10n.isEnglish, let descriptor, descriptor.iconKind != .timer {
            return (descriptor.verb, descriptor.target, descriptor.secondaryMeta)
        }

        switch detail {
        case let .fileRead(path, startLine, endLine):
            let rel: String = {
                if let dTarget = descriptor?.target, !dTarget.isEmpty, dTarget != "file" {
                    return dTarget
                }
                let stripped = OrbitFormatters.stripWorkspacePrefix(path, cwd: cwd)
                return stripped.isEmpty ? OrbitL10n.tr("stage.file", defaultValue: "file") : stripped
            }()
            let range: String? = {
                if let s = startLine, let e = endLine, s > 0, e > 0 {
                    return "L\(s)–\(e)"
                }
                if let s = startLine, s > 0 {
                    return OrbitL10n.fmt("from L%d", Int(s))
                }
                return nil
            }()
            let verb: String
            if isDenied {
                verb = OrbitL10n.tr("Declined read")
            } else if isFailed {
                verb = OrbitL10n.tr("Couldn't read")
            } else if isRunning {
                verb = OrbitL10n.tr("Reading")
            } else {
                verb = OrbitL10n.tr("overview.fileActionRead", defaultValue: "Read")
            }
            return (verb, rel, range)

        case let .fileEdit(path, unifiedDiff):
            let isCreate = descriptor?.kind == .fileCreate
                || OrbitStageParityLogic.isFileCreate(summaryTitle: summaryTitle, unifiedDiff: unifiedDiff)
            let rel: String = {
                if let dTarget = descriptor?.target, !dTarget.isEmpty, dTarget != "file" {
                    return dTarget
                }
                let stripped = OrbitFormatters.stripWorkspacePrefix(path, cwd: cwd)
                return stripped.isEmpty ? OrbitL10n.tr("stage.file", defaultValue: "file") : stripped
            }()
            let verb: String
            if isDenied {
                verb = OrbitL10n.tr("Declined edit")
            } else if isFailed {
                verb = isCreate ? OrbitL10n.tr("Failed to create") : OrbitL10n.tr("Failed to edit")
            } else if isRunning {
                verb = isCreate ? OrbitL10n.tr("Creating") : OrbitL10n.tr("Editing")
            } else {
                verb = isCreate
                    ? OrbitL10n.tr("overview.fileActionCreated", defaultValue: "Created")
                    : OrbitL10n.tr("overview.fileActionEdited", defaultValue: "Edited")
            }
            return (verb, rel, nil)

        case let .search(query, scope):
            let sub = OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: summaryTitle)
            let verb: String
            switch sub {
            case .web:
                verb = isFailed
                    ? OrbitL10n.tr("Failed to search the web")
                    : (isRunning ? OrbitL10n.tr("Searching the web") : OrbitL10n.tr("Searched the web"))
            case .glob:
                verb = isFailed
                    ? OrbitL10n.tr("Failed to find files")
                    : (isRunning ? OrbitL10n.tr("Looking for files") : OrbitL10n.tr("Looked for files"))
            case .grep:
                verb = isFailed
                    ? OrbitL10n.tr("Search failed")
                    : (isRunning ? OrbitL10n.tr("Searching") : OrbitL10n.tr("Searched"))
            }
            let scopeMeta: String? = {
                guard let scope = scope?.trimmingCharacters(in: .whitespacesAndNewlines), !scope.isEmpty else {
                    return nil
                }
                let rel = OrbitFormatters.stripWorkspacePrefix(scope, cwd: cwd)
                return rel.isEmpty ? nil : OrbitL10n.fmt("in %@", rel)
            }()
            return (verb, query, scopeMeta)

        case let .shell(command, _, _, _):
            let verb: String
            if isDenied {
                verb = OrbitL10n.tr("Stopped running the command")
            } else if isFailed {
                verb = OrbitL10n.tr("Command failed")
            } else if isRunning {
                verb = OrbitL10n.tr("Running")
            } else {
                verb = OrbitL10n.tr("Ran")
            }
            let target = command.isEmpty ? OrbitL10n.tr("command") : command
            return (verb, target, nil)

        case let .subagent(_, role, promptPreview):
            let verb: String
            if isDenied {
                verb = OrbitL10n.tr("Stopped subagent")
            } else if isFailed {
                verb = OrbitL10n.tr("Subagent failed")
            } else if isRunning {
                verb = OrbitL10n.tr("Running subagent")
            } else {
                verb = OrbitL10n.tr("Ran subagent")
            }
            let target = !role.isEmpty ? role : promptPreview
            return (verb, target, nil)

        case let .generic(toolName, argumentsJson):
            if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                let verb: String
                if isDenied {
                    verb = OrbitL10n.tr("Canceled subagent wait")
                } else if isFailed {
                    verb = OrbitL10n.tr("Subagent wait failed")
                } else if isRunning {
                    verb = waitCount <= 1
                        ? OrbitL10n.tr("Waiting for subagent")
                        : OrbitL10n.fmt("Waiting for %d subagents", waitCount)
                } else {
                    verb = waitCount <= 1
                        ? OrbitL10n.tr("Waited for subagent")
                        : OrbitL10n.fmt("Waited for %d subagents", waitCount)
                }
                return (verb, "", nil)
            }

            if let parsedTimer = OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                let base = formatTimerToolLabel(parsedTimer)
                let verb: String
                if isDenied {
                    verb = OrbitL10n.fmt("Declined %@", base)
                } else if isFailed {
                    verb = OrbitL10n.fmt("%@ failed", base)
                } else {
                    verb = base
                }
                return (verb, "", nil)
            }

            let trimmedTool = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedToolKey = trimmedTool
                .lowercased()
                .replacingOccurrences(of: "default_api:", with: "")
                .replacingOccurrences(of: "-", with: "_")
            if normalizedToolKey == "update_steps"
                || normalizedToolKey == "todowrite"
                || normalizedToolKey == "todo_write"
                || normalizedToolKey == "update_plan"
                || summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Run update steps") == .orderedSame {
                let verb: String
                if isDenied {
                    verb = OrbitL10n.tr("Declined plan update")
                } else if isFailed {
                    verb = OrbitL10n.tr("Plan update failed")
                } else if isRunning {
                    verb = OrbitL10n.tr("Updating steps")
                } else {
                    verb = OrbitL10n.tr("Updated steps")
                }
                return (verb, "", nil)
            }

            let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
            let rawTitle = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let target: String = {
                if !rawTitle.isEmpty,
                   rawTitle.caseInsensitiveCompare(trimmedTool) != .orderedSame,
                   rawTitle.caseInsensitiveCompare(parsed.displayLabel) != .orderedSame {
                    return rawTitle
                }
                return ""
            }()
            let tool = trimmedTool.isEmpty ? OrbitL10n.tr("Tool") : parsed.displayLabel
            let verb: String
            if isDenied {
                verb = OrbitL10n.fmt("Declined %@", tool)
            } else if isFailed {
                verb = OrbitL10n.fmt("%@ failed", tool)
            } else {
                verb = tool
            }
            return (verb, target, nil)
        }
    }
}
