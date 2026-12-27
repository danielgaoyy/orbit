import Foundation
import os

// MARK: - Pure Sidebar Presentation & Signal Rules

public enum OrbitMacSidebarPresentation {
    public static let maxVisibleUnclassified: Int = 6
    public static let maxVisibleConversationsPerProject: Int = maxVisibleUnclassified

    public static func threadKey(hostId: String, agentId: String) -> String {
        "\(hostId)::\(agentId)"
    }

    public static func workspaceKey(hostId: String, workspaceId: String) -> String {
        "\(hostId)::\(workspaceId)"
    }

    /// Canonical hidden-project lookup key matching Rust `project_hidden_lookup_key` (`sidebar.rs`)
    /// and Tauri `projectPathScopeKey` (`sidebar-model.ts`).
    public static func projectHiddenLookupKey(hostId: String, primaryCwd: String) -> String {
        "\(hostId)::\(OrbitProjectMatcher.normalizeProjectPath(primaryCwd))"
    }

    /// All hidden-project key candidates (`hostId::normPath`, legacy `proj:hostId::normPath`,
    /// raw `hostId::primaryCwd`, `projectId`, and `scopeKey`) so hiding/unhiding stays consistent
    /// across Tauri, Rust Core, and native macOS.
    public static func projectHiddenKeyCandidates(
        hostId: String,
        primaryCwd: String,
        projectId: String? = nil,
        scopeKey: String? = nil
    ) -> Set<String> {
        var keys: Set<String> = []
        let norm = OrbitProjectMatcher.normalizeProjectPath(primaryCwd)
        if !hostId.isEmpty {
            keys.insert("\(hostId)::\(norm)")
            keys.insert("proj:\(hostId)::\(norm)")
            if !primaryCwd.isEmpty && primaryCwd != norm {
                keys.insert("\(hostId)::\(primaryCwd)")
            }
        }
        if let projectId, !projectId.isEmpty {
            keys.insert(projectId)
        }
        if let scopeKey, !scopeKey.isEmpty {
            keys.insert(scopeKey)
        }
        return keys
    }

    /// Canonical directory matcher mirroring Rust `matches_project_directory` and Desktop `matchesProjectDirectory`
    /// (canonical equality, nested path containment, and `/worktrees/<repoBase>-` worktree association).
    public static func matchesProjectDirectories(
        _ directories: [String],
        primaryCwd: String = "",
        cwd: String?
    ) -> Bool {
        guard let rawCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCwd.isEmpty else {
            return false
        }
        let cleanCwd = OrbitPathLogic.normalizePath(rawCwd)
        guard !cleanCwd.isEmpty else { return false }
        let dirs = directories.isEmpty ? (primaryCwd.isEmpty ? [] : [primaryCwd]) : directories
        for dir in dirs {
            let cleanDir = OrbitPathLogic.normalizePath(dir)
            guard !cleanDir.isEmpty else { continue }
            if OrbitPathLogic.areCanonicalPathsEqual(cleanDir, cleanCwd) {
                return true
            }
            if cleanDir != "/" && cleanDir != "~" && cleanCwd.hasPrefix(cleanDir + "/") {
                return true
            }
            let repoBase = OrbitProjectMatcher.basenameOfProjectPath(cleanDir)
            if !repoBase.isEmpty && repoBase != "~" && repoBase != "/"
                && cleanCwd.contains("/worktrees/\(repoBase)-") {
                return true
            }
        }
        return false
    }

    /// Mirrors Tauri `buildSidebarDisplayModel` (`sidebar-model.ts`) and Rust
    /// `build_fleet_sidebar_with_ui_prefs` (`sidebar.rs`):
    /// - `hiddenProjectKeys` ONLY hides an empty, unpinned, non-curated, non-active project.
    /// - Non-pinned, non-curated, non-active projects whose conversations are all archived are hidden.
    public static func isProjectHiddenByOverlay(
        project: FfiSidebarProjectGroup,
        allVisibleConversations: [FfiSidebarConversation],
        hiddenProjectKeys: Set<String>,
        selectedHostId: String?,
        activeCwd: String?
    ) -> Bool {
        let isActiveTarget: Bool = {
            guard selectedHostId == project.hostId,
                  let activeCwd,
                  !activeCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            let dirs = project.directories.isEmpty ? [project.primaryCwd] : project.directories
            return dirs.contains { dir in
                OrbitPathLogic.areCanonicalPathsEqual(dir, activeCwd)
            }
        }()
        let hasCuratedWorkspaces = project.workspaces.contains(where: \.isCurated)
        let isPinned = !(project.pinnedProjectId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        if project.conversations.isEmpty
            && !hasCuratedWorkspaces
            && !isPinned
            && !isActiveTarget
            && !hiddenProjectKeys.isEmpty {
            let candidates = projectHiddenKeyCandidates(
                hostId: project.hostId,
                primaryCwd: project.primaryCwd,
                projectId: project.id,
                scopeKey: project.scopeKey
            )
            if !hiddenProjectKeys.isDisjoint(with: candidates) {
                return true
            }
        }

        let allArchived = !project.conversations.isEmpty && allVisibleConversations.isEmpty
        if !isPinned && !hasCuratedWorkspaces && allArchived && !isActiveTarget {
            return true
        }

        return false
    }

    /// Canonical provider slug for `@provider:` sidebar filter queries.
    public static func providerSlug(for provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity: return "antigravity"
        case .codex: return "codex"
        case .claudeCode: return "claude_code"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini"
        case .cursorAgent: return "cursor"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral"
        case .augment: return "augment"
        case .dsh: return "dsh"
        case .acp: return "acp"
        }
    }

    /// Canonical visibility rule for archived cards (mirrors `isVisibleSidebarCard` without the
    /// unarchived check): excludes `background` tier and non-routed child subagents.
    public static func isVisibleArchivedCard(_ agent: FfiAgentCard) -> Bool {
        let tier = agent.labels["orbit.session_tier"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if tier == "background" {
            return false
        }
        if agent.isRoutedConversation {
            return true
        }
        return !OrbitWorkspaceNavigationLogic.isSubagentCard(
            parentAgentId: agent.parentAgentId,
            sessionTierLabel: tier
        )
    }

    /// Canonical visibility rule honoring `orbit.session_tier == "background"` and `orbit.routed_by_agent`.
    public static func isVisibleSidebarCard(_ agent: FfiAgentCard) -> Bool {
        guard agent.archivedAtRfc3339 == nil else { return false }
        return isVisibleArchivedCard(agent)
    }

    /// Mirrors Tauri `isSidebarConversationUnread`:
    /// - Suppresses unread when selected, foreground-running, OR awaiting permission (permission glyph owns priority).
    /// - Preserves explicit `manual_unread` and `error` attention while background/timer work is in flight.
    public static func isEffectiveUnread(
        conversation: FfiSidebarConversation,
        selectedHostId: String?,
        selectedAgentId: String?,
        isConversationMode: Bool,
        isDraftNewSession: Bool
    ) -> Bool {
        let isSelected = isConversationMode
            && !isDraftNewSession
            && selectedHostId == conversation.hostId
            && selectedAgentId == conversation.agent.agentId
        if isSelected || conversation.agent.isForegroundRunning || conversation.agent.isAwaitingPermission {
            return false
        }
        let attention = conversation.agent.attentionLabel?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if attention == "manual_unread" || attention == "error" {
            return true
        }
        if conversation.agent.isRunningOrAsync {
            return false
        }
        if let attention, !attention.isEmpty, attention != "none" {
            return true
        }
        return conversation.isUnread || conversation.agent.isUnread
    }

    public static func resolveSignal(
        agent: FfiAgentCard,
        isWorktree: Bool,
        isUnread: Bool
    ) -> OrbitWorkspaceNavigationLogic.SessionSignalKind {
        OrbitWorkspaceNavigationLogic.resolveSessionSignal(
            isAwaitingPermission: agent.isAwaitingPermission,
            statusLabel: agent.statusLabel,
            attentionLabel: agent.attentionLabel,
            isForegroundRunning: agent.isForegroundRunning,
            isAsyncWorkRunning: agent.isAsyncWorkRunning,
            isTimerWaiting: agent.isTimerWaiting,
            isUnread: isUnread,
            isWorktree: isWorktree || (agent.worktreeBranch?.isEmpty == false)
        )
    }

    /// Mirrors Tauri `ConversationStatusGlyph` (no provider/agent icon in sidebar rows; running spinner lives on the right).
    public static func resolveLeftGlyph(
        agent: FfiAgentCard,
        isWorktree: Bool,
        isUnread: Bool
    ) -> OrbitMacSidebarLeftGlyph {
        let effectiveWorktree = isWorktree || (agent.worktreeBranch?.isEmpty == false)
        let signal = resolveSignal(agent: agent, isWorktree: effectiveWorktree, isUnread: isUnread)
        switch signal {
        case .awaitingPermission:
            return .awaitingPermissionDot
        case .error:
            return .errorDot
        case .manualUnread, .unread:
            return .unreadDot
        case .timer:
            return .timerIcon
        case .worktree:
            return .worktreeIcon
        case .running:
            return effectiveWorktree ? .worktreeIcon : .none
        case .idle:
            return .none
        }
    }

    /// Priority signal for a curated mission workspace:
    /// `hasConflict` > `awaitingPermission` > `error` > `running` > `unread` > `timer` > `idle`.
    public static func resolveCuratedWorkspaceSignal(
        workspace: FfiSidebarWorkspaceGroup,
        selectedHostId: String?,
        selectedAgentId: String?,
        isConversationMode: Bool,
        isDraftNewSession: Bool
    ) -> OrbitMacCuratedWorkspaceSignal {
        if workspace.hasConflict {
            return .conflict
        }
        let visible = workspace.conversations.filter { isVisibleSidebarCard($0.agent) }
        let awaitingCount = visible.reduce(into: 0) { count, conv in
            if conv.agent.isAwaitingPermission { count += 1 }
        }
        if awaitingCount > 0 {
            return .awaitingPermission(count: awaitingCount)
        }
        let errorCount = visible.reduce(into: 0) { count, conv in
            if conv.agent.isErrorState { count += 1 }
        }
        if errorCount > 0 {
            return .error(count: errorCount)
        }
        let visibleRunning = visible.reduce(into: 0) { count, conv in
            if conv.agent.isRunningOrAsync { count += 1 }
        }
        let runningCount = visible.isEmpty ? Int(workspace.runningCount) : max(visibleRunning, Int(workspace.runningCount))
        if runningCount > 0 {
            return .running(count: runningCount)
        }
        let visibleUnread = visible.reduce(into: 0) { count, conv in
            if isEffectiveUnread(
                conversation: conv,
                selectedHostId: selectedHostId,
                selectedAgentId: selectedAgentId,
                isConversationMode: isConversationMode,
                isDraftNewSession: isDraftNewSession
            ) {
                count += 1
            }
        }
        let unreadCount = visible.isEmpty ? Int(workspace.unreadCount) : visibleUnread
        if unreadCount > 0 {
            return .unread(count: unreadCount)
        }
        let timerCount = visible.reduce(into: 0) { count, conv in
            if conv.agent.isTimerWaiting { count += 1 }
        }
        if timerCount > 0 {
            return .timer(count: timerCount)
        }
        return .idle
    }

    /// Mirrors Tauri `SidebarProjectSection` collapsed right-slot summary priority:
    /// approval > running > unread > timer > visible count.
    public static func resolveCollapsedProjectBadge(
        conversations: [FfiSidebarConversation],
        selectedHostId: String?,
        selectedAgentId: String?,
        isConversationMode: Bool,
        isDraftNewSession: Bool
    ) -> OrbitMacCollapsedProjectBadge {
        if conversations.contains(where: { $0.agent.isAwaitingPermission }) {
            return .approval
        }
        if conversations.contains(where: { $0.agent.isRunningOrAsync }) {
            return .running
        }
        if conversations.contains(where: {
            isEffectiveUnread(
                conversation: $0,
                selectedHostId: selectedHostId,
                selectedAgentId: selectedAgentId,
                isConversationMode: isConversationMode,
                isDraftNewSession: isDraftNewSession
            )
        }) {
            return .unread
        }
        if conversations.contains(where: { $0.agent.isTimerWaiting }) {
            return .timer
        }
        if !conversations.isEmpty {
            return .count(conversations.count)
        }
        return .none
    }

    /// Parses structured `@host:<name>` and `@provider:<name>` tokens plus fuzzy remainder.
    public static func parseFilterQuery(_ raw: String) -> OrbitParsedSidebarFilterQuery {
        OrbitSidebarFilterLogic.parseSidebarFilterQuery(raw)
    }

    /// Evaluates a sidebar conversation against `@host:` / `@provider:` tokens and DP fuzzy remainder.
    public static func matchConversation(
        _ conversation: FfiSidebarConversation,
        title: String,
        projectName: String,
        hostDisplayName: String,
        groupTitle: String?,
        filterQuery: String
    ) -> OrbitSidebarThreadMatchResult {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return OrbitSidebarThreadMatchResult(matched: true)
        }
        return OrbitSidebarFilterLogic.matchSidebarThread(
            trimmedFilter: trimmed,
            effectiveTitle: title,
            projectName: projectName,
            hostDisplayName: hostDisplayName,
            hostId: conversation.hostId,
            provider: providerSlug(for: conversation.agent.provider),
            providerLabel: conversation.agent.providerLabel,
            branch: conversation.agent.worktreeBranch,
            handle: conversation.agent.handle,
            groupTitle: groupTitle
        )
    }

    /// Returns `true` when an inactive conversation has a non-empty unsent composer draft.
    public static func hasUnsentDraft(
        hostId: String,
        agentId: String,
        isSelected: Bool,
        nonEmptyDraftKeys: Set<String>
    ) -> Bool {
        guard !isSelected, !nonEmptyDraftKeys.isEmpty else { return false }
        let key = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)
        return !key.isEmpty && nonEmptyDraftKeys.contains(key)
    }

    /// Builds a deterministic multi-line native macOS tooltip (title, provider/model, status, host,
    /// branch, cwd, updated time, optional unsent draft & task summary).
    public static func buildConversationTooltip(
        conversation: FfiSidebarConversation,
        title: String,
        projectName: String?,
        hostDisplayName: String?,
        hasUnsentDraft: Bool,
        now: Date? = nil
    ) -> String {
        let agent = conversation.agent
        var lines: [String] = []

        // Line 1: Title · Project · @handle
        var headerParts: [String] = [title]
        if let projectName,
           !projectName.isEmpty,
           projectName.caseInsensitiveCompare(title) != .orderedSame {
            headerParts.append(projectName)
        }
        if let handle = agent.handle?.trimmingCharacters(in: .whitespacesAndNewlines), !handle.isEmpty {
            headerParts.append(handle.hasPrefix("@") ? handle : "@\(handle)")
        }
        lines.append(headerParts.joined(separator: " · "))

        // Line 2: Provider / Model · Status
        var runtimeParts: [String] = []
        let providerLabel = agent.providerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !providerLabel.isEmpty {
            runtimeParts.append(providerLabel)
        }
        if let model = agent.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            runtimeParts.append(OrbitModelMetadataLogic.unwrapModelSlugTuple(model))
        }
        let statusText: String = {
            if agent.isAwaitingPermission {
                return OrbitL10n.tr("Needs Attention")
            }
            if agent.isForegroundRunning {
                return OrbitL10n.tr("Running")
            }
            if agent.isTimerWaiting {
                return OrbitL10n.tr("Timer armed")
            }
            let raw = agent.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? OrbitL10n.tr("Idle") : raw
        }()
        runtimeParts.append(statusText)
        if !runtimeParts.isEmpty {
            lines.append(runtimeParts.joined(separator: " · "))
        }

        // Line 3: Host & Git / Worktree branch
        var locationParts: [String] = []
        if let hostDisplayName, !hostDisplayName.isEmpty {
            locationParts.append(hostDisplayName)
        }
        if let branch = agent.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
            locationParts.append("⎇ \(branch)")
        }
        if !locationParts.isEmpty {
            lines.append(locationParts.joined(separator: " · "))
        }

        // Line 4: Working directory
        let formattedPath = OrbitProjectMatcher.formatTildeProjectPath(agent.cwd)
        if !formattedPath.isEmpty {
            lines.append(formattedPath)
        }

        // Line 5: Updated timestamp (+ unsent draft badge)
        var footerParts: [String] = []
        if let now {
            let rel = formatCompactRelativeTime(rfc3339: agent.updatedAtRfc3339, now: now)
            if !rel.isEmpty {
                footerParts.append("\(OrbitL10n.tr("Updated")) \(rel)")
            }
        } else if let epochSec = parseRfc3339EpochSec(agent.updatedAtRfc3339) {
            let formatted = formatDeterministicShortTimestamp(epochSec: epochSec)
            if !formatted.isEmpty {
                footerParts.append("\(OrbitL10n.tr("Updated")) \(formatted)")
            }
        }
        if hasUnsentDraft {
            footerParts.append(OrbitL10n.tr("Unsent draft"))
        }
        if !footerParts.isEmpty {
            lines.append(footerParts.joined(separator: " · "))
        }

        // Line 6: Task summary (optional)
        if let summary = agent.taskSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            let capped = summary.count > 160 ? String(summary.prefix(157)) + "…" : summary
            lines.append(capped)
        }

        return lines.joined(separator: "\n")
    }

    /// Builds the ordered keyboard-navigable conversation list from flattened sidebar rows (`↑`/`↓`).
    public static func visibleNavigationItems(from rows: [OrbitSidebarFlatRow]) -> [OrbitSidebarNavItem] {
        rows.compactMap { row in
            guard case let .conversation(model) = row else { return nil }
            return OrbitSidebarNavItem(
                rowId: row.id,
                threadKey: model.threadKey,
                hostId: model.hostId,
                agentId: model.agentId,
                title: model.title
            )
        }
    }

    /// Steps keyboard focus circularly (`delta = +1` down, `-1` up) across visible sidebar conversations.
    public static func stepKeyboardFocusedKey(
        currentKey: String?,
        items: [OrbitSidebarNavItem],
        delta: Int
    ) -> String? {
        guard !items.isEmpty else { return nil }
        guard let currentKey,
              let idx = items.firstIndex(where: { $0.threadKey == currentKey }) else {
            return delta >= 0 ? items.first?.threadKey : items.last?.threadKey
        }
        let count = items.count
        let nextIdx = ((idx + delta) % count + count) % count
        return items[nextIdx].threadKey
    }

    /// Applies a saved manual order to an array while preserving unspecified items in original order.
    public static func applyManualOrder<T>(
        _ items: [T],
        orderedIds: [String]?,
        idOf: (T) -> String
    ) -> [T] {
        guard let orderedIds, !orderedIds.isEmpty, items.count > 1 else {
            return items
        }
        var rankById: [String: Int] = Dictionary(minimumCapacity: orderedIds.count)
        for (idx, id) in orderedIds.enumerated() where rankById[id] == nil {
            rankById[id] = idx
        }
        return items.enumerated()
            .sorted { lhs, rhs in
                let lr = rankById[idOf(lhs.element)] ?? Int.max
                let rr = rankById[idOf(rhs.element)] ?? Int.max
                if lr != rr { return lr < rr }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Aggregates total non-subagent archived conversations across every cached host detail snapshot.
    public static func totalArchivedConversationCount(
        hostDetailsById: [String: FfiHostDetail]
    ) -> Int {
        hostDetailsById.values.reduce(into: 0) { total, detail in
            for agent in detail.archivedAgents where isVisibleArchivedCard(agent) {
                total += 1
            }
        }
    }

    /// Deduplicates unclassified project conversations against promoted `Needs Attention` / `Pinned` rows
    /// and excludes child subagents so rows never duplicate in the sidebar tree.
    public static func visibleUnclassifiedConversations(
        for project: FfiSidebarProjectGroup,
        promotedKeys: Set<String>
    ) -> [FfiSidebarConversation] {
        let source = !project.unclassifiedConversations.isEmpty || !project.workspaces.isEmpty
            ? project.unclassifiedConversations
            : project.conversations
        var seen: Set<String> = []
        return source.filter { conv in
            guard isVisibleSidebarCard(conv.agent) else { return false }
            let key = threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
            guard !promotedKeys.contains(key) else { return false }
            return seen.insert(key).inserted
        }
    }

    /// Deduplicates all non-subagent conversations inside a project (for collapsed summary counts/signals).
    public static func allVisibleConversations(for project: FfiSidebarProjectGroup) -> [FfiSidebarConversation] {
        var seen: Set<String> = []
        return project.conversations.filter { conv in
            guard isVisibleSidebarCard(conv.agent) else { return false }
            let key = threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
            return seen.insert(key).inserted
        }
    }

    public static func effectiveTitle(for agent: FfiAgentCard) -> String {
        OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
            title: agent.title,
            handle: agent.handle,
            fallback: OrbitL10n.tr("New Conversation")
        )
    }

    /// Mirrors Tauri `formatCompactRelativeTime` (`now`, `5m`, `2h`, `3d`, `2w`, `4mo`, `1y`).
    public static func formatCompactRelativeTime(rfc3339: String, now: Date = Date()) -> String {
        guard let epochSec = parseRfc3339EpochSec(rfc3339) else { return "" }
        return formatCompactRelativeTime(epochSec: epochSec, nowEpochSec: now.timeIntervalSince1970)
    }

    /// Zero-allocation compact relative time formatter operating on pre-parsed UNIX epoch seconds.
    public static func formatCompactRelativeTime(epochSec: TimeInterval, nowEpochSec: TimeInterval) -> String {
        guard epochSec.isFinite, nowEpochSec.isFinite else { return "" }
        let rawDiff = floor(nowEpochSec - epochSec)
        guard rawDiff.isFinite else { return "" }
        let diffSec = Int(min(max(0, rawDiff), Double(Int.max / 2)))
        if diffSec < 60 { return "now" }
        let mins = max(1, diffSec / 60)
        if mins < 60 { return "\(mins)m" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 7 { return "\(days)d" }
        let weeks = days / 7
        if days < 30 { return "\(weeks)w" }
        let months = days / 30
        if days < 365 { return "\(max(1, months))mo" }
        let years = max(1, days / 365)
        return "\(years)y"
    }

    private struct Rfc3339CacheState {
        let fractionalFormatter: ISO8601DateFormatter
        let standardFormatter: ISO8601DateFormatter
        let shortTooltipFormatter: DateFormatter
        var epochByRaw: [String: TimeInterval]
    }

    private static let rfc3339Cache = OSAllocatedUnfairLock<Rfc3339CacheState>(
        initialState: {
            let frac = ISO8601DateFormatter()
            frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let std = ISO8601DateFormatter()
            std.formatOptions = [.withInternetDateTime]
            let shortFmt = DateFormatter()
            shortFmt.dateStyle = .medium
            shortFmt.timeStyle = .short
            return Rfc3339CacheState(
                fractionalFormatter: frac,
                standardFormatter: std,
                shortTooltipFormatter: shortFmt,
                epochByRaw: [:]
            )
        }()
    )

    /// Mirrors Tauri's `showRemoteHostTag = !singleHostMode && !isLocalHostCard(host)`
    /// (`apps/desktop/src/components/sidebar/sidebar-project-section.tsx:946`):
    /// Never display the host name badge beside local-machine projects; only show it for remote hosts
    /// when multiple hosts are present in the fleet.
    public static func shouldShowProjectHostBadge(host: FfiHostCard?, multiHost: Bool) -> Bool {
        guard multiHost, let host else { return false }
        return !host.isLocal
    }

    public static func formatDeterministicShortTimestamp(epochSec: TimeInterval) -> String {
        guard epochSec.isFinite else { return "" }
        let date = Date(timeIntervalSince1970: epochSec)
        return rfc3339Cache.withLock { state in
            state.shortTooltipFormatter.string(from: date)
        }
    }

    /// Thread-safe, bounded cached RFC-3339 parser returning UNIX epoch seconds so sidebar rows
    /// never invoke `ISO8601DateFormatter` per row per render or per 60s relative-time tick.
    public static func parseRfc3339EpochSec(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return rfc3339Cache.withLock { state in
            if let hit = state.epochByRaw[trimmed] {
                return hit.isNaN ? nil : hit
            }
            let parsed = state.fractionalFormatter.date(from: trimmed)
                ?? state.standardFormatter.date(from: trimmed)
            if state.epochByRaw.count >= 2_048 {
                state.epochByRaw.removeAll(keepingCapacity: true)
            }
            if let date = parsed {
                let sec = date.timeIntervalSince1970
                state.epochByRaw[trimmed] = sec
                return sec
            } else {
                state.epochByRaw[trimmed] = .nan
                return nil
            }
        }
    }
}
