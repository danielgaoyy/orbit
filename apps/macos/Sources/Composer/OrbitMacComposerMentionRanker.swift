import Foundation

// MARK: - 10-Kind `@` Mention Candidate Conversion & Rich Local Context Index Builders

extension OrbitComposerCompletionRanker {
    /// Converts a Rust `FfiMentionCandidate` into a semantic `OrbitComposerCompletionItem`.
    public static func completionItem(from candidate: FfiMentionCandidate) -> OrbitComposerCompletionItem {
        let kind: OrbitComposerCompletionItemKind
        let iconName: String
        let badge: String?
        let title: String
        let subtitle: String
        let keepsOpen: Bool
        let isBroadcast = candidate.tokenLabel == "@all"

        switch candidate.kind.lowercased() {
        case "file":
            kind = .file
            let path = candidate.filePath.isEmpty ? candidate.title : candidate.filePath
            let base = (path as NSString).lastPathComponent
            let dir = (path as NSString).deletingLastPathComponent
            title = base.isEmpty ? path : base
            subtitle = (dir.isEmpty || dir == ".") ? candidate.subtitle : dir
            iconName = semanticFileSymbol(for: title)
            badge = candidate.gitStatus.isEmpty ? "File" : candidate.gitStatus
            keepsOpen = false
        case "folder":
            kind = .folder
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "folder"
            badge = OrbitL10n.tr("composer.mentionBadgeFolder", defaultValue: "Folder")
            keepsOpen = false
        case "folder_hint":
            kind = .folderHint
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionFolderDesc", defaultValue: "Workspace folder tree")
                : candidate.subtitle
            iconName = "folder.badge.gearshape"
            badge = OrbitL10n.tr("composer.mentionBadgeFolder", defaultValue: "Folder")
            keepsOpen = true
        case "code_symbol":
            kind = .codeSymbol
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "chevron.left.forwardslash.chevron.right"
            badge = "Symbol"
            keepsOpen = false
        case "workspace_peer":
            kind = .agentHandle
            title = candidate.title
            subtitle = isBroadcast
                ? OrbitL10n.tr("composer.mentionBroadcastDesc", defaultValue: "Broadcast to all peers in this group")
                : candidate.subtitle
            iconName = isBroadcast ? "person.2" : "at"
            badge = isBroadcast
                ? OrbitL10n.tr("composer.mentionBadgeBroadcast", defaultValue: "Broadcast")
                : OrbitL10n.tr("composer.mentionBadgePeer", defaultValue: "Peer")
            keepsOpen = false
        case "subagent":
            kind = .subagent
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "cpu"
            badge = "Subagent"
            keepsOpen = false
        case "artifact":
            kind = .artifact
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "square.stack.3d.up"
            badge = "Artifact"
            keepsOpen = false
        case "git_branch", "branch":
            kind = .gitBranch
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "arrow.triangle.branch"
            badge = "Branch"
            keepsOpen = false
        case "git_commit", "commit":
            kind = .gitCommit
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "point.3.connected.trianglepath.dotted"
            badge = "Commit"
            keepsOpen = false
        case "path_rule":
            kind = .pathRule
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "book.closed"
            badge = candidate.gitStatus.isEmpty
                ? OrbitL10n.tr("composer.mentionBadgeRule", defaultValue: "Rule")
                : candidate.gitStatus
            keepsOpen = false
        case "pr":
            kind = .pullRequest
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionPrDesc", defaultValue: "Active GitHub Pull Request")
                : candidate.subtitle
            iconName = "arrow.triangle.pull"
            badge = OrbitL10n.tr("composer.mentionBadgePr", defaultValue: "PR")
            keepsOpen = false
        case "web":
            kind = .web
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "globe"
            badge = candidate.gitStatus.isEmpty
                ? OrbitL10n.tr("composer.mentionBadgeWeb", defaultValue: "Web")
                : candidate.gitStatus
            keepsOpen = false
        case "web_hint":
            kind = .webHint
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionWebDesc", defaultValue: "Reference an https:// URL")
                : candidate.subtitle
            iconName = "globe"
            badge = OrbitL10n.tr("composer.mentionBadgeWeb", defaultValue: "Web")
            keepsOpen = true
        case "git_diff":
            kind = .gitDiff
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionWorkingDiffDesc", defaultValue: "Uncommitted workspace changes")
                : candidate.subtitle
            iconName = "arrow.left.arrow.right.square"
            badge = "Diff"
            keepsOpen = false
        case "staged", "git_staged_diff":
            kind = .gitStagedDiff
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionStagedDiffDesc", defaultValue: "Git staged changes")
                : candidate.subtitle
            iconName = "doc.badge.plus"
            badge = "Staged"
            keepsOpen = false
        case "terminal", "terminal_output":
            kind = .terminalOutput
            title = candidate.title
            subtitle = candidate.subtitle.isEmpty
                ? OrbitL10n.tr("composer.mentionTerminalDesc", defaultValue: "Recent active terminal output")
                : candidate.subtitle
            iconName = "apple.terminal"
            badge = "Terminal"
            keepsOpen = false
        case "skill":
            kind = .skill
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "sparkles"
            badge = OrbitL10n.tr("composer.slashBadgeSkill", defaultValue: "Skill")
            keepsOpen = false
        default:
            kind = .generic
            title = candidate.title
            subtitle = candidate.subtitle
            iconName = "at"
            badge = candidate.gitStatus.isEmpty ? nil : candidate.gitStatus
            keepsOpen = false
        }

        let insertion = candidate.tokenLabel.isEmpty ? "@\(candidate.filePath)" : candidate.tokenLabel
        return OrbitComposerCompletionItem(
            id: "rust:\(candidate.key)",
            trigger: .at,
            title: title,
            subtitle: subtitle,
            badge: badge,
            iconName: iconName,
            insertionText: insertion,
            kind: kind,
            filePath: candidate.filePath.isEmpty ? nil : candidate.filePath,
            gitStatus: candidate.gitStatus.isEmpty ? nil : candidate.gitStatus,
            isBroadcast: isBroadcast,
            keepsMenuOpenOnSelect: keepsOpen
        )
    }

    /// Converts a Rust `WorkspaceSymbolEntry` into a disambiguated `.codeSymbol` completion item.
    public static func completionItem(
        fromSymbol entry: OrbitWorkspaceSymbolSearchResponse.Entry,
        existingInlineMentions: [OrbitInlineMentionTarget],
        currentDraftText: String
    ) -> OrbitComposerCompletionItem {
        let target = OrbitSymbolMentionTarget(
            symbolName: entry.name,
            path: entry.path,
            startLine: entry.startLine,
            container: entry.container
        )
        let token = OrbitSymbolMentionsLogic.resolveDisambiguatedSymbolToken(
            target: target,
            existingInline: existingInlineMentions,
            currentDraft: currentDraftText
        )
        let lineBadge: String = {
            if entry.endLine > entry.startLine {
                return "L\(entry.startLine)-\(entry.endLine)"
            }
            return "L\(max(1, entry.startLine))"
        }()
        let locSubtitle = entry.path.isEmpty ? lineBadge : "\(entry.path):L\(max(1, entry.startLine))"
        return OrbitComposerCompletionItem(
            id: "sym:\(entry.path):\(entry.startLine):\(entry.name)",
            trigger: .at,
            title: entry.name,
            subtitle: locSubtitle,
            badge: lineBadge,
            iconName: "chevron.left.forwardslash.chevron.right",
            insertionText: token,
            kind: .codeSymbol,
            filePath: entry.path,
            symbolKind: entry.kind,
            symbolContainer: entry.container,
            startLine: entry.startLine,
            endLine: entry.endLine,
            symbolSignature: entry.signature,
            language: entry.language
        )
    }

    /// Builds rich local `@` mention entries covering Subagents, Artifacts, Git Branch, Git Commits/Diffs,
    /// Terminal Output, Folders, and Skills so all 10 mention kinds work even offline or pre-FFI.
    public static func buildRichMentionContextIndex(
        _ context: OrbitComposerRichMentionContext,
        folderEntries: [OrbitComposerIndexedItem]
    ) -> [OrbitComposerIndexedItem] {
        var entries: [OrbitComposerIndexedItem] = []

        // 1. Subagents
        for sub in context.subagents {
            let statusText: String = {
                switch sub.status {
                case .running: return "Running"
                case .completed: return "Completed"
                case .failed: return "Failed"
                case .canceled: return "Canceled"
                }
            }()
            let slug = sub.subagentId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty else { continue }
            let subDetail = [sub.subtitle, statusText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "subagent:\(slug)",
                        trigger: .at,
                        title: sub.title.isEmpty ? "@subagent:\(slug)" : sub.title,
                        subtitle: subDetail,
                        badge: "Subagent",
                        iconName: "cpu",
                        insertionText: "@subagent:\(slug)",
                        kind: .subagent,
                        filePath: slug,
                        searchKeywords: ["subagent", slug, sub.title]
                    )
                )
            )
        }

        // 2. Artifacts
        for artifact in context.artifacts.prefix(16) {
            let kindLabel: String = {
                switch artifact.kind {
                case .markdown: return "Markdown"
                case .html: return "HTML"
                case .code: return artifact.language ?? "Code"
                case .svg: return "SVG"
                case .mermaid: return "Mermaid"
                case .mcpApp: return "MCP App"
                }
            }()
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "artifact:\(artifact.artifactId)",
                        trigger: .at,
                        title: artifact.title,
                        subtitle: "\(kindLabel) · v\(artifact.version)",
                        badge: "Artifact",
                        iconName: "square.stack.3d.up",
                        insertionText: "@artifact:\(artifact.artifactId)",
                        kind: .artifact,
                        filePath: artifact.artifactId,
                        searchKeywords: ["artifact", artifact.title, kindLabel]
                    )
                )
            )
        }

        // 3. Git Branch
        if let branch = context.activeBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
            let upstream = context.gitReview?.upstream.flatMap { $0.isEmpty ? nil : "→ \($0)" } ?? "Current branch"
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "branch:\(branch)",
                        trigger: .at,
                        title: branch,
                        subtitle: upstream,
                        badge: "Branch",
                        iconName: "arrow.triangle.branch",
                        insertionText: "@branch:\(branch)",
                        kind: .gitBranch,
                        filePath: branch,
                        searchKeywords: ["branch", "git", branch]
                    )
                )
            )
        }

        // 4. Git Diff / Staged Diff / Commit / PR builtins
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:working-diff",
                    trigger: .at,
                    title: "@working-diff",
                    subtitle: OrbitL10n.tr("composer.mentionWorkingDiffDesc", defaultValue: "Uncommitted workspace changes"),
                    badge: "Diff",
                    iconName: "arrow.left.arrow.right.square",
                    insertionText: "@working-diff",
                    kind: .gitDiff,
                    searchKeywords: ["diff", "git", "working", "changes"]
                )
            )
        )
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:staged-diff",
                    trigger: .at,
                    title: "@staged-diff",
                    subtitle: OrbitL10n.tr("composer.mentionStagedDiffDesc", defaultValue: "Git staged changes"),
                    badge: "Staged",
                    iconName: "doc.badge.plus",
                    insertionText: "@staged-diff",
                    kind: .gitStagedDiff,
                    searchKeywords: ["staged", "diff", "git"]
                )
            )
        )
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:git-commit",
                    trigger: .at,
                    title: "@commit:HEAD",
                    subtitle: OrbitL10n.tr("Latest commit diff & metadata"),
                    badge: "Commit",
                    iconName: "point.3.connected.trianglepath.dotted",
                    insertionText: "@commit:HEAD",
                    kind: .gitCommit,
                    filePath: "HEAD",
                    searchKeywords: ["commit", "head", "git"]
                )
            )
        )
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:pr",
                    trigger: .at,
                    title: "@pr",
                    subtitle: OrbitL10n.tr("composer.mentionPrDesc", defaultValue: "Active GitHub Pull Request"),
                    badge: OrbitL10n.tr("composer.mentionBadgePr", defaultValue: "PR"),
                    iconName: "arrow.triangle.pull",
                    insertionText: "@pr",
                    kind: .pullRequest,
                    searchKeywords: ["pr", "pull", "github"]
                )
            )
        )

        // 5. Terminal Output (preferring active terminal tab & slot metadata)
        entries.append(OrbitComposerIndexedItem(item: makeTerminalCompletionItem(from: context)))

        // 6. Folder Hint + Workspace Folders
        entries.append(
            OrbitComposerIndexedItem(
                item: OrbitComposerCompletionItem(
                    id: "builtin:folder-hint",
                    trigger: .at,
                    title: "@folder",
                    subtitle: OrbitL10n.tr("composer.mentionFolderDesc", defaultValue: "Workspace folder tree"),
                    badge: OrbitL10n.tr("composer.mentionBadgeFolder", defaultValue: "Folder"),
                    iconName: "folder.badge.gearshape",
                    insertionText: "@folder:",
                    kind: .folderHint,
                    searchKeywords: ["folder", "dir", "directory", "tree"],
                    keepsMenuOpenOnSelect: true
                )
            )
        )
        entries.append(contentsOf: folderEntries.prefix(64))

        // 7. Managed Skills via `@skill:<slug>`
        for skill in context.managedSkills where skill.enabled && !skill.isCommand {
            let slug = skill.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty else { continue }
            entries.append(
                OrbitComposerIndexedItem(
                    item: OrbitComposerCompletionItem(
                        id: "at-skill:\(slug)",
                        trigger: .at,
                        title: "@skill:\(slug)",
                        subtitle: skill.description.isEmpty ? skill.name : skill.description,
                        badge: OrbitL10n.tr("composer.slashBadgeSkill", defaultValue: "Skill"),
                        iconName: "sparkles",
                        insertionText: "@skill:\(slug)",
                        kind: .skill,
                        isSkill: true,
                        filePath: skill.path,
                        searchKeywords: ["skill", slug, skill.name] + skill.triggers
                    )
                )
            )
        }

        return entries
    }

    static func makeTerminalCompletionItem(
        from context: OrbitComposerRichMentionContext
    ) -> OrbitComposerCompletionItem {
        let matchedTerminal: FfiTerminalSummary? = {
            if let activeId = context.activeTerminalId, !activeId.isEmpty,
               let exact = context.terminals.first(where: { $0.terminalId == activeId }) {
                return exact
            }
            return context.terminals.first
        }()
        let cleanTabTitle = matchedTerminal?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let slotNum: Int? = {
            if context.activeTerminalSlot > 0 { return Int(context.activeTerminalSlot) }
            if let tid = matchedTerminal?.terminalId ?? context.activeTerminalId,
               tid.hasPrefix("slot-"),
               let parsed = Int(tid.dropFirst(5)),
               parsed > 0 {
                return parsed
            }
            return nil
        }()
        let terminalRefPath: String? = matchedTerminal?.terminalId
            ?? context.activeTerminalId
            ?? slotNum.map { "slot-\($0)" }
        let subtitle: String = {
            if !cleanTabTitle.isEmpty {
                let cwd = matchedTerminal?.cwd ?? ""
                return cwd.isEmpty ? cleanTabTitle : "\(cleanTabTitle) · \(cwd)"
            }
            if let slotNum {
                return "Terminal \(slotNum)"
            }
            return OrbitL10n.tr("composer.mentionTerminalDesc", defaultValue: "Recent active terminal output")
        }()
        let badge = slotNum.map { "Slot \($0)" } ?? "Terminal"
        return OrbitComposerCompletionItem(
            id: "builtin:terminal",
            trigger: .at,
            title: "@terminal",
            subtitle: subtitle,
            badge: badge,
            iconName: "apple.terminal",
            insertionText: "@terminal",
            kind: .terminalOutput,
            filePath: terminalRefPath,
            symbolContainer: cleanTabTitle.isEmpty ? nil : cleanTabTitle,
            startLine: slotNum,
            searchKeywords: cleanTabTitle.isEmpty
                ? ["terminal", "shell", "output"]
                : ["terminal", "shell", "output", cleanTabTitle]
        )
    }

    /// Preserves live active terminal tab title & slot metadata when Rust returns a generic `@terminal` row.
    static func enrichCompletionItem(
        _ item: OrbitComposerCompletionItem,
        with context: OrbitComposerRichMentionContext
    ) -> OrbitComposerCompletionItem {
        guard item.kind == .terminalOutput else { return item }
        let rich = makeTerminalCompletionItem(from: context)
        guard rich.symbolContainer != nil || rich.filePath != nil else { return item }
        return OrbitComposerCompletionItem(
            id: item.id,
            trigger: item.trigger,
            title: item.title,
            subtitle: rich.subtitle,
            badge: rich.badge,
            iconName: item.iconName,
            insertionText: item.insertionText,
            kind: .terminalOutput,
            filePath: rich.filePath,
            symbolContainer: rich.symbolContainer,
            startLine: rich.startLine,
            searchKeywords: rich.searchKeywords
        )
    }

    static func rankRichExtrasOnly(
        query: String,
        context: OrbitComposerRichMentionContext,
        excludingKeys: Set<String>,
        limit: Int
    ) -> [OrbitComposerCompletionItem] {
        guard limit > 0 else { return [] }
        let extraAll = buildRichMentionContextIndex(context, folderEntries: []).filter { entry in
            switch entry.item.kind {
            case .subagent, .artifact, .gitBranch, .gitCommit, .skill:
                return !excludingKeys.contains(entry.item.insertionText)
            default:
                return false
            }
        }
        guard !extraAll.isEmpty else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            return Array(extraAll.prefix(limit).map(\.item))
        }
        return topKScore(groups: [extraAll], query: q, limit: limit)
    }

    static func dedupePreservingOrder(
        _ items: [OrbitComposerCompletionItem],
        limit: Int
    ) -> [OrbitComposerCompletionItem] {
        var seen: Set<String> = []
        var out: [OrbitComposerCompletionItem] = []
        out.reserveCapacity(min(items.count, limit))
        for item in items {
            let dedupeKey = "\(item.kind.rawValue)::\(item.insertionText.lowercased())"
            if seen.insert(dedupeKey).inserted {
                out.append(item)
                if out.count >= limit { break }
            }
        }
        return out
    }
}
