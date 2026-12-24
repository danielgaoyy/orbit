import AppKit
import Foundation
import SwiftUI

// MARK: - Command Palette Session/File Builders, Detached Fuzzy Scoring & Equatable Row Leaf

private struct OrbitScoredWorkspaceFileMatch: Sendable {
    let path: String
    let base: String
    let dirHint: String
    let combinedBadge: String?
    let badgeToneRaw: Int
    let line: Int?
    let titleIndices: [Int]?
    let subtitleIndices: [Int]?
    let score: Int
}

extension OrbitMacCommandPaletteContentView {
    private static let detachedFileScoringThreshold = 2_000

    func buildSessionAndHostRows() -> (
        attention: [OrbitMacPaletteRow],
        conversations: [OrbitMacPaletteRow],
        hosts: [OrbitMacPaletteRow],
        archived: [OrbitMacPaletteRow]
    ) {
        let hosts = store.fleet.hosts
        var hostNameById: [String: String] = Dictionary(minimumCapacity: hosts.count)
        var hostRows: [OrbitMacPaletteRow] = []
        for host in hosts {
            hostNameById[host.hostId] = host.displayName
            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
            let stateText: String = {
                switch host.connectionState {
                case .onlineDirect: return OrbitL10n.tr("Direct")
                case .onlineRelay: return OrbitL10n.tr("Relay")
                case .connectingDirect, .connectingRelay: return OrbitL10n.tr("Connecting")
                case .disconnected: return OrbitL10n.tr("Offline")
                }
            }()
            hostRows.append(
                OrbitMacPaletteRow(
                    id: "host:\(host.hostId)",
                    section: .hosts,
                    title: host.displayName,
                    subtitle: "\(host.hostname) · \(host.agentCount) \(OrbitL10n.tr("sessions"))",
                    keywords: "\(host.hostname) \(host.sshAlias ?? "") host",
                    icon: "desktopcomputer",
                    provider: nil,
                    shortcutHint: nil,
                    badgeText: stateText,
                    badgeTone: isOnline ? (host.connectionState == .onlineRelay ? .info : .success) : .neutral,
                    isAttention: false,
                    markedSnippet: nil,
                    execution: .delegateAction(.selectHost(hostId: host.hostId))
                )
            )
        }

        var attentionRows: [OrbitMacPaletteRow] = []
        var conversationRows: [OrbitMacPaletteRow] = []
        var seenSessions: Set<String> = []

        func appendConversation(_ conv: FfiSidebarConversation, isNeedsAttention: Bool) {
            let agent = conv.agent
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(agent) else { return }
            let dedupKey = "\(conv.hostId)::\(agent.agentId)"
            guard seenSessions.insert(dedupKey).inserted else { return }

            let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: agent.title,
                handle: agent.handle,
                fallback: agent.agentId
            )
            let hostName = hostNameById[conv.hostId] ?? conv.hostId
            let path = OrbitPathLogic.shortPath(agent.cwd)
            let branchSuffix = (agent.worktreeBranch?.isEmpty == false) ? " · \(agent.worktreeBranch ?? "")" : ""
            let subtitle = "\(hostName) · \(path)\(branchSuffix)"
            let badge: String? = {
                if isNeedsAttention || agent.isAwaitingPermission {
                    return agent.attentionLabel ?? OrbitL10n.tr("Approval")
                }
                if agent.isRunningOrAsync {
                    return OrbitL10n.tr("Running")
                }
                return OrbitMacPaletteHelpers.relativeTimestamp(from: agent.updatedAtRfc3339)
            }()
            let tone: OrbitMacPaletteRow.BadgeTone = {
                if isNeedsAttention || agent.isAwaitingPermission { return .warning }
                if agent.isRunningOrAsync { return .success }
                return .neutral
            }()
            let targetSection: OrbitMacPaletteSectionKind = (isNeedsAttention || agent.isAwaitingPermission)
                ? .needsApproval
                : .conversations
            let row = OrbitMacPaletteRow(
                id: "session:\(dedupKey)",
                section: targetSection,
                title: title,
                subtitle: subtitle,
                keywords: "\(hostName) \(agent.cwd) \(agent.handle ?? "") \(agent.providerLabel) \(agent.worktreeBranch ?? "")",
                icon: "bubble.left.and.text.bubble.right",
                provider: agent.provider,
                shortcutHint: nil,
                badgeText: badge,
                badgeTone: tone,
                isAttention: targetSection == .needsApproval,
                markedSnippet: nil,
                execution: .delegateAction(.selectSession(hostId: conv.hostId, agentId: agent.agentId))
            )
            if targetSection == .needsApproval {
                attentionRows.append(row)
            } else {
                conversationRows.append(row)
            }
        }

        if let sidebar = store.fleet.sidebar {
            for conv in sidebar.needsAttention {
                appendConversation(conv, isNeedsAttention: true)
            }
            for conv in sidebar.pinnedConversations {
                appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
            }
            for project in sidebar.projects {
                for conv in project.conversations {
                    appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                }
                for ws in project.workspaces {
                    for conv in ws.conversations {
                        appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                    }
                }
                for conv in project.unclassifiedConversations {
                    appendConversation(conv, isNeedsAttention: conv.agent.isAwaitingPermission)
                }
            }
        }

        // Archived sessions across all hosts
        var archivedRows: [OrbitMacPaletteRow] = []
        var seenArchived: Set<String> = []
        for (hostId, detail) in store.fleet.hostDetailsById {
            let hostName = hostNameById[hostId] ?? detail.host.displayName
            for agent in detail.archivedAgents {
                guard OrbitMacSidebarPresentation.isVisibleArchivedCard(agent) else { continue }
                let key = "\(hostId)::\(agent.agentId)"
                guard seenArchived.insert(key).inserted else { continue }
                let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                    title: agent.title,
                    handle: agent.handle,
                    fallback: agent.agentId
                )
                archivedRows.append(
                    OrbitMacPaletteRow(
                        id: "archived:\(key)",
                        section: .archived,
                        title: title,
                        subtitle: "\(hostName) · \(OrbitPathLogic.shortPath(agent.cwd))",
                        keywords: "archived \(hostName) \(agent.cwd) \(agent.providerLabel)",
                        icon: "archivebox",
                        provider: agent.provider,
                        shortcutHint: nil,
                        badgeText: OrbitL10n.tr("Restore"),
                        badgeTone: .neutral,
                        isAttention: false,
                        markedSnippet: nil,
                        execution: .unarchiveAndOpen(hostId: hostId, agentId: agent.agentId)
                    )
                )
            }
        }

        return (attentionRows, conversationRows, hostRows, archivedRows)
    }

    func buildWorkspaceFileRows(queryBody: String, limit: Int) -> [OrbitMacPaletteRow] {
        let files = OrbitMacPaletteHelpers.resolvedWorkspaceFiles(store: store)
        guard !files.isEmpty else {
            cancelPendingFileScoring()
            return []
        }
        let parsed = OrbitMacPaletteHelpers.parseFileQueryAndLine(queryBody)
        let gitStatus = OrbitMacPaletteHelpers.gitStatusMap(from: store.activeGitReview)
        let quickRecents = OrbitMacPaletteHelpers.loadQuickOpenRecents()
        let shortCwd = OrbitPathLogic.shortPath(store.activeCwd)

        if parsed.query.isEmpty {
            cancelPendingFileScoring()
            // O(N) top-K pick without sorting 10k+ workspace paths on `@MainActor`.
            let topPaths = OrbitMacPaletteHelpers.selectTopEmptyQueryFiles(
                files: files,
                recents: quickRecents,
                gitStatus: gitStatus,
                limit: limit
            )
            return topPaths.map { path in
                let base = OrbitPathLogic.basename(path)
                let bonus = OrbitFuzzyMatcher.paletteRecencyBonus(id: path, recents: quickRecents)
                    + (gitStatus[path] != nil ? 10 : 0)
                return Self.makeWorkspaceFileRow(
                    from: Self.makeScoredFileMatch(
                        path: path,
                        base: base,
                        shortCwd: shortCwd,
                        gitStatus: gitStatus,
                        line: parsed.line,
                        titleIndices: nil,
                        subtitleIndices: nil,
                        score: bonus
                    )
                )
            }
        }

        // Offload large monorepo (>2,000 files) fuzzy scoring off `@MainActor` with generation cancellation.
        if files.count > Self.detachedFileScoringThreshold {
            let cacheKey = "\(limit)|\(queryBody)|\(files.count)|\(store.workspaceFilesVersion)"
            if asyncFileRowsKey == cacheKey {
                return asyncFileRows
            }
            fileScoringTask?.cancel()
            fileScoringGeneration &+= 1
            let generation = fileScoringGeneration
            let filesSnapshot = files
            let parsedQuery = parsed.query
            let parsedLine = parsed.line
            fileScoringTask = Task { @MainActor in
                let matches = await Task.detached(priority: .userInitiated) {
                    Self.scoreWorkspaceFiles(
                        files: filesSnapshot,
                        parsedQuery: parsedQuery,
                        parsedLine: parsedLine,
                        shortCwd: shortCwd,
                        gitStatus: gitStatus,
                        quickRecents: quickRecents,
                        limit: limit
                    )
                }.value
                guard !Task.isCancelled, fileScoringGeneration == generation else { return }
                asyncFileRows = matches.map(Self.makeWorkspaceFileRow(from:))
                asyncFileRowsKey = cacheKey
                rebuildResults(resetSelection: false)
            }
            return asyncFileRows
        }

        cancelPendingFileScoring()
        let matches = Self.scoreWorkspaceFiles(
            files: files,
            parsedQuery: parsed.query,
            parsedLine: parsed.line,
            shortCwd: shortCwd,
            gitStatus: gitStatus,
            quickRecents: quickRecents,
            limit: limit
        )
        return matches.map(Self.makeWorkspaceFileRow(from:))
    }

    private func cancelPendingFileScoring() {
        if fileScoringTask != nil {
            fileScoringTask?.cancel()
            fileScoringTask = nil
            fileScoringGeneration &+= 1
        }
    }

    private nonisolated static func makeScoredFileMatch(
        path: String,
        base: String,
        shortCwd: String,
        gitStatus: [String: String],
        line: Int?,
        titleIndices: [Int]?,
        subtitleIndices: [Int]?,
        score: Int
    ) -> OrbitScoredWorkspaceFileMatch {
        let dir = (path as NSString).deletingLastPathComponent
        let dirHint = (dir.isEmpty || dir == ".") ? shortCwd : dir
        let gitBadge = gitStatus[path]
        let lineBadge = line.map { "L\($0)" }
        let combinedBadge: String? = {
            if let lineBadge, let gitBadge { return "\(lineBadge) · \(gitBadge)" }
            return lineBadge ?? gitBadge
        }()
        let badgeToneRaw: Int = {
            if let gitBadge {
                switch gitBadge.uppercased() {
                case "A", "?", "??": return 2
                case "D": return 3
                case "M", "R": return 1
                default: break
                }
            }
            return line != nil ? 4 : 0
        }()
        return OrbitScoredWorkspaceFileMatch(
            path: path,
            base: base,
            dirHint: dirHint,
            combinedBadge: combinedBadge,
            badgeToneRaw: badgeToneRaw,
            line: line,
            titleIndices: titleIndices,
            subtitleIndices: subtitleIndices,
            score: score
        )
    }

    private nonisolated static func scoreWorkspaceFiles(
        files: [String],
        parsedQuery: String,
        parsedLine: Int?,
        shortCwd: String,
        gitStatus: [String: String],
        quickRecents: [String],
        limit: Int
    ) -> [OrbitScoredWorkspaceFileMatch] {
        var scored: [OrbitScoredWorkspaceFileMatch] = []
        scored.reserveCapacity(min(files.count, limit * 2))

        for (index, path) in files.enumerated() {
            if (index & 0xFF) == 0 && Task.isCancelled {
                return []
            }
            let base = OrbitPathLogic.basename(path)
            let baseMatch = OrbitFuzzyMatcher.fuzzyMatch(query: parsedQuery, target: base)
            let fullMatch = OrbitFuzzyMatcher.fuzzyMatch(query: parsedQuery, target: path)
            guard baseMatch != nil || fullMatch != nil else { continue }

            let dir = (path as NSString).deletingLastPathComponent
            let dirHint = (dir.isEmpty || dir == ".") ? shortCwd : dir
            let dirMatchIndices: [Int]? = {
                guard baseMatch == nil, !dirHint.isEmpty else { return nil }
                return OrbitFuzzyMatcher.fuzzyMatch(query: parsedQuery, target: dirHint)?.indices
            }()
            let exactOrPrefixBoost = OrbitMacPaletteHelpers.titleExactOrPrefixBoost(
                query: parsedQuery,
                title: base,
                isCommand: false
            )
            let bestScore = max((baseMatch?.score ?? -10_000) + 40, fullMatch?.score ?? -10_000)
                + exactOrPrefixBoost
                + OrbitFuzzyMatcher.paletteRecencyBonus(id: path, recents: quickRecents)
            scored.append(
                makeScoredFileMatch(
                    path: path,
                    base: base,
                    shortCwd: shortCwd,
                    gitStatus: gitStatus,
                    line: parsedLine,
                    titleIndices: baseMatch?.indices,
                    subtitleIndices: dirMatchIndices,
                    score: bestScore
                )
            )
        }

        guard !Task.isCancelled else { return [] }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.base.localizedCaseInsensitiveCompare(rhs.base) == .orderedAscending
        }
        return Array(scored.prefix(limit))
    }

    private static func makeWorkspaceFileRow(from match: OrbitScoredWorkspaceFileMatch) -> OrbitMacPaletteRow {
        let badgeTone: OrbitMacPaletteRow.BadgeTone = {
            switch match.badgeToneRaw {
            case 1: return .warning
            case 2: return .success
            case 3: return .danger
            case 4: return .info
            default: return .neutral
            }
        }()
        return OrbitMacPaletteRow(
            id: "file:\(match.path)",
            section: .workspaceFiles,
            title: match.base,
            subtitle: match.dirHint,
            keywords: match.path,
            icon: OrbitMacPaletteHelpers.fileSymbol(for: match.path),
            provider: nil,
            shortcutHint: nil,
            badgeText: match.combinedBadge,
            badgeTone: badgeTone,
            isAttention: false,
            markedSnippet: nil,
            execution: .openWorkspaceFile(path: match.path, line: match.line),
            titleMatchIndices: match.titleIndices,
            subtitleMatchIndices: match.subtitleIndices,
            score: match.score
        )
    }

    func buildMessageRows(query: String) -> [OrbitMacPaletteRow] {
        messageHits.prefix(12).enumerated().map { idx, hit in
            let rolePrefix: String = {
                switch hit.role.lowercased() {
                case "user": return OrbitL10n.tr("You")
                case "tool": return OrbitL10n.tr("Tool")
                default: return OrbitL10n.tr("Agent")
                }
            }()
            let title = hit.title.isEmpty ? hit.agentId : hit.title
            let metaParts = [rolePrefix, hit.hostName, hit.projectName].filter { !$0.isEmpty }
            let titleMatchScore = query.isEmpty ? 0 : (OrbitFuzzyMatcher.fuzzyMatch(query: query, target: title)?.score ?? 0)
            return OrbitMacPaletteRow(
                id: "msg:\(hit.hostId)::\(hit.agentId)::\(hit.seq)",
                section: .messages,
                title: title,
                subtitle: metaParts.joined(separator: " · "),
                keywords: "",
                icon: "text.magnifyingglass",
                provider: nil,
                shortcutHint: nil,
                badgeText: OrbitMacPaletteHelpers.relativeTimestamp(from: hit.updatedAtRfc3339) ?? "#\(hit.seq)",
                badgeTone: .info,
                isAttention: false,
                markedSnippet: hit.snippet,
                execution: .jumpToMessage(hostId: hit.hostId, agentId: hit.agentId, seq: hit.seq),
                score: 130 + max(0, 12 - idx) + max(0, titleMatchScore / 3)
            )
        }
    }

    /// Boosts exact, prefix, and word-boundary prefix matches so typing `"settings"` or `"terminal"`
    /// immediately promotes the matching command / target above weaker substring matches.
    static func titleExactOrPrefixBoost(query: String, title: String, isCommand: Bool) -> Int {
        OrbitMacPaletteHelpers.titleExactOrPrefixBoost(query: query, title: title, isCommand: isCommand)
    }

    func rankRows(_ rows: [OrbitMacPaletteRow], query: String, limit: Int) -> [OrbitMacPaletteRow] {
        guard !query.isEmpty else {
            return Array(rows.prefix(limit))
        }
        var out: [OrbitMacPaletteRow] = []
        out.reserveCapacity(min(rows.count, limit))
        for var row in rows {
            let titleMatch = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.title)
            let subtitleMatch = OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.subtitle)
            let keywordMatch = row.keywords.isEmpty ? nil : OrbitFuzzyMatcher.fuzzyMatch(query: query, target: row.keywords)
            guard titleMatch != nil || subtitleMatch != nil || keywordMatch != nil else { continue }

            let baseScore = max(
                (titleMatch?.score ?? -10_000) + 60,
                max(
                    (subtitleMatch?.score ?? -10_000) + 12,
                    (keywordMatch?.score ?? -10_000)
                )
            )
            let boost = titleMatch != nil
                ? Self.titleExactOrPrefixBoost(
                    query: query,
                    title: row.title,
                    isCommand: row.section == .commands
                )
                : 0
            row.titleMatchIndices = titleMatch?.indices
            row.subtitleMatchIndices = subtitleMatch?.indices
            row.score = baseScore + boost + OrbitFuzzyMatcher.paletteRecencyBonus(id: row.id, recents: recents)
            out.append(row)
        }
        out.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        return Array(out.prefix(limit))
    }

    func rebuildResults(resetSelection: Bool) {
        let previousSelectedId: String? = (!resetSelection && flatRows.indices.contains(selectedIndex))
            ? flatRows[selectedIndex].id
            : nil

        let parsed = OrbitMacPaletteMode.parse(query)
        let mode = parsed.mode
        let body = parsed.body

        let commandRows = buildCommandRows()
        let sessionData = buildSessionAndHostRows()

        var nextSections: [OrbitMacPaletteSectionGroup] = []

        switch mode {
        case .commands:
            cancelPendingFileScoring()
            let ranked = rankRows(commandRows, query: body, limit: 60)
            if !ranked.isEmpty {
                nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: ranked))
            }

        case .sessions:
            cancelPendingFileScoring()
            let attn = rankRows(sessionData.attention, query: body, limit: 12)
            let convs = rankRows(sessionData.conversations, query: body, limit: 30)
            let msgs = buildMessageRows(query: body)
            let hosts = rankRows(sessionData.hosts, query: body, limit: 12)
            let archived = rankRows(sessionData.archived, query: body, limit: 15)

            if !attn.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn)) }
            if !convs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs)) }
            if !msgs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .messages, rows: msgs)) }
            if !hosts.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts)) }
            if !archived.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .archived, rows: archived)) }

        case .files:
            let files = buildWorkspaceFileRows(queryBody: body, limit: 60)
            if !files.isEmpty {
                nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files))
            }

        case .all:
            if body.isEmpty {
                var byId: [String: OrbitMacPaletteRow] = [:]
                for row in commandRows + sessionData.attention + sessionData.conversations + sessionData.hosts {
                    byId[row.id] = row
                }
                var recentRows: [OrbitMacPaletteRow] = []
                var recentIds: Set<String> = []
                for rid in recents {
                    if let matched = byId[rid] {
                        recentRows.append(
                            OrbitMacPaletteRow(
                                id: "recent:\(matched.id)",
                                section: .recent,
                                title: matched.title,
                                subtitle: matched.subtitle,
                                keywords: matched.keywords,
                                icon: matched.icon,
                                provider: matched.provider,
                                shortcutHint: matched.shortcutHint,
                                badgeText: matched.badgeText,
                                badgeTone: matched.badgeTone,
                                isAttention: matched.isAttention,
                                markedSnippet: nil,
                                execution: matched.execution
                            )
                        )
                        recentIds.insert(matched.id)
                        if recentRows.count >= 6 { break }
                    }
                }
                if !recentRows.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .recent, rows: recentRows))
                }
                let attn = Array(sessionData.attention.prefix(6))
                if !attn.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn))
                }
                let convs = Array(sessionData.conversations.filter { !recentIds.contains($0.id) }.prefix(8))
                if !convs.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs))
                }
                let cmds = Array(commandRows.filter { !recentIds.contains($0.id) }.prefix(12))
                if !cmds.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: cmds))
                }
                let files = buildWorkspaceFileRows(queryBody: "", limit: 5)
                if !files.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files))
                }
                let hosts = Array(sessionData.hosts.filter { !recentIds.contains($0.id) }.prefix(5))
                if !hosts.isEmpty {
                    nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts))
                }
            } else {
                let cmds = rankRows(commandRows, query: body, limit: 14)
                let attn = rankRows(sessionData.attention, query: body, limit: 6)
                let convs = rankRows(sessionData.conversations, query: body, limit: 10)
                let files = buildWorkspaceFileRows(queryBody: body, limit: 10)
                let msgs = buildMessageRows(query: body)
                let hosts = rankRows(sessionData.hosts, query: body, limit: 6)
                let archived = rankRows(sessionData.archived, query: body, limit: 6)

                if !cmds.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .commands, rows: cmds)) }
                if !attn.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .needsApproval, rows: attn)) }
                if !convs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .conversations, rows: convs)) }
                if !files.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .workspaceFiles, rows: files)) }
                if !hosts.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .hosts, rows: hosts)) }
                if !msgs.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .messages, rows: msgs)) }
                if !archived.isEmpty { nextSections.append(OrbitMacPaletteSectionGroup(kind: .archived, rows: archived)) }

                // Rank sections dynamically by their best matching row score so high-scoring exact/prefix
                // commands (e.g. "settings", "terminal") surface at index 0 ahead of incidental hits.
                nextSections.sort { lhs, rhs in
                    let lhsBest = lhs.rows.first?.score ?? 0
                    let rhsBest = rhs.rows.first?.score ?? 0
                    if lhsBest != rhsBest {
                        return lhsBest > rhsBest
                    }
                    return lhs.kind.tieBreakPriority < rhs.kind.tieBreakPriority
                }
            }
        }

        let flattened = nextSections.flatMap(\.rows)
        sections = nextSections
        flatRows = flattened

        if let previousSelectedId,
           let preservedIdx = flattened.firstIndex(where: { $0.id == previousSelectedId }) {
            selectedIndex = preservedIdx
        } else if resetSelection {
            selectedIndex = 0
        } else {
            selectedIndex = flattened.isEmpty ? 0 : min(selectedIndex, flattened.count - 1)
        }
    }
}

// MARK: - Equatable Command Palette Row View (120Hz Leaf)

struct OrbitMacPaletteRowView: View, Equatable {
    let row: OrbitMacPaletteRow
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isSelected == rhs.isSelected && lhs.palette == rhs.palette
    }

    var body: some View {
        let selectionFill = palette.isDark ? Color.white.opacity(0.115) : Color.black.opacity(0.068)
        let hoverFill = palette.isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.032)

        Button(action: onSelect) {
            HStack(spacing: 10) {
                leadingGraphic
                    .frame(width: 20, height: 20)

                if let snippet = row.markedSnippet, !snippet.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            OrbitMacPaletteHelpers.attributedFuzzyText(
                                row.title,
                                indices: row.titleMatchIndices,
                                palette: palette,
                                baseColor: palette.fgPrimary,
                                baseWeight: isSelected ? .semibold : .medium,
                                fontSize: 13
                            )
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)

                        Text(OrbitMacPaletteHelpers.attributedMarkedSnippet(snippet, palette: palette, fontSize: 11))
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(
                            OrbitMacPaletteHelpers.attributedFuzzyText(
                                row.title,
                                indices: row.titleMatchIndices,
                                palette: palette,
                                baseColor: palette.fgPrimary,
                                baseWeight: isSelected ? .semibold : .medium,
                                fontSize: 13
                            )
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                        if !row.subtitle.isEmpty {
                            Text(
                                OrbitMacPaletteHelpers.attributedFuzzyText(
                                    row.subtitle,
                                    indices: row.subtitleMatchIndices,
                                    palette: palette,
                                    baseColor: palette.fgFaint,
                                    baseWeight: .regular,
                                    fontSize: 11.5,
                                    monospaced: row.section == .workspaceFiles
                                )
                            )
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                    }
                }

                Spacer(minLength: 8)

                if let badge = row.badgeText, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(badgeForeground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeBackground, in: Capsule())
                        .lineLimit(1)
                }

                if let hint = row.shortcutHint, !hint.isEmpty {
                    OrbitMacKbdBadge(hint, compact: true)
                } else if isSelected {
                    OrbitMacKbdBadge("↵", compact: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, row.markedSnippet == nil ? 0 : 7)
            .frame(minHeight: row.markedSnippet == nil ? 34 : 46)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? selectionFill : (isHovered ? hoverFill : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private var leadingGraphic: some View {
        if let provider = row.provider {
            OrbitProviderIcon(provider: provider, size: 15)
        } else {
            Image(systemName: row.icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    row.isAttention
                        ? palette.warning
                        : (isSelected ? palette.fgPrimary : palette.fgMuted)
                )
        }
    }

    private var badgeForeground: Color {
        switch row.badgeTone {
        case .neutral: return palette.fgMuted
        case .warning: return palette.warning
        case .success: return palette.direct
        case .danger: return palette.danger
        case .info: return palette.accentSky
        }
    }

    private var badgeBackground: Color {
        switch row.badgeTone {
        case .neutral: return palette.subtleFill
        case .warning: return palette.warning.opacity(palette.isDark ? 0.18 : 0.12)
        case .success: return palette.direct.opacity(palette.isDark ? 0.18 : 0.12)
        case .danger: return palette.danger.opacity(palette.isDark ? 0.18 : 0.12)
        case .info: return palette.accentSky.opacity(palette.isDark ? 0.18 : 0.12)
        }
    }
}
