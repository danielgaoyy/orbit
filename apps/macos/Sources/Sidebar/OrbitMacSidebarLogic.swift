import AppKit
import Foundation
import Observation
import os

// MARK: - Native macOS Source-List Sidebar Metrics (System Settings → Appearance → Sidebar Icon Size)

/// Pure value-typed macOS native sidebar metrics resolved directly from AppKit's
/// `NSOutlineView(.sourceList, rowSizeStyle: .default)` (Small 24pt / Medium 32pt / Large 40pt on
/// macOS 26+ Liquid Glass; Small 20pt / Medium 28pt / Large 32pt on macOS 14–15).
public struct OrbitMacNativeSidebarSizing: Equatable, Sendable {
    public let rowSizeStyleRaw: Int
    /// Primary interactive row height (top nav menus, project folders, workspaces, conversations, footer).
    public let rowHeight: CGFloat
    /// Secondary utility row height (`Show more`, `Show less`, empty filter hint).
    public let secondaryRowHeight: CGFloat
    /// Section group header height (`Needs Attention`, `Pinned`).
    public let sectionHeaderHeight: CGFloat
    /// Actionable section header height (`Projects` header with sort/filter & add buttons).
    public let actionHeaderHeight: CGFloat
    /// Vertical gap between sibling rows inside the sidebar list.
    public let rowSpacing: CGFloat
    /// Selection / hover pill corner radius (10pt on macOS 26+ Liquid Glass Medium/Large).
    public let rowCornerRadius: CGFloat
    /// Secondary row pill corner radius.
    public let secondaryCornerRadius: CGFloat
    /// Primary row title font size (`13pt` = `NSFont.systemFontSize` at Medium).
    public let titleFontSize: CGFloat
    /// Leading SF Symbol size for nav & folder icons.
    public let iconFontSize: CGFloat
    /// Secondary row font size (`Show more`, empty hints).
    public let secondaryFontSize: CGFloat
    /// Trailing metadata / badge / relative-time font size.
    public let metaFontSize: CGFloat
    /// Inline hover action button size (`Archive`, `⋯`, `+`, `Reconnect`).
    public let actionButtonSize: CGFloat
    /// Outer horizontal margin inside the sidebar container.
    public let horizontalOuterPadding: CGFloat
    /// Inner horizontal padding inside each selectable row pill.
    public let horizontalInnerPadding: CGFloat

    public static func resolve(
        rowSizeStyle: NSTableView.RowSizeStyle,
        systemRowHeight: CGFloat,
        isLiquidGlassMacOS: Bool
    ) -> OrbitMacNativeSidebarSizing {
        let effectiveStyle: NSTableView.RowSizeStyle = {
            switch rowSizeStyle {
            case .small, .medium, .large:
                return rowSizeStyle
            default:
                return .medium
            }
        }()

        let fallbackHeight: CGFloat = {
            switch effectiveStyle {
            case .small:
                return isLiquidGlassMacOS ? 24 : 20
            case .large:
                return isLiquidGlassMacOS ? 40 : 32
            default:
                return isLiquidGlassMacOS ? 32 : 28
            }
        }()

        let resolvedRowHeight: CGFloat = {
            guard systemRowHeight.isFinite, systemRowHeight >= 20, systemRowHeight <= 48 else {
                return fallbackHeight
            }
            return systemRowHeight.rounded()
        }()

        switch effectiveStyle {
        case .small:
            let radius: CGFloat = isLiquidGlassMacOS ? 8 : 6
            return OrbitMacNativeSidebarSizing(
                rowSizeStyleRaw: effectiveStyle.rawValue,
                rowHeight: resolvedRowHeight,
                secondaryRowHeight: max(22, resolvedRowHeight - 2),
                sectionHeaderHeight: 20,
                actionHeaderHeight: 22,
                rowSpacing: 1,
                rowCornerRadius: radius,
                secondaryCornerRadius: max(6, radius - 1),
                titleFontSize: 12,
                iconFontSize: 12.5,
                secondaryFontSize: 11,
                metaFontSize: 10.5,
                actionButtonSize: 18,
                horizontalOuterPadding: 8,
                horizontalInnerPadding: 8
            )
        case .large:
            let radius: CGFloat = isLiquidGlassMacOS ? 10 : 8
            return OrbitMacNativeSidebarSizing(
                rowSizeStyleRaw: effectiveStyle.rawValue,
                rowHeight: resolvedRowHeight,
                secondaryRowHeight: max(28, resolvedRowHeight - 6),
                sectionHeaderHeight: 24,
                actionHeaderHeight: 26,
                rowSpacing: 1,
                rowCornerRadius: radius,
                secondaryCornerRadius: max(7, radius - 2),
                titleFontSize: 14,
                iconFontSize: 15.5,
                secondaryFontSize: 13,
                metaFontSize: 12,
                actionButtonSize: 24,
                horizontalOuterPadding: 8,
                horizontalInnerPadding: 10
            )
        default: // .medium (macOS System Default)
            let radius: CGFloat = isLiquidGlassMacOS ? 10 : 8
            return OrbitMacNativeSidebarSizing(
                rowSizeStyleRaw: effectiveStyle.rawValue,
                rowHeight: resolvedRowHeight,
                secondaryRowHeight: max(24, resolvedRowHeight - 4),
                sectionHeaderHeight: 22,
                actionHeaderHeight: 24,
                rowSpacing: 1,
                rowCornerRadius: radius,
                secondaryCornerRadius: max(7, radius - 2),
                titleFontSize: 13,
                iconFontSize: 14,
                secondaryFontSize: 12,
                metaFontSize: 11,
                actionButtonSize: 22,
                horizontalOuterPadding: 8,
                horizontalInnerPadding: 10
            )
        }
    }
}

/// Live `@MainActor @Observable` provider that probes AppKit's real `NSOutlineView(.sourceList)`
/// and automatically tracks System Settings → Appearance → Sidebar icon size changes.
@MainActor
@Observable
public final class OrbitMacNativeSidebarMetrics {
    public static let shared = OrbitMacNativeSidebarMetrics()

    public private(set) var sizing: OrbitMacNativeSidebarSizing

    @ObservationIgnored private let probeOutlineView: NSOutlineView
    @ObservationIgnored private var rowHeightObservation: NSKeyValueObservation?
    @ObservationIgnored private var sizeStyleObservation: NSKeyValueObservation?
    @ObservationIgnored private var distributedObserver: NSObjectProtocol?
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?

    private static var isLiquidGlassMacOS: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }

    private init() {
        let probe = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        probe.style = .sourceList
        probe.rowSizeStyle = .default
        self.probeOutlineView = probe
        self.sizing = OrbitMacNativeSidebarSizing.resolve(
            rowSizeStyle: probe.effectiveRowSizeStyle,
            systemRowHeight: probe.rowHeight,
            isLiquidGlassMacOS: Self.isLiquidGlassMacOS
        )

        rowHeightObservation = probe.observe(\.rowHeight, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshFromSystem()
            }
        }
        sizeStyleObservation = probe.observe(\.effectiveRowSizeStyle, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshFromSystem()
            }
        }
        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleSidebarIconSizeChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshFromSystem()
            }
        }
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshFromSystem()
            }
        }
    }

    public func refreshFromSystem() {
        // Re-apply `.default` so AppKit re-queries `NSGlobalDomain.NSTableViewDefaultSizeMode`.
        probeOutlineView.rowSizeStyle = .default
        let next = OrbitMacNativeSidebarSizing.resolve(
            rowSizeStyle: probeOutlineView.effectiveRowSizeStyle,
            systemRowHeight: probeOutlineView.rowHeight,
            isLiquidGlassMacOS: Self.isLiquidGlassMacOS
        )
        if sizing != next {
            sizing = next
        }
    }
}

// MARK: - Sidebar Display & Status Signal Logic (Tauri & OrbitAppleLogic Parity)

public extension FfiAgentCard {
    /// True when the agent has an armed timer/schedule while not actively running in the foreground.
    var isTimerWaiting: Bool {
        !isForegroundRunning && hasArmedTimers
    }

    /// True when the agent has active non-timer async work (running subagents, background tasks, or goals).
    var isAsyncWorkRunning: Bool {
        if let waiting = waitingOn {
            if waiting.subagents > 0 || waiting.backgroundTasks > 0 || waiting.goals > 0 {
                return true
            }
            if waiting.timers > 0 {
                return false
            }
        }
        if hasRunningSubagents || hasBackgroundTasks {
            return true
        }
        return hasPendingAsyncWork && !hasArmedTimers
    }

    /// True while foreground turn or non-timer async work is actively executing (shows trailing spinner).
    var isRunningOrAsync: Bool {
        isForegroundRunning || isAsyncWorkRunning
    }

    /// Mirrors Tauri `canQuickArchiveThread`: quick-archive is offered only on settled, non-blocked sessions.
    var canQuickArchive: Bool {
        !isForegroundRunning && !isAsyncWorkRunning && !isAwaitingPermission
    }

    /// True when the session represents a user-visible error state.
    var isErrorState: Bool {
        if activityState == .error {
            return true
        }
        let lower = statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "error" || lower.contains("error") || lower.contains("failed")
    }

    /// True when this session was dispatched by the Personal Agent router (sovereign conversation).
    var isRoutedConversation: Bool {
        if let routed = labels["orbit.routed_by_agent"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !routed.isEmpty {
            return true
        }
        return false
    }
}

public enum OrbitMacSidebarLeftGlyph: Equatable, Sendable {
    case awaitingPermissionDot
    case errorDot
    case unreadDot
    case timerIcon
    case worktreeIcon
    case none
}

public enum OrbitMacCollapsedProjectBadge: Equatable, Sendable {
    case approval
    case running
    case unread
    case timer
    case count(Int)
    case none
}

/// Priority signal for curated mission workspaces (`hasConflict > awaitingPermission > error > running > unread > timer > idle`).
public enum OrbitMacCuratedWorkspaceSignal: Equatable, Sendable {
    case conflict
    case awaitingPermission(count: Int)
    case error(count: Int)
    case running(count: Int)
    case unread(count: Int)
    case timer(count: Int)
    case idle
}

/// Keyboard navigation entry extracted in display order from flattened sidebar rows.
public struct OrbitSidebarNavItem: Equatable, Hashable, Sendable {
    public let rowId: String
    public let threadKey: String
    public let hostId: String
    public let agentId: String
    public let title: String

    public init(rowId: String, threadKey: String, hostId: String, agentId: String, title: String) {
        self.rowId = rowId
        self.threadKey = threadKey
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
    }
}

/// Wire-safe drag-and-drop payload encoded as a prefixed JSON string for SwiftUI `.draggable`/`.dropDestination`.
public enum OrbitSidebarDragPayload: Codable, Equatable, Sendable {
    public static let wirePrefix = "orbit-sidebar-dnd-v1:"

    case pinnedConversation(threadKey: String, hostId: String, agentId: String)
    case project(projectId: String, hostId: String, sortOrderKey: String)
    case conversation(
        threadKey: String,
        hostId: String,
        agentId: String,
        projectId: String,
        sourceWorkspaceId: String?,
        scopeKey: String
    )

    public func encodeWireString() -> String {
        guard let data = try? JSONEncoder().encode(self),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }
        return Self.wirePrefix + json
    }

    public static func decode(from wire: String) -> OrbitSidebarDragPayload? {
        guard wire.hasPrefix(wirePrefix) else { return nil }
        let json = String(wire.dropFirst(wirePrefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(OrbitSidebarDragPayload.self, from: data)
    }
}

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
            runtimeParts.append(model)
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
        if diffSec < 45 { return "now" }
        let mins = diffSec / 60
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

// MARK: - 120Hz Flat Virtualized Sidebar Row Models & Structural Cache

public struct OrbitSidebarConversationRowModel: Equatable, Sendable {
    public enum SectionKind: Equatable, Sendable {
        case attention
        case pinned
        case workspace
        case unclassified
    }

    public let threadKey: String
    public let hostId: String
    public let agentId: String
    public let title: String
    public let contextLabel: String?
    public let isPinned: Bool
    public let isSelected: Bool
    public let isUnread: Bool
    public let isRunning: Bool
    public let isAlertOrActive: Bool
    public let canQuickArchive: Bool
    public let leftGlyph: OrbitMacSidebarLeftGlyph
    public let worktreeBranch: String?
    public let updatedEpochSec: TimeInterval?
    public let leadingIndent: CGFloat
    public let projectId: String?
    public let workspaceId: String?
    public let scopeKey: String
    public let sectionKind: SectionKind
    public let cwd: String
    public let isWorktree: Bool
    public let isProjectGitRepo: Bool
    public let isSubagent: Bool
    public let isRoutedConversation: Bool
    public let isForegroundRunning: Bool
    public let hasUnsentDraft: Bool
    public let isKeyboardFocused: Bool
    public let isGroupedChild: Bool
    public let matchedTitleIndices: [Int]?
    public let tooltip: String

    public init(
        threadKey: String,
        hostId: String,
        agentId: String,
        title: String,
        contextLabel: String?,
        isPinned: Bool,
        isSelected: Bool,
        isUnread: Bool,
        isRunning: Bool,
        isAlertOrActive: Bool,
        canQuickArchive: Bool,
        leftGlyph: OrbitMacSidebarLeftGlyph,
        worktreeBranch: String?,
        updatedEpochSec: TimeInterval?,
        leadingIndent: CGFloat,
        projectId: String?,
        workspaceId: String?,
        scopeKey: String,
        sectionKind: SectionKind,
        cwd: String,
        isWorktree: Bool,
        isProjectGitRepo: Bool,
        isSubagent: Bool,
        isRoutedConversation: Bool,
        isForegroundRunning: Bool,
        hasUnsentDraft: Bool,
        isKeyboardFocused: Bool,
        isGroupedChild: Bool,
        matchedTitleIndices: [Int]?,
        tooltip: String = ""
    ) {
        self.threadKey = threadKey
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.contextLabel = contextLabel
        self.isPinned = isPinned
        self.isSelected = isSelected
        self.isUnread = isUnread
        self.isRunning = isRunning
        self.isAlertOrActive = isAlertOrActive
        self.canQuickArchive = canQuickArchive
        self.leftGlyph = leftGlyph
        self.worktreeBranch = worktreeBranch
        self.updatedEpochSec = updatedEpochSec
        self.leadingIndent = leadingIndent
        self.projectId = projectId
        self.workspaceId = workspaceId
        self.scopeKey = scopeKey
        self.sectionKind = sectionKind
        self.cwd = cwd
        self.isWorktree = isWorktree
        self.isProjectGitRepo = isProjectGitRepo
        self.isSubagent = isSubagent
        self.isRoutedConversation = isRoutedConversation
        self.isForegroundRunning = isForegroundRunning
        self.hasUnsentDraft = hasUnsentDraft
        self.isKeyboardFocused = isKeyboardFocused
        self.isGroupedChild = isGroupedChild
        self.matchedTitleIndices = matchedTitleIndices
        self.tooltip = tooltip
    }
}

public struct OrbitSidebarProjectHeaderModel: Equatable, Sendable {
    public let projectId: String
    public let hostId: String
    public let name: String
    public let primaryCwd: String
    public let pinnedProjectId: String?
    public let hostDisplayName: String?
    public let hostConnectionState: FfiConnectionState?
    public let showHostName: Bool
    public let isHostDisconnected: Bool
    public let isCollapsed: Bool
    public let collapsedHasSelectedChild: Bool
    public let collapsedBadge: OrbitMacCollapsedProjectBadge
    public let isLocalHost: Bool
    public let sshAlias: String?
    public let isGitRepo: Bool
    public let isOrganizing: Bool
    public let organizeStatusMessage: String?
    public let unclassifiedAgentIds: [String]
    public let activeConversationCount: Int
    public let runningConversationCount: Int
    public let sortOrderKey: String
    public let canReorder: Bool
}

public struct OrbitSidebarWorkspaceHeaderModel: Equatable, Sendable {
    public let projectId: String
    public let workspaceId: String
    public let title: String
    public let peerCount: UInt32
    public let leadingIndent: CGFloat
    public let isCollapsed: Bool
    public let collapsedHasSelectedMember: Bool
    public let hostId: String
    public let cwd: String
    public let gitBranch: String?
    public let isWorktree: Bool
    public let isCurated: Bool
    public let isLocalHost: Bool
    public let sshAlias: String?
    public let hasConflict: Bool
    public let signal: OrbitMacCuratedWorkspaceSignal
    public let soleMemberSubtitle: String?
    public let activeMemberCount: Int
    public let runningMemberCount: Int
    public let primaryAgentId: String?
    public let isProjectGitRepo: Bool
    public let scopeKey: String
}

public enum OrbitSidebarFlatRow: Identifiable, Equatable, Sendable {
    case attentionHeader(count: Int)
    case pinnedHeader(count: Int)
    case projectsHeader(projectCount: Int, hasFilterActive: Bool, anyProjectExpanded: Bool)
    case filterBanner
    case projectHeader(OrbitSidebarProjectHeaderModel)
    case inlineCreateGroup(projectId: String, hostId: String, projectRoot: String, moveAgentId: String?)
    case workspaceHeader(OrbitSidebarWorkspaceHeaderModel)
    case workspaceEmptyHint(projectId: String, workspaceId: String, allMembersPromoted: Bool)
    case conversation(OrbitSidebarConversationRowModel)
    case projectEmptyFiltered(projectId: String)
    case projectEmptyAction(projectId: String, hostId: String, primaryCwd: String)
    case projectShowMore(projectId: String, hiddenCount: Int)
    case projectShowLess(projectId: String)
    case emptyProjects(hasFilterActive: Bool)
    case emptyFilterResults(query: String)

    public var id: String {
        switch self {
        case .attentionHeader:
            return "__orbit_hdr_attention__"
        case .pinnedHeader:
            return "__orbit_hdr_pinned__"
        case .projectsHeader:
            return "__orbit_hdr_projects__"
        case .filterBanner:
            return "__orbit_filter_banner__"
        case let .projectHeader(m):
            return "__orbit_proj__::\(m.projectId)"
        case let .inlineCreateGroup(projectId, _, _, _):
            return "__orbit_new_grp__::\(projectId)"
        case let .workspaceHeader(m):
            return "__orbit_ws__::\(m.projectId)::\(m.workspaceId)"
        case let .workspaceEmptyHint(projectId, workspaceId, _):
            return "__orbit_ws_empty__::\(projectId)::\(workspaceId)"
        case let .conversation(m):
            // Uses canonical `hostId::agentId` thread key so `ScrollViewProxy.scrollTo(threadKey)` targets rows directly.
            return m.threadKey
        case let .projectEmptyFiltered(projectId):
            return "__orbit_empty_filt__::\(projectId)"
        case let .projectEmptyAction(projectId, _, _):
            return "__orbit_empty_act__::\(projectId)"
        case let .projectShowMore(projectId, _):
            return "__orbit_more__::\(projectId)"
        case let .projectShowLess(projectId):
            return "__orbit_less__::\(projectId)"
        case .emptyProjects:
            return "__orbit_empty_projects__"
        case .emptyFilterResults:
            return "__orbit_empty_filter_results__"
        }
    }
}

/// Precomputed structural sidebar index rebuilt ONLY when `sidebar.revision` or `hosts` changes
/// (NOT when selection, collapse state, or hover changes).
public final class OrbitMacSidebarStructuralIndex {
    public struct ParsedConversation {
        public let item: FfiSidebarConversation
        public let threadKey: String
        public let title: String
        public let updatedEpochSec: TimeInterval?
    }

    public struct ParsedWorkspace {
        public let workspace: FfiSidebarWorkspaceGroup
        public let visibleMembers: [ParsedConversation]
        public let allMembers: [ParsedConversation]
    }

    public struct ParsedProject {
        public let project: FfiSidebarProjectGroup
        public let allVisible: [FfiSidebarConversation]
        public let unclassified: [ParsedConversation]
        public let curatedWorkspaces: [ParsedWorkspace]
    }

    public let sidebarRevision: UInt64
    public let rawSidebar: FfiFleetSidebar?
    public let hostsSignature: Int
    public let hostsById: [String: FfiHostCard]
    public let multiHost: Bool
    public let attentionItems: [ParsedConversation]
    public let pinnedItems: [ParsedConversation]
    public let promotedKeys: Set<String>
    public let projectNameByThreadKey: [String: String]
    public let projectIdByThreadKey: [String: String]
    public let workspaceTitleByThreadKey: [String: String]
    public let projectById: [String: FfiSidebarProjectGroup]
    public let workspaceByKey: [String: FfiSidebarWorkspaceGroup]
    public let conversationByKey: [String: FfiSidebarConversation]
    public let projects: [ParsedProject]

    public init(sidebar: FfiFleetSidebar?, hosts: [FfiHostCard], hostsSignature: Int = 0) {
        self.sidebarRevision = sidebar?.revision ?? 0
        self.rawSidebar = sidebar
        self.hostsSignature = hostsSignature
        var hostMap: [String: FfiHostCard] = Dictionary(minimumCapacity: hosts.count)
        for h in hosts {
            hostMap[h.hostId] = h
        }
        self.hostsById = hostMap
        self.multiHost = hosts.count > 1

        let rawProjects = sidebar?.projects ?? []
        var nameByThread: [String: String] = [:]
        var projIdByThread: [String: String] = [:]
        var wsTitleByThread: [String: String] = [:]
        var projById: [String: FfiSidebarProjectGroup] = Dictionary(minimumCapacity: rawProjects.count)
        var wsByKey: [String: FfiSidebarWorkspaceGroup] = [:]
        var convByKey: [String: FfiSidebarConversation] = [:]

        for project in rawProjects {
            projById[project.id] = project
            for ws in project.workspaces {
                wsByKey[OrbitMacSidebarPresentation.workspaceKey(hostId: project.hostId, workspaceId: ws.workspaceId)] = ws
                for conv in ws.conversations {
                    let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                    convByKey[key] = conv
                    if nameByThread[key] == nil { nameByThread[key] = project.name }
                    if projIdByThread[key] == nil { projIdByThread[key] = project.id }
                    if ws.isCurated && wsTitleByThread[key] == nil && !ws.title.isEmpty {
                        wsTitleByThread[key] = ws.title
                    }
                }
            }
            for conv in project.conversations {
                let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                if convByKey[key] == nil { convByKey[key] = conv }
                if nameByThread[key] == nil { nameByThread[key] = project.name }
                if projIdByThread[key] == nil { projIdByThread[key] = project.id }
            }
            for conv in project.unclassifiedConversations {
                let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                if convByKey[key] == nil { convByKey[key] = conv }
                if nameByThread[key] == nil { nameByThread[key] = project.name }
                if projIdByThread[key] == nil { projIdByThread[key] = project.id }
            }
        }
        for conv in (sidebar?.needsAttention ?? []) + (sidebar?.pinnedConversations ?? []) {
            let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
            if convByKey[key] == nil { convByKey[key] = conv }
        }

        self.projectNameByThreadKey = nameByThread
        self.projectIdByThreadKey = projIdByThread
        self.workspaceTitleByThreadKey = wsTitleByThread
        self.projectById = projById
        self.workspaceByKey = wsByKey
        self.conversationByKey = convByKey

        func parse(_ conv: FfiSidebarConversation) -> ParsedConversation {
            ParsedConversation(
                item: conv,
                threadKey: OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId),
                title: OrbitMacSidebarPresentation.effectiveTitle(for: conv.agent),
                updatedEpochSec: OrbitMacSidebarPresentation.parseRfc3339EpochSec(conv.agent.updatedAtRfc3339)
            )
        }

        // Enforce a single global `seenThreadKeys` across Attention -> Pinned -> Curated Workspaces
        // -> Unclassified so a flat `LazyVStack` can never emit duplicate conversation IDs.
        var seenThreadKeys: Set<String> = []

        var attention: [ParsedConversation] = []
        for conv in sidebar?.needsAttention ?? [] {
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(conv.agent) else { continue }
            let parsed = parse(conv)
            guard seenThreadKeys.insert(parsed.threadKey).inserted else { continue }
            attention.append(parsed)
        }
        self.attentionItems = attention

        var pinned: [ParsedConversation] = []
        for conv in sidebar?.pinnedConversations ?? [] {
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(conv.agent) else { continue }
            let parsed = parse(conv)
            guard seenThreadKeys.insert(parsed.threadKey).inserted else { continue }
            pinned.append(parsed)
        }
        self.pinnedItems = pinned

        let promoted = seenThreadKeys
        self.promotedKeys = promoted

        var seenProjectIds: Set<String> = []
        var parsedProjects: [ParsedProject] = []
        parsedProjects.reserveCapacity(rawProjects.count)
        for project in rawProjects {
            guard seenProjectIds.insert(project.id).inserted else { continue }
            let allVisible = OrbitMacSidebarPresentation.allVisibleConversations(for: project)

            var seenWorkspaceIds: Set<String> = []
            let curated: [ParsedWorkspace] = project.workspaces.compactMap { ws in
                guard ws.isCurated, seenWorkspaceIds.insert(ws.workspaceId).inserted else { return nil }
                var seenInWs: Set<String> = []
                var allWsMembers: [ParsedConversation] = []
                var unpromotedMembers: [ParsedConversation] = []
                for conv in ws.conversations where OrbitMacSidebarPresentation.isVisibleSidebarCard(conv.agent) {
                    let parsed = parse(conv)
                    if seenInWs.insert(parsed.threadKey).inserted {
                        allWsMembers.append(parsed)
                    }
                    if seenThreadKeys.insert(parsed.threadKey).inserted {
                        unpromotedMembers.append(parsed)
                    }
                }
                return ParsedWorkspace(
                    workspace: ws,
                    visibleMembers: unpromotedMembers,
                    allMembers: allWsMembers
                )
            }

            let unclassifiedRaw = OrbitMacSidebarPresentation.visibleUnclassifiedConversations(
                for: project,
                promotedKeys: promoted
            )
            var unclassified: [ParsedConversation] = []
            unclassified.reserveCapacity(unclassifiedRaw.count)
            for conv in unclassifiedRaw {
                let parsed = parse(conv)
                guard seenThreadKeys.insert(parsed.threadKey).inserted else { continue }
                unclassified.append(parsed)
            }

            parsedProjects.append(
                ParsedProject(
                    project: project,
                    allVisible: allVisible,
                    unclassified: unclassified,
                    curatedWorkspaces: curated
                )
            )
        }
        self.projects = parsedProjects
    }

    public static func hostsFingerprint(_ hosts: [FfiHostCard]) -> Int {
        var hasher = Hasher()
        hasher.combine(hosts.count)
        for h in hosts {
            hasher.combine(h.hostId)
            hasher.combine(h.displayName)
            hasher.combine(h.connectionState)
            hasher.combine(h.isLocal)
        }
        return hasher.finalize()
    }

    /// Flattens the cached structural index into deterministic `OrbitSidebarFlatRow` items suitable
    /// for a single virtualized `LazyVStack`, doing zero date parsing or subagent filtering.
    public func buildFlatRows(
        selectedHostId: String?,
        selectedAgentId: String?,
        activeCwd: String? = nil,
        isConversationMode: Bool,
        isDraftNewSession: Bool,
        hasFilterActive: Bool,
        bootIsReady: Bool,
        isProjectCollapsed: (FfiSidebarProjectGroup) -> Bool,
        collapsedWorkspaceIds: Set<String>,
        expandedMoreProjectIds: Set<String>,
        isWorkspaceExpanded: ((FfiSidebarWorkspaceGroup) -> Bool)? = nil,
        filterQuery: String = "",
        nonEmptyDraftKeys: Set<String> = [],
        keyboardFocusedKey: String? = nil,
        hiddenProjectKeys: Set<String> = [],
        threadManualOrder: [String: [String]] = [:],
        sortMode: FfiSidebarProjectSort = .recent,
        organizeStatusByProjectKey: [String: FfiWorkspaceOrganizeStatus] = [:],
        hostDetailsById: [String: FfiHostDetail] = [:],
        inlineCreateGroupTarget: OrbitMacInlineCreateGroupTarget? = nil
    ) -> [OrbitSidebarFlatRow] {
        let trimmedFilter = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isTextFiltering = !trimmedFilter.isEmpty

        let visibleProjects: [ParsedProject] = projects.filter { parsed in
            !OrbitMacSidebarPresentation.isProjectHiddenByOverlay(
                project: parsed.project,
                allVisibleConversations: parsed.allVisible,
                hiddenProjectKeys: hiddenProjectKeys,
                selectedHostId: selectedHostId,
                activeCwd: activeCwd
            )
        }

        var rows: [OrbitSidebarFlatRow] = []
        let estimatedCap = attentionItems.count + pinnedItems.count + visibleProjects.count * 6 + 4
        rows.reserveCapacity(estimatedCap)
        var seenRowIds: Set<String> = []
        seenRowIds.reserveCapacity(estimatedCap)

        func appendUnique(_ row: OrbitSidebarFlatRow) {
            if seenRowIds.insert(row.id).inserted {
                rows.append(row)
            }
        }

        func resolveHostName(for hostId: String) -> String {
            hostsById[hostId]?.displayName ?? ""
        }

        func makeConvModel(
            _ parsed: ParsedConversation,
            contextLabel: String?,
            isPinned: Bool,
            leadingIndent: CGFloat,
            projectId: String?,
            workspaceId: String?,
            scopeKey: String,
            sectionKind: OrbitSidebarConversationRowModel.SectionKind,
            isGroupedChild: Bool,
            matchedTitleIndices: [Int]?
        ) -> OrbitSidebarConversationRowModel {
            let item = parsed.item
            let isSelected = isConversationMode
                && !isDraftNewSession
                && selectedHostId == item.hostId
                && selectedAgentId == item.agent.agentId
            let isUnread = OrbitMacSidebarPresentation.isEffectiveUnread(
                conversation: item,
                selectedHostId: selectedHostId,
                selectedAgentId: selectedAgentId,
                isConversationMode: isConversationMode,
                isDraftNewSession: isDraftNewSession
            )
            let leftGlyph = OrbitMacSidebarPresentation.resolveLeftGlyph(
                agent: item.agent,
                isWorktree: item.isWorktree,
                isUnread: isUnread
            )
            let isRunning = item.agent.isRunningOrAsync
            let isAlertOrActive = isRunning
                || item.agent.isAwaitingPermission
                || item.agent.isErrorState
            let hasUnsentDraft = OrbitMacSidebarPresentation.hasUnsentDraft(
                hostId: item.hostId,
                agentId: item.agent.agentId,
                isSelected: isSelected,
                nonEmptyDraftKeys: nonEmptyDraftKeys
            )
            let resolvedProjectId = projectId ?? projectIdByThreadKey[parsed.threadKey]
            let project = resolvedProjectId.flatMap { projectById[$0] }
            let isProjectGitRepo = (project?.isGitRepo ?? false)
                || item.isWorktree
                || (item.agent.worktreeBranch?.isEmpty == false)

            return OrbitSidebarConversationRowModel(
                threadKey: parsed.threadKey,
                hostId: item.hostId,
                agentId: item.agent.agentId,
                title: parsed.title,
                contextLabel: contextLabel,
                isPinned: isPinned,
                isSelected: isSelected,
                isUnread: isUnread,
                isRunning: isRunning,
                isAlertOrActive: isAlertOrActive,
                canQuickArchive: item.agent.canQuickArchive,
                leftGlyph: leftGlyph,
                worktreeBranch: item.agent.worktreeBranch,
                updatedEpochSec: parsed.updatedEpochSec,
                leadingIndent: leadingIndent,
                projectId: resolvedProjectId,
                workspaceId: workspaceId ?? (item.agent.workspaceId.isEmpty ? nil : item.agent.workspaceId),
                scopeKey: scopeKey,
                sectionKind: sectionKind,
                cwd: item.agent.cwd,
                isWorktree: item.isWorktree || (item.agent.worktreeBranch?.isEmpty == false),
                isProjectGitRepo: isProjectGitRepo,
                isSubagent: item.agent.parentAgentId != nil && !item.agent.isRoutedConversation,
                isRoutedConversation: item.agent.isRoutedConversation,
                isForegroundRunning: item.agent.isForegroundRunning,
                hasUnsentDraft: hasUnsentDraft,
                isKeyboardFocused: keyboardFocusedKey == parsed.threadKey,
                isGroupedChild: isGroupedChild,
                matchedTitleIndices: matchedTitleIndices,
                tooltip: ""
            )
        }

        // 1. Needs Attention
        let filteredAttention: [(ParsedConversation, [Int]?)] = attentionItems.compactMap { parsed in
            guard isTextFiltering else { return (parsed, nil) }
            let projName = projectNameByThreadKey[parsed.threadKey] ?? OrbitPathLogic.basename(parsed.item.agent.cwd)
            let res = OrbitMacSidebarPresentation.matchConversation(
                parsed.item,
                title: parsed.title,
                projectName: projName,
                hostDisplayName: resolveHostName(for: parsed.item.hostId),
                groupTitle: workspaceTitleByThreadKey[parsed.threadKey],
                filterQuery: trimmedFilter
            )
            return res.matched ? (parsed, res.titleIndices) : nil
        }
        if !filteredAttention.isEmpty {
            appendUnique(.attentionHeader(count: filteredAttention.count))
            for (parsed, indices) in filteredAttention {
                let ctx = projectNameByThreadKey[parsed.threadKey] ?? OrbitPathLogic.basename(parsed.item.agent.cwd)
                appendUnique(
                    .conversation(
                        makeConvModel(
                            parsed,
                            contextLabel: ctx,
                            isPinned: parsed.item.isPinned || parsed.item.agent.isPinned,
                            leadingIndent: 0,
                            projectId: projectIdByThreadKey[parsed.threadKey],
                            workspaceId: nil,
                            scopeKey: "__attention__",
                            sectionKind: .attention,
                            isGroupedChild: false,
                            matchedTitleIndices: indices
                        )
                    )
                )
            }
        }

        // 2. Pinned (Rust `pinned_order` SSOT from `sidebar.pinnedConversations`)
        let filteredPinned: [(ParsedConversation, [Int]?)] = pinnedItems.compactMap { parsed in
            guard isTextFiltering else { return (parsed, nil) }
            let projName = projectNameByThreadKey[parsed.threadKey] ?? OrbitPathLogic.basename(parsed.item.agent.cwd)
            let res = OrbitMacSidebarPresentation.matchConversation(
                parsed.item,
                title: parsed.title,
                projectName: projName,
                hostDisplayName: resolveHostName(for: parsed.item.hostId),
                groupTitle: workspaceTitleByThreadKey[parsed.threadKey],
                filterQuery: trimmedFilter
            )
            return res.matched ? (parsed, res.titleIndices) : nil
        }
        if !filteredPinned.isEmpty {
            appendUnique(.pinnedHeader(count: filteredPinned.count))
            let showProjectCtx = visibleProjects.count > 1
            for (parsed, indices) in filteredPinned {
                let ctx = showProjectCtx
                    ? (projectNameByThreadKey[parsed.threadKey] ?? OrbitPathLogic.basename(parsed.item.agent.cwd))
                    : nil
                appendUnique(
                    .conversation(
                        makeConvModel(
                            parsed,
                            contextLabel: ctx,
                            isPinned: true,
                            leadingIndent: 0,
                            projectId: projectIdByThreadKey[parsed.threadKey],
                            workspaceId: nil,
                            scopeKey: "__pinned__",
                            sectionKind: .pinned,
                            isGroupedChild: false,
                            matchedTitleIndices: indices
                        )
                    )
                )
            }
        }

        // 3. Projects section header + active filter banner
        let anyProjectExpanded = visibleProjects.contains { !isProjectCollapsed($0.project) }
        appendUnique(
            .projectsHeader(
                projectCount: visibleProjects.count,
                hasFilterActive: hasFilterActive,
                anyProjectExpanded: anyProjectExpanded
            )
        )
        if hasFilterActive {
            appendUnique(.filterBanner)
        }

        if visibleProjects.isEmpty {
            if isTextFiltering {
                if filteredAttention.isEmpty && filteredPinned.isEmpty {
                    appendUnique(.emptyFilterResults(query: trimmedFilter))
                }
            } else if bootIsReady {
                appendUnique(.emptyProjects(hasFilterActive: hasFilterActive))
            }
            return rows
        }

        let maxVisible = OrbitMacSidebarPresentation.maxVisibleConversationsPerProject
        var totalFilteredConversationMatches = filteredAttention.count + filteredPinned.count

        for parsedProject in visibleProjects {
            let project = parsedProject.project
            let host = hostsById[project.hostId]
            let hostName = host?.displayName ?? ""
            let projectScopeKey = project.scopeKey.isEmpty ? project.id : project.scopeKey

            // Apply manual ordering in `.manual` sort mode.
            let orderedUnclassified: [ParsedConversation] = sortMode == .manual
                ? OrbitMacSidebarPresentation.applyManualOrder(
                    parsedProject.unclassified,
                    orderedIds: threadManualOrder[projectScopeKey],
                    idOf: { $0.item.agent.agentId }
                )
                : parsedProject.unclassified

            // Filter curated workspaces and unclassified conversations when inline text filter is active.
            struct FilteredWorkspace {
                let parsed: ParsedWorkspace
                let members: [(ParsedConversation, [Int]?)]
            }
            let filteredWorkspaces: [FilteredWorkspace] = parsedProject.curatedWorkspaces.compactMap { parsedWs in
                let ws = parsedWs.workspace
                let wsScope = ws.scopeKey.isEmpty
                    ? OrbitMacSidebarPresentation.workspaceKey(hostId: project.hostId, workspaceId: ws.workspaceId)
                    : ws.scopeKey
                let orderedMembers = sortMode == .manual
                    ? OrbitMacSidebarPresentation.applyManualOrder(
                        parsedWs.visibleMembers,
                        orderedIds: threadManualOrder[wsScope],
                        idOf: { $0.item.agent.agentId }
                    )
                    : parsedWs.visibleMembers
                guard isTextFiltering else {
                    return FilteredWorkspace(parsed: parsedWs, members: orderedMembers.map { ($0, nil) })
                }
                let wsTitleMatched = OrbitSidebarFilterLogic.matchSidebarThread(
                    trimmedFilter: trimmedFilter,
                    effectiveTitle: ws.title,
                    projectName: project.name,
                    hostDisplayName: hostName,
                    hostId: project.hostId,
                    provider: nil,
                    providerLabel: nil,
                    branch: ws.gitBranch,
                    handle: nil,
                    groupTitle: ws.title
                ).matched

                let matchedUnpromotedMembers: [(ParsedConversation, [Int]?)] = orderedMembers.compactMap { member in
                    let res = OrbitMacSidebarPresentation.matchConversation(
                        member.item,
                        title: member.title,
                        projectName: project.name,
                        hostDisplayName: hostName,
                        groupTitle: ws.title,
                        filterQuery: trimmedFilter
                    )
                    return res.matched ? (member, res.titleIndices) : nil
                }

                // Also evaluate pinned / needs-attention members of this workspace so promoted-only
                // workspaces remain visible during search (`⌘⇧F`).
                let hasMatchedPromotedMember: Bool = {
                    guard matchedUnpromotedMembers.isEmpty && !wsTitleMatched else { return false }
                    return parsedWs.allMembers.contains { member in
                        guard promotedKeys.contains(member.threadKey) else { return false }
                        return OrbitMacSidebarPresentation.matchConversation(
                            member.item,
                            title: member.title,
                            projectName: project.name,
                            hostDisplayName: hostName,
                            groupTitle: ws.title,
                            filterQuery: trimmedFilter
                        ).matched
                    }
                }()

                guard wsTitleMatched || !matchedUnpromotedMembers.isEmpty || hasMatchedPromotedMember else {
                    return nil
                }
                let effectiveMembers: [(ParsedConversation, [Int]?)] = {
                    if !matchedUnpromotedMembers.isEmpty {
                        return matchedUnpromotedMembers
                    }
                    if wsTitleMatched {
                        return orderedMembers.map { ($0, nil) }
                    }
                    return []
                }()
                return FilteredWorkspace(parsed: parsedWs, members: effectiveMembers)
            }

            let filteredUnclassified: [(ParsedConversation, [Int]?)] = orderedUnclassified.compactMap { parsed in
                guard isTextFiltering else { return (parsed, nil) }
                let res = OrbitMacSidebarPresentation.matchConversation(
                    parsed.item,
                    title: parsed.title,
                    projectName: project.name,
                    hostDisplayName: hostName,
                    groupTitle: nil,
                    filterQuery: trimmedFilter
                )
                return res.matched ? (parsed, res.titleIndices) : nil
            }

            if isTextFiltering {
                let projectMatchCount = filteredUnclassified.count
                    + filteredWorkspaces.reduce(0) { $0 + max(1, $1.members.count) }
                guard projectMatchCount > 0 else { continue }
                totalFilteredConversationMatches += projectMatchCount
            }

            let isCreatingGroupHere = inlineCreateGroupTarget?.projectId == project.id
            let isCollapsed = (isTextFiltering || isCreatingGroupHere) ? false : isProjectCollapsed(project)
            let isHostDisconnected = multiHost && host?.connectionState == .disconnected
            let showHostName = host != nil && (multiHost || host?.isLocal == false)
            let collapsedBadge: OrbitMacCollapsedProjectBadge = isCollapsed
                ? OrbitMacSidebarPresentation.resolveCollapsedProjectBadge(
                    conversations: parsedProject.allVisible,
                    selectedHostId: selectedHostId,
                    selectedAgentId: selectedAgentId,
                    isConversationMode: isConversationMode,
                    isDraftNewSession: isDraftNewSession
                )
                : .none
            let collapsedHasSelectedChild = isCollapsed && isConversationMode && !isDraftNewSession
                && parsedProject.allVisible.contains { conv in
                    guard conv.hostId == selectedHostId && conv.agent.agentId == selectedAgentId else {
                        return false
                    }
                    let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                    return !promotedKeys.contains(key)
                }

            let organizeStatus: FfiWorkspaceOrganizeStatus? = {
                let normPrimary = OrbitProjectMatcher.normalizeProjectPath(project.primaryCwd)
                let projectKey = "\(project.hostId)::\(normPrimary)"
                if let cached = organizeStatusByProjectKey[projectKey] {
                    return cached
                }
                guard let statusMap = hostDetailsById[project.hostId]?.workspaceOrganizeStatus else { return nil }
                if let direct = statusMap[project.primaryCwd] { return direct }
                return statusMap.values.first {
                    OrbitProjectMatcher.normalizeProjectPath($0.projectRoot) == normPrimary
                }
            }()
            let isOrganizing = organizeStatus?.phase == .running
            let runningCount = parsedProject.allVisible.reduce(into: 0) { acc, conv in
                if conv.agent.isRunningOrAsync { acc += 1 }
            }

            appendUnique(
                .projectHeader(
                    OrbitSidebarProjectHeaderModel(
                        projectId: project.id,
                        hostId: project.hostId,
                        name: project.name,
                        primaryCwd: project.primaryCwd,
                        pinnedProjectId: project.pinnedProjectId,
                        hostDisplayName: host?.displayName,
                        hostConnectionState: host?.connectionState,
                        showHostName: showHostName,
                        isHostDisconnected: isHostDisconnected,
                        isCollapsed: isCollapsed,
                        collapsedHasSelectedChild: collapsedHasSelectedChild,
                        collapsedBadge: collapsedBadge,
                        isLocalHost: host?.isLocal ?? true,
                        sshAlias: host?.sshAlias,
                        isGitRepo: project.isGitRepo,
                        isOrganizing: isOrganizing,
                        organizeStatusMessage: isOrganizing ? organizeStatus?.message : nil,
                        unclassifiedAgentIds: parsedProject.unclassified.map(\.item.agent.agentId),
                        activeConversationCount: parsedProject.allVisible.count,
                        runningConversationCount: runningCount,
                        sortOrderKey: project.sortOrderKey.isEmpty ? project.id : project.sortOrderKey,
                        canReorder: visibleProjects.count > 1 && !isTextFiltering
                    )
                )
            )

            guard !isCollapsed else { continue }

            if let groupTarget = inlineCreateGroupTarget, groupTarget.projectId == project.id {
                appendUnique(
                    .inlineCreateGroup(
                        projectId: groupTarget.projectId,
                        hostId: groupTarget.hostId,
                        projectRoot: groupTarget.projectRoot,
                        moveAgentId: groupTarget.moveAgentId
                    )
                )
            }

            let selectedUnclassifiedIdx = filteredUnclassified.firstIndex { parsed, _ in
                isConversationMode
                    && !isDraftNewSession
                    && selectedHostId == parsed.item.hostId
                    && selectedAgentId == parsed.item.agent.agentId
            } ?? -1
            let expandedMore = expandedMoreProjectIds.contains(project.id)
            let isExpandedAll = expandedMore || hasFilterActive || isTextFiltering || selectedUnclassifiedIdx >= maxVisible
            let visibleCount = isExpandedAll ? filteredUnclassified.count : min(filteredUnclassified.count, maxVisible)
            let hiddenCount = max(0, filteredUnclassified.count - maxVisible)

            if filteredWorkspaces.isEmpty && visibleCount == 0 && !isCreatingGroupHere {
                if hasFilterActive {
                    appendUnique(.projectEmptyFiltered(projectId: project.id))
                } else {
                    appendUnique(
                        .projectEmptyAction(
                            projectId: project.id,
                            hostId: project.hostId,
                            primaryCwd: project.primaryCwd
                        )
                    )
                }
                continue
            }

            for filteredWs in filteredWorkspaces {
                let ws = filteredWs.parsed.workspace
                let wsScope = ws.scopeKey.isEmpty
                    ? OrbitMacSidebarPresentation.workspaceKey(hostId: project.hostId, workspaceId: ws.workspaceId)
                    : ws.scopeKey
                // Force-expand curated workspaces while `.activeUnread` or inline text filter is active.
                let wsExpanded: Bool = {
                    if hasFilterActive || isTextFiltering {
                        return true
                    }
                    if let isWorkspaceExpanded {
                        return isWorkspaceExpanded(ws)
                    }
                    return !collapsedWorkspaceIds.contains(ws.workspaceId)
                }()
                let wsCollapsed = !wsExpanded
                let wsSelectedMember = wsCollapsed
                    && isConversationMode
                    && !isDraftNewSession
                    && ws.conversations.contains {
                        $0.hostId == selectedHostId && $0.agent.agentId == selectedAgentId
                    }
                let wsSignal = OrbitMacSidebarPresentation.resolveCuratedWorkspaceSignal(
                    workspace: ws,
                    selectedHostId: selectedHostId,
                    selectedAgentId: selectedAgentId,
                    isConversationMode: isConversationMode,
                    isDraftNewSession: isDraftNewSession
                )
                let visibleWsConvs = ws.conversations.filter { OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent) }
                let soleSubtitle: String? = visibleWsConvs.count == 1
                    ? OrbitWorkspaceNavigationLogic.soleMemberSubtitle(
                        workspaceTitle: ws.title,
                        soleMemberTitle: OrbitMacSidebarPresentation.effectiveTitle(for: visibleWsConvs[0].agent)
                    )
                    : nil
                let wsRunningCount = visibleWsConvs.reduce(into: 0) { acc, conv in
                    if conv.agent.isRunningOrAsync { acc += 1 }
                }

                appendUnique(
                    .workspaceHeader(
                        OrbitSidebarWorkspaceHeaderModel(
                            projectId: project.id,
                            workspaceId: ws.workspaceId,
                            title: ws.title,
                            peerCount: max(ws.peerCount, UInt32(visibleWsConvs.count)),
                            leadingIndent: 10,
                            isCollapsed: wsCollapsed,
                            collapsedHasSelectedMember: wsSelectedMember,
                            hostId: project.hostId,
                            cwd: ws.cwd,
                            gitBranch: ws.gitBranch,
                            isWorktree: ws.isWorktree,
                            isCurated: ws.isCurated,
                            isLocalHost: host?.isLocal ?? true,
                            sshAlias: host?.sshAlias,
                            hasConflict: ws.hasConflict,
                            signal: wsSignal,
                            soleMemberSubtitle: soleSubtitle,
                            activeMemberCount: visibleWsConvs.count,
                            runningMemberCount: wsRunningCount,
                            primaryAgentId: visibleWsConvs.first?.agent.agentId,
                            isProjectGitRepo: project.isGitRepo || ws.isWorktree,
                            scopeKey: wsScope
                        )
                    )
                )
                if !wsCollapsed {
                    if filteredWs.members.isEmpty {
                        let allPromoted = !visibleWsConvs.isEmpty && visibleWsConvs.allSatisfy { conv in
                            promotedKeys.contains(
                                OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                            )
                        }
                        appendUnique(
                            .workspaceEmptyHint(
                                projectId: project.id,
                                workspaceId: ws.workspaceId,
                                allMembersPromoted: allPromoted
                            )
                        )
                    } else {
                        for (member, indices) in filteredWs.members {
                            appendUnique(
                                .conversation(
                                    makeConvModel(
                                        member,
                                        contextLabel: nil,
                                        isPinned: false,
                                        leadingIndent: 14,
                                        projectId: project.id,
                                        workspaceId: ws.workspaceId,
                                        scopeKey: wsScope,
                                        sectionKind: .workspace,
                                        isGroupedChild: true,
                                        matchedTitleIndices: indices
                                    )
                                )
                            )
                        }
                    }
                }
            }

            for idx in 0..<visibleCount {
                let (parsed, indices) = filteredUnclassified[idx]
                appendUnique(
                    .conversation(
                        makeConvModel(
                            parsed,
                            contextLabel: nil,
                            isPinned: false,
                            leadingIndent: 0,
                            projectId: project.id,
                            workspaceId: nil,
                            scopeKey: projectScopeKey,
                            sectionKind: .unclassified,
                            isGroupedChild: false,
                            matchedTitleIndices: indices
                        )
                    )
                )
            }

            if !isTextFiltering {
                if hiddenCount > 0 && !isExpandedAll {
                    appendUnique(.projectShowMore(projectId: project.id, hiddenCount: hiddenCount))
                } else if hiddenCount > 0 && expandedMore && !hasFilterActive && selectedUnclassifiedIdx < maxVisible {
                    appendUnique(.projectShowLess(projectId: project.id))
                }
            }
        }

        if isTextFiltering && totalFilteredConversationMatches == 0 {
            appendUnique(.emptyFilterResults(query: trimmedFilter))
        }

        return rows
    }
}
