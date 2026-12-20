import Foundation
import OrbitAppleDesign

// MARK: - Tool Step Resolution, Unified Diff Fallback, Activity Wave & In-Stage Find

extension OrbitMacStageLogic {
    public static func resolveToolStep(
        status: FfiToolStatus,
        summaryTitle: String,
        detail: FfiToolCallDetail,
        descriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile],
        cwd: String
    ) -> OrbitStageResolvedToolStep {
        if let descriptor {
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

        let isRunning = status == .running
        let isFailed = status == .failed
        let isDenied = status == .denied

        switch detail {
        case let .shell(command, _, exitCode, outputPreview):
            let cleanCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
            return OrbitStageResolvedToolStep(
                kind: .shell,
                iconKind: .shell,
                verb: isRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Ran"),
                target: cleanCmd.isEmpty ? summaryTitle : cleanCmd,
                secondaryMeta: nil,
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: exitCode,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: !cleanCmd.isEmpty || !(outputPreview?.isEmpty ?? true)
            )
        case let .fileRead(path, startLine, endLine):
            let rangeMeta: String? = {
                if let startLine, let endLine { return "L\(startLine)–\(endLine)" }
                if let startLine { return "L\(startLine)" }
                return nil
            }()
            return OrbitStageResolvedToolStep(
                kind: .fileRead,
                iconKind: .fileRead,
                verb: isRunning ? OrbitL10n.tr("Reading") : OrbitL10n.tr("Read"),
                target: stripWorkspacePrefix(path, cwd: cwd),
                secondaryMeta: rangeMeta,
                openPath: path,
                additions: 0,
                deletions: 0,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: false
            )
        case let .fileEdit(path, unifiedDiff):
            let isCreate = summaryTitle.lowercased().hasPrefix("create")
                || (unifiedDiff?.contains("--- /dev/null") ?? false)
            let additions = diffFiles.reduce(UInt32(0)) { $0 + $1.additions }
            let deletions = diffFiles.reduce(UInt32(0)) { $0 + $1.deletions }
            let hasDiff = !(diffFiles.first?.lines.isEmpty ?? true)
                || !(unifiedDiff?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return OrbitStageResolvedToolStep(
                kind: isCreate ? .fileCreate : .fileEdit,
                iconKind: isCreate ? .fileCreate : .fileEdit,
                verb: isCreate
                    ? (isRunning ? OrbitL10n.tr("Creating") : OrbitL10n.tr("Created"))
                    : (isRunning ? OrbitL10n.tr("Editing") : OrbitL10n.tr("Edited")),
                target: stripWorkspacePrefix(path, cwd: cwd),
                secondaryMeta: nil,
                openPath: path,
                additions: additions,
                deletions: deletions,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: hasDiff
            )
        case let .search(query, scope):
            return OrbitStageResolvedToolStep(
                kind: .search,
                iconKind: .searchText,
                verb: isRunning ? OrbitL10n.tr("Searching") : OrbitL10n.tr("Searched"),
                target: query.isEmpty ? summaryTitle : query,
                secondaryMeta: scope.map { stripWorkspacePrefix($0, cwd: cwd) },
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: false
            )
        case let .subagent(_, role, promptPreview):
            return OrbitStageResolvedToolStep(
                kind: .subagent,
                iconKind: .subagent,
                verb: OrbitL10n.tr("Subagent"),
                target: role.isEmpty ? summaryTitle : role,
                secondaryMeta: nil,
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: !promptPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        case let .generic(toolName, argumentsJson):
            let trimmedArgs = argumentsJson.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasArgs = !trimmedArgs.isEmpty && trimmedArgs != "{}" && trimmedArgs != "null"
            return OrbitStageResolvedToolStep(
                kind: .generic,
                iconKind: .generic,
                verb: summaryTitle.isEmpty ? toolName : summaryTitle,
                target: "",
                secondaryMeta: nil,
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: hasArgs
            )
        }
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
                    ? OrbitL10n.tr("1 subagent working")
                    : OrbitL10n.fmt("%d subagents working", runningSubagentCount)
            )
        }
        if runningBackgroundTaskCount > 0 {
            parts.append(
                runningBackgroundTaskCount == 1
                    ? OrbitL10n.tr("1 background task running")
                    : OrbitL10n.fmt("%d background tasks running", runningBackgroundTaskCount)
            )
        }
        if armedTimerCount > 0 {
            parts.append(
                armedTimerCount == 1
                    ? OrbitL10n.tr("1 timer armed")
                    : OrbitL10n.fmt("%d timers armed", armedTimerCount)
            )
        }
        if hasActiveGoal && parts.isEmpty {
            parts.append(OrbitL10n.tr("Goal mode active"))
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
            if count < cap, let agentMsg = turn.agentMessage {
                scan(extractPromptPresentation(from: agentMsg).cleanText)
            }
            if count < cap {
                for seg in resolvedSegments(for: turn) {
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
                        if case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, cleanText, _, _) = item {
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
