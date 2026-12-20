import Foundation

// MARK: - Pre-Indexed `/` Slash & Workspace File Completion Ranker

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

    static func topKScore(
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
