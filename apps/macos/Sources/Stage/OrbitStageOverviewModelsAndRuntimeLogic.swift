import Foundation
import os
import OrbitAppleCore
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Native macOS Stage Overview Logic (1:1 Tauri Parity, Pure & Testable)

/// Collapsible section identifiers inside the right-side Stage Overview panel.
public enum OrbitOverviewSectionID: String, CaseIterable, Hashable, Sendable {
    case subagents
    case goals
    case tasks
    case pullRequests = "pull_requests"
    case artifacts
    case links
    case sideQuestions = "side_questions"
    case touchedFiles = "touched_files"

    /// Matches Tauri default (`overviewCollapsedSections`): only `touched_files` starts collapsed.
    public static let defaultCollapsed: Set<OrbitOverviewSectionID> = [.touchedFiles]
}

/// Reason-accurate live indicator for the Overview toolbar toggle when the panel is hidden.
public enum OrbitOverviewIndicatorTone: Equatable, Hashable, Sendable {
    case none
    case approval
    case running
    case goal
}

/// Layout geometry & docking resolution for the Stage Overview panel.
public struct OrbitOverviewDockLayout: Equatable, Sendable {
    public let canDock: Bool
    public let isVisible: Bool
    public let isDocked: Bool
    public let reserveWidth: CGFloat
    public let maxHeight: CGFloat

    public init(
        canDock: Bool,
        isVisible: Bool,
        isDocked: Bool,
        reserveWidth: CGFloat,
        maxHeight: CGFloat
    ) {
        self.canDock = canDock
        self.isVisible = isVisible
        self.isDocked = isDocked
        self.reserveWidth = reserveWidth
        self.maxHeight = maxHeight
    }
}

/// Single source of truth for Stage reading-lane horizontal insets, Outline Rail clearance,
/// and effective reading-column width — shared across `OrbitStageLaneReserveLayout`,
/// `OrbitStageBottomDockView`, `OrbitStageContainerViewController`, and split transitions
/// so prose and Composer always align to the exact same `0.0pt` edge from `360pt` to `2560pt`.
public enum OrbitStageLaneMetrics {
    public static let regularHorizontalInset: CGFloat = 34
    public static let compactHorizontalInset: CGFloat = 14
    /// Lane widths at or above this threshold preserve the full `34pt` desktop horizontal margin.
    public static let regularInsetMinLaneWidth: CGFloat = 520
    /// Lane widths at or below this threshold narrow smoothly to `14pt`, reclaiming `+40pt` for
    /// narrow Stage splits (`360–400pt`) without abrupt breakpoint snaps.
    public static let compactInsetMaxLaneWidth: CGFloat = 400
    /// Leading-edge Outline Rail (`x = 8..24pt`) stays visible whenever horizontal margin leaves
    /// clean separation from Stage prose and Composer (`laneWidth >= 460pt`).
    public static let outlineRailMinLaneWidth: CGFloat = 460

    public static func horizontalInset(forLaneWidth laneWidth: CGFloat, compactMode: Bool = false) -> CGFloat {
        if compactMode {
            return compactHorizontalInset
        }
        guard laneWidth.isFinite, laneWidth > 0 else {
            return regularHorizontalInset
        }
        if laneWidth >= regularInsetMinLaneWidth {
            return regularHorizontalInset
        }
        if laneWidth <= compactInsetMaxLaneWidth {
            return compactHorizontalInset
        }
        let t = (laneWidth - compactInsetMaxLaneWidth) / (regularInsetMinLaneWidth - compactInsetMaxLaneWidth)
        return (compactHorizontalInset + (regularHorizontalInset - compactHorizontalInset) * t).rounded()
    }

    public static func showsOutlineRail(forLaneWidth laneWidth: CGFloat) -> Bool {
        guard laneWidth.isFinite, laneWidth > 0 else { return true }
        return laneWidth >= outlineRailMinLaneWidth
    }

    public static func readingColumnWidth(
        forLaneWidth laneWidth: CGFloat,
        maxReadingWidth: CGFloat,
        compactMode: Bool = false,
        scrollerAllowance: CGFloat = 0
    ) -> CGFloat {
        let inset = horizontalInset(forLaneWidth: laneWidth, compactMode: compactMode)
        let clampedScroller = max(0, scrollerAllowance)
        return min(maxReadingWidth, max(1, laneWidth - inset * 2 - clampedScroller))
    }
}

/// Deterministic zero-intermediate-reflow Stage reading-lane geometry plan for animated
/// split-pane open/close transitions (Right Inspector & Left Sidebar):
/// - `conversationHostingView` & its `NSScrollView` stay permanently pinned to 100% full Stage width.
/// - Only the inner reading lane & Composer lock to `lockedLaneWidth = min(laneTo, capWidth)` at
///   Tick 0 and glide horizontally `startMinX → targetMinX` at 120Hz with 0 intermediate TextKit /
///   SwiftUI reflows and 0.0pt settle delta on completion.
public struct OrbitStageSplitTransitionPlan: Equatable, Sendable {
    public let startStageWidth: CGFloat
    public let targetStageWidth: CGFloat
    public let startOverviewReserve: CGFloat
    public let targetOverviewReserve: CGFloat
    public let lockedLaneWidth: CGFloat
    public let startMinX: CGFloat
    public let targetMinX: CGFloat
    public let readingColumnWidthChanges: Bool
    public let targetOverviewLayout: OrbitOverviewDockLayout
    /// Stage width threshold at which a newly docking Overview card may begin fading in
    /// without overlapping the expanding conversation column.
    public let overviewRevealStageWidth: CGFloat

    public init(
        startStageWidth: CGFloat,
        targetStageWidth: CGFloat,
        startOverviewReserve: CGFloat,
        targetOverviewReserve: CGFloat,
        lockedLaneWidth: CGFloat,
        startMinX: CGFloat,
        targetMinX: CGFloat,
        readingColumnWidthChanges: Bool,
        targetOverviewLayout: OrbitOverviewDockLayout,
        overviewRevealStageWidth: CGFloat
    ) {
        self.startStageWidth = startStageWidth
        self.targetStageWidth = targetStageWidth
        self.startOverviewReserve = startOverviewReserve
        self.targetOverviewReserve = targetOverviewReserve
        self.lockedLaneWidth = lockedLaneWidth
        self.startMinX = startMinX
        self.targetMinX = targetMinX
        self.readingColumnWidthChanges = readingColumnWidthChanges
        self.targetOverviewLayout = targetOverviewLayout
        self.overviewRevealStageWidth = overviewRevealStageWidth
    }

    public func progress(forStageWidth stageWidth: CGFloat) -> CGFloat {
        let delta = targetStageWidth - startStageWidth
        guard abs(delta) > 0.5 else { return 1.0 }
        return min(1.0, max(0.0, (stageWidth - startStageWidth) / delta))
    }

    /// Interpolates the horizontal origin (`minX`) of the width-locked reading lane strictly as a
    /// function of live `stageWidth` (zero phase drift).
    public func interpolatedMinX(forStageWidth stageWidth: CGFloat) -> CGFloat {
        let p = progress(forStageWidth: stageWidth)
        return startMinX + (targetMinX - startMinX) * p
    }
}

/// Aggregated subagent entry displayed inside the Overview panel's Live Runtime tier.
public struct OrbitOverviewSubagentItem: Identifiable, Equatable, Hashable, Sendable {
    public enum Status: Equatable, Hashable, Sendable {
        case running
        case awaitingPermission
        case completed
        case failed
        case denied
        case idle
    }

    public let id: String
    public let hostId: String
    public let hostName: String?
    public let childAgentId: String?
    public let title: String
    public let role: String
    public let provider: FfiProviderKind?
    public let model: String?
    public let status: Status
    public let isManaged: Bool
    public let updatedAtMs: Int64
    public let parentAgentId: String?
    public let parentHostId: String?
    public let depth: Int
    public let lineage: [OrbitSubagentLineageStep]
    public let avatarSlug: String?
    public let providerSubagentId: String?
    public let rawEntryId: String
    public let logPath: String?
    public let accountSlotId: String?

    public init(
        id: String,
        hostId: String,
        hostName: String?,
        childAgentId: String?,
        title: String,
        role: String,
        provider: FfiProviderKind?,
        model: String?,
        status: Status,
        isManaged: Bool,
        updatedAtMs: Int64,
        parentAgentId: String? = nil,
        parentHostId: String? = nil,
        depth: Int = 1,
        lineage: [OrbitSubagentLineageStep] = [],
        avatarSlug: String? = nil,
        providerSubagentId: String? = nil,
        rawEntryId: String = "",
        logPath: String? = nil,
        accountSlotId: String? = nil
    ) {
        self.id = id
        self.hostId = hostId
        self.hostName = hostName
        self.childAgentId = childAgentId
        self.title = title
        self.role = role
        self.provider = provider
        self.model = model
        self.status = status
        self.isManaged = isManaged
        self.updatedAtMs = updatedAtMs
        self.parentAgentId = parentAgentId
        self.parentHostId = parentHostId
        self.depth = max(1, min(OrbitSubagentTreeLogic.maxLineageDepth, depth))
        self.lineage = lineage
        self.avatarSlug = avatarSlug
        self.providerSubagentId = providerSubagentId
        self.rawEntryId = rawEntryId.isEmpty ? id : rawEntryId
        self.logPath = logPath
        self.accountSlotId = accountSlotId
    }

    public var isActive: Bool {
        status == .running || status == .awaitingPermission
    }

    public var isSettled: Bool {
        !isActive
    }

    /// Excludes volatile `updatedAtMs` so subagent streaming ticks never invalidate settled historical turns.
    public static func == (lhs: OrbitOverviewSubagentItem, rhs: OrbitOverviewSubagentItem) -> Bool {
        lhs.id == rhs.id
            && lhs.hostId == rhs.hostId
            && lhs.hostName == rhs.hostName
            && lhs.childAgentId == rhs.childAgentId
            && lhs.title == rhs.title
            && lhs.role == rhs.role
            && lhs.provider == rhs.provider
            && lhs.model == rhs.model
            && lhs.status == rhs.status
            && lhs.isManaged == rhs.isManaged
            && lhs.parentAgentId == rhs.parentAgentId
            && lhs.parentHostId == rhs.parentHostId
            && lhs.depth == rhs.depth
            && lhs.lineage == rhs.lineage
            && lhs.avatarSlug == rhs.avatarSlug
            && lhs.providerSubagentId == rhs.providerSubagentId
            && lhs.rawEntryId == rhs.rawEntryId
            && lhs.logPath == rhs.logPath
            && lhs.accountSlotId == rhs.accountSlotId
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(hostId)
        hasher.combine(hostName)
        hasher.combine(childAgentId)
        hasher.combine(title)
        hasher.combine(role)
        hasher.combine(provider)
        hasher.combine(model)
        hasher.combine(status)
        hasher.combine(isManaged)
        hasher.combine(parentAgentId)
        hasher.combine(parentHostId)
        hasher.combine(depth)
        hasher.combine(lineage)
        hasher.combine(avatarSlug)
        hasher.combine(providerSubagentId)
        hasher.combine(rawEntryId)
        hasher.combine(logPath)
        hasher.combine(accountSlotId)
    }

    /// Canonical seed matching Tauri Desktop `session-selectors.ts` (`childAgentId || providerSubagentId || callId || key`).
    public var avatarSeed: String {
        if let child = childAgentId, !child.isEmpty { return child }
        if let providerSub = providerSubagentId, !providerSub.isEmpty { return providerSub }
        if !rawEntryId.isEmpty { return rawEntryId }
        return id
    }

    public var avatarStatus: OrbitSubagentAvatarStatus {
        switch status {
        case .running: return .running
        case .awaitingPermission: return .awaitingPermission
        case .completed: return .completed
        case .failed: return .failed
        case .denied: return .canceled
        case .idle: return .idle
        }
    }
}

/// Aggregate diff statistics for the Overview panel's Modified / Touched Files section.
public struct OrbitOverviewTouchedFilesAggregate: Equatable, Sendable {
    public let fileCount: Int
    public let modifiedCount: Int
    public let additions: Int
    public let deletions: Int

    public init(fileCount: Int, modifiedCount: Int, additions: Int, deletions: Int) {
        self.fileCount = fileCount
        self.modifiedCount = modifiedCount
        self.additions = additions
        self.deletions = deletions
    }
}

/// Interaction target when tapping the inline Stage Activity Wave line.
public enum OrbitActivityWaveTapAction: Equatable, Sendable {
    case none
    case openSubagent(OrbitOverviewSubagentItem)
    case openOverviewSection(OrbitOverviewSectionID)
}

/// Rich Stage Activity Wave model linking directly to the highest-priority Overview section
/// (or straight to a sole active/awaiting subagent for one-click navigation).
public struct OrbitStageOverviewActivityWave: Equatable, Sendable {
    public let headline: String
    public let detail: String?
    public let hasRunningWork: Bool
    public let hasApprovalAlert: Bool
    public let primarySection: OrbitOverviewSectionID
    public let directSubagent: OrbitOverviewSubagentItem?

    public init(
        headline: String,
        detail: String?,
        hasRunningWork: Bool,
        hasApprovalAlert: Bool,
        primarySection: OrbitOverviewSectionID,
        directSubagent: OrbitOverviewSubagentItem? = nil
    ) {
        self.headline = headline
        self.detail = detail
        self.hasRunningWork = hasRunningWork
        self.hasApprovalAlert = hasApprovalAlert
        self.primarySection = primarySection
        self.directSubagent = directSubagent
    }
}

/// Formatted touched/modified file row with minimal disambiguating directory hint.
public struct OrbitOverviewTouchedFileItem: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let displayPath: String
    public let basename: String
    public let dirHint: String?
    public let action: FfiSessionTouchedFileAction
    public let additions: UInt32
    public let deletions: UInt32
    public let lastSeq: UInt64

    public var isModified: Bool {
        action == .created || action == .edited
    }
}

/// Unified link row prioritizing localhost previews before external links.
public struct OrbitOverviewLinkItem: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case local
        case external
    }

    public var id: String { "\(kind.rawValue):\(url)" }
    public let kind: Kind
    public let url: String
    public let label: String
    public let host: String
}

/// Compact Review diff stat summary for the Overview Quick Bar.
public struct OrbitOverviewReviewSummary: Equatable, Sendable {
    public let fileCount: Int
    public let additions: Int
    public let deletions: Int
}

public enum OrbitMacStageOverviewLogic {
    // Exact Tauri `workspace-layout.ts` & `stage-overview-panel.tsx` geometry constants.
    public static let panelWidth: CGFloat = 304
    public static let rightInset: CGFloat = 16
    public static let dockReserveWidth: CGFloat = 320 // panelWidth (304) + rightInset (16)
    public static let dockMinStageWidth: CGFloat = 996
    public static let dockEnterStageWidth: CGFloat = 1036
    public static let maxPanelHeight: CGFloat = 640
    public static let minPanelHeight: CGFloat = 160
    public static let defaultVisibleTouchedFiles: Int = 8
    public static let defaultVisibleListItems: Int = 3

    /// Resolves whether the Overview panel can dock beside the `740pt` reading column
    /// (with 40pt hysteresis matching Tauri to eliminate border oscillation during window resize),
    /// whether it should be visible, and how much trailing reading-lane width to reserve.
    public static func resolveDockLayout(
        stageWidth: CGFloat,
        stageHeight: CGFloat,
        topInset: CGFloat,
        wasDocked: Bool,
        isDesktopOpenPref: Bool,
        isPopoverOpen: Bool,
        hasActiveConversation: Bool
    ) -> OrbitOverviewDockLayout {
        let canDock = wasDocked
            ? stageWidth >= dockMinStageWidth
            : stageWidth >= dockEnterStageWidth
        let availableHeight = max(minPanelHeight, stageHeight - topInset - 16)
        let maxHeight = min(maxPanelHeight, availableHeight)

        guard hasActiveConversation else {
            return OrbitOverviewDockLayout(
                canDock: canDock,
                isVisible: false,
                isDocked: false,
                reserveWidth: 0,
                maxHeight: maxHeight
            )
        }

        if canDock {
            let visible = isDesktopOpenPref
            return OrbitOverviewDockLayout(
                canDock: true,
                isVisible: visible,
                isDocked: visible,
                reserveWidth: visible ? dockReserveWidth : 0,
                maxHeight: maxHeight
            )
        } else {
            return OrbitOverviewDockLayout(
                canDock: false,
                isVisible: isPopoverOpen,
                isDocked: false,
                reserveWidth: 0,
                maxHeight: maxHeight
            )
        }
    }

    /// Computes a deterministic zero-intermediate-reflow transition plan for animated
    /// split-pane collapse/expand (Right Inspector or Left Sidebar), predicting the final
    /// Overview dock state up front so Stage never experiences mid-animation Overview whiplash.
    public static func planSplitTransition(
        currentStageWidth: CGFloat,
        targetStageWidth: CGFloat,
        stageHeight: CGFloat,
        topInset: CGFloat,
        wasDocked: Bool,
        currentOverviewReserve: CGFloat,
        isDesktopOpenPref: Bool,
        isPopoverOpen: Bool,
        hasActiveConversation: Bool,
        maxReadingWidth: CGFloat,
        horizontalInset: CGFloat? = nil,
        scrollerAllowance: CGFloat = 0,
        overrideStartCenterX: CGFloat? = nil
    ) -> OrbitStageSplitTransitionPlan {
        let targetOverview = resolveDockLayout(
            stageWidth: targetStageWidth,
            stageHeight: stageHeight,
            topInset: topInset,
            wasDocked: wasDocked,
            isDesktopOpenPref: isDesktopOpenPref,
            isPopoverOpen: isPopoverOpen,
            hasActiveConversation: hasActiveConversation
        )

        let clampedScroller = max(0, scrollerAllowance)
        let startReserve = max(0, currentOverviewReserve)
        let targetReserve = max(0, targetOverview.reserveWidth)
        let laneFrom = max(1, currentStageWidth - startReserve)
        let laneTo = max(1, targetStageWidth - targetReserve)
        let insetFrom = horizontalInset ?? OrbitStageLaneMetrics.horizontalInset(forLaneWidth: laneFrom)
        let insetTo = horizontalInset ?? OrbitStageLaneMetrics.horizontalInset(forLaneWidth: laneTo)
        let capWidth = maxReadingWidth + insetTo * 2 + clampedScroller

        let colFrom = min(maxReadingWidth, max(1, laneFrom - insetFrom * 2 - clampedScroller))
        let colTo = min(maxReadingWidth, max(1, laneTo - insetTo * 2 - clampedScroller))
        let readingColumnWidthChanges = abs(colTo - colFrom) > 0.5
        // Always glide width-locked at the exact target reading lane width `min(laneTo, capWidth)`
        // during animated split transitions so:
        // 1) All 120Hz animation frames perform 0 intermediate TextKit / SwiftUI / Composer reflows;
        // 2) BOTH opening AND closing land with 0.0pt reading-column width delta and 0.0pt X-offset
        //    delta at animation completion (zero secondary post-animation jump or re-wrap!).
        // On CLOSE (widening), starting at `startMinX = 0` keeps the leading text margin locked and
        // smoothly reveals the full target width behind the retreating divider within the first ~30ms.
        let lockedLaneWidth = max(1, min(laneTo, capWidth))
        let targetMinX = max(0, (laneTo - lockedLaneWidth) * 0.5)
        let startCenterX = overrideStartCenterX ?? (laneFrom * 0.5)
        let rawStartMinX = max(0, startCenterX - lockedLaneWidth * 0.5)
        let startMinX: CGFloat = {
            if overrideStartCenterX != nil, currentStageWidth > lockedLaneWidth {
                return min(rawStartMinX, currentStageWidth - lockedLaneWidth)
            }
            return rawStartMinX
        }()
        let overviewRevealStageWidth = min(
            targetStageWidth,
            max(dockMinStageWidth, laneTo + dockReserveWidth * 0.5)
        )

        return OrbitStageSplitTransitionPlan(
            startStageWidth: currentStageWidth,
            targetStageWidth: targetStageWidth,
            startOverviewReserve: startReserve,
            targetOverviewReserve: targetReserve,
            lockedLaneWidth: lockedLaneWidth,
            startMinX: startMinX,
            targetMinX: targetMinX,
            readingColumnWidthChanges: readingColumnWidthChanges,
            targetOverviewLayout: targetOverview,
            overviewRevealStageWidth: overviewRevealStageWidth
        )
    }

    // MARK: - Review & Terminal Quick-Bar Summaries

    public static func resolveReviewSummary(
        gitReview: FfiGitReview?,
        sessionTurnDiffs: [FfiDiffFile]
    ) -> OrbitOverviewReviewSummary {
        if let review = gitReview, review.isGitRepo {
            let changedCount = review.changedFiles.count
            let diffAdditions = review.diffFiles.reduce(0) { $0 + Int($1.additions) }
            let diffDeletions = review.diffFiles.reduce(0) { $0 + Int($1.deletions) }
            if changedCount > 0 || diffAdditions > 0 || diffDeletions > 0 {
                return OrbitOverviewReviewSummary(
                    fileCount: max(changedCount, review.diffFiles.count),
                    additions: diffAdditions,
                    deletions: diffDeletions
                )
            }
        }
        let turnAdditions = sessionTurnDiffs.reduce(0) { $0 + Int($1.additions) }
        let turnDeletions = sessionTurnDiffs.reduce(0) { $0 + Int($1.deletions) }
        return OrbitOverviewReviewSummary(
            fileCount: sessionTurnDiffs.count,
            additions: turnAdditions,
            deletions: turnDeletions
        )
    }

    public static func scopedTerminalCount(
        hostTerminals: [FfiTerminalSummary],
        cwd: String
    ) -> Int {
        let normalizedCwd = normalizePath(cwd)
        guard !normalizedCwd.isEmpty else { return hostTerminals.count }
        return hostTerminals.filter { term in
            let normTerm = normalizePath(term.cwd)
            guard !normTerm.isEmpty else { return false }
            return normTerm == normalizedCwd || normTerm.hasPrefix(normalizedCwd + "/")
        }.count
    }

    // MARK: - Live Runtime (Subagents, Active Goal, Armed Timers, Background Tasks)

    public static func activeGoal(
        for agentId: String,
        in hostDetail: FfiHostDetail?
    ) -> FfiGoalRunRecord? {
        guard let hostDetail else { return nil }
        return hostDetail.goalRuns.first { goal in
            goal.agentId == agentId && (goal.status == .running || goal.status == .verifying || goal.status == .paused)
        }
    }

    public static func armedTimers(
        for agentId: String,
        in hostDetail: FfiHostDetail?
    ) -> [FfiConditionalTimerRecord] {
        guard let hostDetail else { return [] }
        return hostDetail.conditionalTimers
            .filter { $0.agentId == agentId && $0.state == .armed }
            .sorted { $0.fireAtMs < $1.fireAtMs }
    }

    /// Canonical collision-free avatar assignment for a session's subagent roster (matches Tauri
    /// Desktop `assignSubagentCharacters`, preferring authoritative `avatarSlug` from Rust core).
    public static func assignSubagentAvatars(
        _ items: [OrbitOverviewSubagentItem]
    ) -> [String: OrbitSubagentAvatarAsset] {
        guard !items.isEmpty else { return [:] }
        let bySeed = OrbitSubagentAvatarRoster.assign(seeds: items.map(\.avatarSeed))
        var out: [String: OrbitSubagentAvatarAsset] = [:]
        out.reserveCapacity(items.count)
        for item in items {
            out[item.id] = OrbitSubagentAvatarRoster.resolve(
                slug: item.avatarSlug,
                assigned: bySeed[item.avatarSeed],
                seed: item.avatarSeed
            )
        }
        return out
    }

    /// Canonical single-source lookup aligning a subagent's avatar character, live real status,
    /// and inspector jump target across Stage step rows, wait-agent chips, agent messages,
    /// inline `<agent-embed>` cards, Overview rows, and Inspector tabs.
    public struct ResolvedSubagentMatch: Equatable, Sendable {
        public let seed: String
        public let asset: OrbitSubagentAvatarAsset
        public let status: OrbitSubagentAvatarStatus
        public let openTargetId: String?
        public let title: String
        public let isFromLiveRoster: Bool
    }

    public static func resolveSubagentMatch(
        childAgentId: String? = nil,
        callId: String? = nil,
        roleOrTitle: String? = nil,
        liveSubagents: [OrbitOverviewSubagentItem],
        subagentEntries: [FfiSessionSubagentEntry]
    ) -> ResolvedSubagentMatch? {
        let cleanChildId = childAgentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanCallId = callId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanRole = roleOrTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !liveSubagents.isEmpty {
            let avatarsById = assignSubagentAvatars(liveSubagents)
            let matchedItem: OrbitOverviewSubagentItem? = {
                if !cleanChildId.isEmpty,
                   let byChild = liveSubagents.first(where: {
                       $0.childAgentId == cleanChildId
                           || $0.providerSubagentId == cleanChildId
                           || $0.rawEntryId == cleanChildId
                           || $0.id.hasSuffix("::\(cleanChildId)")
                   }) {
                    return byChild
                }
                if !cleanCallId.isEmpty,
                   let byCall = liveSubagents.first(where: {
                       $0.rawEntryId == cleanCallId
                           || $0.id == "native::\(cleanCallId)"
                           || $0.providerSubagentId == cleanCallId
                           || $0.childAgentId == cleanCallId
                   }) {
                    return byCall
                }
                if !cleanRole.isEmpty {
                    let roleMatches = liveSubagents.filter { item in
                        item.title.compare(cleanRole, options: .caseInsensitive) == .orderedSame
                            || item.role.compare(cleanRole, options: .caseInsensitive) == .orderedSame
                    }
                    if let activeMatch = roleMatches.first(where: { $0.isActive }) {
                        return activeMatch
                    }
                    if let firstMatch = roleMatches.first {
                        return firstMatch
                    }
                }
                return nil
            }()

            if let match = matchedItem {
                let asset = avatarsById[match.id]
                    ?? OrbitSubagentAvatarRoster.resolve(slug: match.avatarSlug, seed: match.avatarSeed)
                let openId: String? = {
                    if let cid = match.childAgentId, !cid.isEmpty { return cid }
                    if let pid = match.providerSubagentId, !pid.isEmpty { return pid }
                    return cleanChildId.isEmpty ? nil : cleanChildId
                }()
                return ResolvedSubagentMatch(
                    seed: match.avatarSeed,
                    asset: asset,
                    status: match.avatarStatus,
                    openTargetId: openId,
                    title: match.title,
                    isFromLiveRoster: true
                )
            }
        }

        if !subagentEntries.isEmpty {
            let entrySeeds = subagentEntries.map { $0.childAgentId ?? $0.providerSubagentId ?? $0.id }
            let assignedBySeed = OrbitSubagentAvatarRoster.assign(seeds: entrySeeds)
            let matchedEntry: FfiSessionSubagentEntry? = {
                if !cleanChildId.isEmpty,
                   let byChild = subagentEntries.first(where: {
                       $0.childAgentId == cleanChildId
                           || $0.providerSubagentId == cleanChildId
                           || $0.id == cleanChildId
                   }) {
                    return byChild
                }
                if !cleanCallId.isEmpty,
                   let byCall = subagentEntries.first(where: {
                       $0.id == cleanCallId
                           || $0.providerSubagentId == cleanCallId
                           || $0.childAgentId == cleanCallId
                   }) {
                    return byCall
                }
                if !cleanRole.isEmpty {
                    let roleMatches = subagentEntries.filter {
                        $0.role.compare(cleanRole, options: .caseInsensitive) == .orderedSame
                    }
                    if let running = roleMatches.first(where: { $0.status == .running }) {
                        return running
                    }
                    if let first = roleMatches.first {
                        return first
                    }
                }
                return nil
            }()

            if let entry = matchedEntry {
                let seed = entry.childAgentId ?? entry.providerSubagentId ?? entry.id
                let status: OrbitSubagentAvatarStatus = {
                    switch entry.status {
                    case .running: return .running
                    case .completed: return .completed
                    case .failed: return .failed
                    case .denied: return .canceled
                    }
                }()
                let asset = OrbitSubagentAvatarRoster.resolve(
                    slug: entry.avatarSlug,
                    assigned: assignedBySeed[seed],
                    seed: seed
                )
                let openId = entry.childAgentId ?? entry.providerSubagentId
                return ResolvedSubagentMatch(
                    seed: seed,
                    asset: asset,
                    status: status,
                    openTargetId: openId,
                    title: entry.role.isEmpty ? seed : entry.role,
                    isFromLiveRoster: false
                )
            }
        }

        return nil
    }

    /// Canonical local archive key for provider-native subagents stored in `store.ui.archivedProviderSubagentKeys`.
    public static func providerSubagentArchiveKey(
        hostId: String,
        parentAgentId: String,
        entryId: String
    ) -> String {
        "\(hostId)::\(parentAgentId)::\(entryId)"
    }

    /// In `orbit_ffi_uniffi`, Rust collapses both `SessionBackgroundTaskKind::Timer` and `::Wakeup`
    /// into `FfiSessionBackgroundTaskKind.wakeup`.
    public static func isTimerBackgroundTask(_ task: FfiSessionBackgroundTask) -> Bool {
        task.kind == .wakeup
    }

    /// True when every currently running background task is a timer/wakeup task.
    public static func hasOnlyRunningTimerTasks(_ tasks: [FfiSessionBackgroundTask]) -> Bool {
        let running = tasks.filter { $0.status == .running }
        return !running.isEmpty && running.allSatisfy(isTimerBackgroundTask)
    }

    private struct FleetSubagentIndex {
        let token: OrbitFleetSnapshotToken
        let hostNamesById: [String: String]
        let childrenByParent: [String: [(hostId: String, agent: FfiAgentCard)]]
        var allLinks: [OrbitSubagentAgentLink]?
    }

    private struct SubagentCollectResultCacheKey: Equatable, Hashable {
        let token: OrbitFleetSnapshotToken
        let hostId: String
        let parentAgentId: String
        let insightsSubagents: [FfiSessionSubagentEntry]
        let archivedProviderSubagentKeys: Set<String>
        let backgroundTasks: [FfiSessionBackgroundTask]
    }

    private struct SubagentCollectCacheState {
        var fleetIndex: FleetSubagentIndex?
        var results: [SubagentCollectResultCacheKey: [OrbitOverviewSubagentItem]] = [:]
        var resultOrder: [SubagentCollectResultCacheKey] = []
    }

    private static let subagentCollectCache = OSAllocatedUnfairLock(
        initialState: SubagentCollectCacheState()
    )
    private static let maxSubagentResultCacheEntries = 24

    public static func clearSubagentCollectCache() {
        subagentCollectCache.withLock { state in
            state.fleetIndex = nil
            state.results.removeAll()
            state.resultOrder.removeAll()
        }
    }

    private static func buildHostNamesById(
        hostDetailsById: [String: FfiHostDetail],
        hostsById: [String: FfiHostCard]
    ) -> [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(max(hostDetailsById.count, hostsById.count))
        for (hid, detail) in hostDetailsById {
            map[hid] = hostsById[hid]?.displayName ?? detail.host.displayName
        }
        for (hid, card) in hostsById where map[hid] == nil {
            map[hid] = card.displayName
        }
        return map
    }

    private static func buildChildrenByParent(
        hostDetailsById: [String: FfiHostDetail]
    ) -> [String: [(hostId: String, agent: FfiAgentCard)]] {
        var childrenByParent: [String: [(hostId: String, agent: FfiAgentCard)]] = [:]
        for (hid, detail) in hostDetailsById {
            for agent in detail.agents where agent.archivedAtRfc3339 == nil {
                if let pId = agent.parentAgentId, !pId.isEmpty {
                    childrenByParent[pId, default: []].append((hid, agent))
                }
            }
        }
        return childrenByParent
    }

    private static func buildAllLinks(
        hostDetailsById: [String: FfiHostDetail]
    ) -> [OrbitSubagentAgentLink] {
        var allLinks: [OrbitSubagentAgentLink] = []
        for (hid, detail) in hostDetailsById {
            for agent in detail.agents where agent.archivedAtRfc3339 == nil {
                allLinks.append(
                    OrbitSubagentAgentLink(
                        hostId: hid,
                        agentId: agent.agentId,
                        title: agent.title.isEmpty ? (agent.handle ?? agent.agentId) : agent.title,
                        parentHostId: agent.parentHostId,
                        parentAgentId: agent.parentAgentId
                    )
                )
            }
        }
        return allLinks
    }

    public static func collectSubagents(
        hostId: String,
        parentAgentId: String,
        hostDetailsById: [String: FfiHostDetail],
        hostsById: [String: FfiHostCard],
        insightsSubagents: [FfiSessionSubagentEntry],
        archivedProviderSubagentKeys: Set<String> = [],
        backgroundTasks: [FfiSessionBackgroundTask] = [],
        fleetSnapshotToken: OrbitFleetSnapshotToken? = nil
    ) -> [OrbitOverviewSubagentItem] {
        let resultCacheKey: SubagentCollectResultCacheKey? = fleetSnapshotToken.map {
            SubagentCollectResultCacheKey(
                token: $0,
                hostId: hostId,
                parentAgentId: parentAgentId,
                insightsSubagents: insightsSubagents,
                archivedProviderSubagentKeys: archivedProviderSubagentKeys,
                backgroundTasks: backgroundTasks
            )
        }
        if let resultCacheKey,
           let cached = subagentCollectCache.withLock({ $0.results[resultCacheKey] }) {
            return cached
        }

        let hostNamesById: [String: String]
        let childrenByParent: [String: [(hostId: String, agent: FfiAgentCard)]]
        var cachedAllLinks: [OrbitSubagentAgentLink]? = nil

        if let token = fleetSnapshotToken {
            let existingIndex = subagentCollectCache.withLock { state -> FleetSubagentIndex? in
                guard let idx = state.fleetIndex, idx.token == token else { return nil }
                return idx
            }
            if let existingIndex {
                hostNamesById = existingIndex.hostNamesById
                childrenByParent = existingIndex.childrenByParent
                cachedAllLinks = existingIndex.allLinks
            } else {
                let builtHostNames = buildHostNamesById(hostDetailsById: hostDetailsById, hostsById: hostsById)
                let builtChildren = buildChildrenByParent(hostDetailsById: hostDetailsById)
                let nextIndex = FleetSubagentIndex(
                    token: token,
                    hostNamesById: builtHostNames,
                    childrenByParent: builtChildren,
                    allLinks: nil
                )
                subagentCollectCache.withLock { state in
                    if state.fleetIndex?.token != token {
                        state.fleetIndex = nextIndex
                        state.results.removeAll(keepingCapacity: true)
                        state.resultOrder.removeAll(keepingCapacity: true)
                    }
                }
                hostNamesById = builtHostNames
                childrenByParent = builtChildren
            }
        } else {
            hostNamesById = buildHostNamesById(hostDetailsById: hostDetailsById, hostsById: hostsById)
            childrenByParent = buildChildrenByParent(hostDetailsById: hostDetailsById)
        }

        let liveProviderDescriptors = hostDetailsById[hostId]?.providerSubagents[parentAgentId]
        let hasDirectManagedChildren = childrenByParent[parentAgentId]?.isEmpty == false
        let hasLiveProviderDescriptors = liveProviderDescriptors?.isEmpty == false
        if !hasDirectManagedChildren && insightsSubagents.isEmpty && !hasLiveProviderDescriptors {
            if let resultCacheKey {
                subagentCollectCache.withLock { state in
                    if state.results[resultCacheKey] == nil {
                        state.resultOrder.append(resultCacheKey)
                        if state.resultOrder.count > maxSubagentResultCacheEntries {
                            let oldest = state.resultOrder.removeFirst()
                            state.results.removeValue(forKey: oldest)
                        }
                    }
                    state.results[resultCacheKey] = []
                }
            }
            return []
        }

        var itemsByKey: [String: OrbitOverviewSubagentItem] = [:]
        var seenAgentIds: Set<String> = []
        let maxDepth = OrbitSubagentTreeLogic.maxLineageDepth

        let logPathByTaskId: [String: String] = {
            guard !backgroundTasks.isEmpty else { return [:] }
            var map: [String: String] = [:]
            for task in backgroundTasks {
                if let log = task.logPath?.trimmingCharacters(in: .whitespacesAndNewlines), !log.isEmpty {
                    map[task.id] = log
                }
            }
            return map
        }()

        // 1. Recursively walk live managed child subagents across all connected hosts up to depth 8.
        // Build `allLinks` lazily ONLY when at least one managed child actually exists.
        if hasDirectManagedChildren {
            var visitedManaged: Set<String> = ["\(hostId)::\(parentAgentId)"]
            var queue: [(hostId: String, agentId: String, depth: Int)] = [(hostId, parentAgentId, 0)]
            var cursor = 0
            while cursor < queue.count {
                let current = queue[cursor]
                cursor += 1
                guard current.depth < maxDepth else { continue }
                let directChildren = childrenByParent[current.agentId] ?? []
                for (childHostId, agent) in directChildren {
                    let resolvedParentHost = (agent.parentHostId?.isEmpty == false ? agent.parentHostId! : childHostId)
                    guard resolvedParentHost == current.hostId else {
                        continue
                    }
                    let compositeKey = "\(childHostId)::\(agent.agentId)"
                    guard visitedManaged.insert(compositeKey).inserted else { continue }
                    seenAgentIds.insert(agent.agentId)
                    let childDepth = current.depth + 1
                    let status: OrbitOverviewSubagentItem.Status = {
                        if agent.isAwaitingPermission { return .awaitingPermission }
                        if agent.isForegroundRunning || agent.isRunning { return .running }
                        if agent.statusLabel.localizedCaseInsensitiveContains("error")
                            || agent.statusLabel.localizedCaseInsensitiveContains("fail") {
                            return .failed
                        }
                        if agent.statusLabel.localizedCaseInsensitiveContains("cancel")
                            || agent.statusLabel.localizedCaseInsensitiveContains("stop") {
                            return .denied
                        }
                        return .completed
                    }()
                    let updatedMs = parseRfc3339Ms(agent.updatedAtRfc3339)
                    let links: [OrbitSubagentAgentLink] = {
                        if let existing = cachedAllLinks {
                            return existing
                        }
                        let built = buildAllLinks(hostDetailsById: hostDetailsById)
                        cachedAllLinks = built
                        if let token = fleetSnapshotToken {
                            subagentCollectCache.withLock { state in
                                if var idx = state.fleetIndex, idx.token == token, idx.allLinks == nil {
                                    idx.allLinks = built
                                    state.fleetIndex = idx
                                }
                            }
                        }
                        return built
                    }()
                    let lineage = OrbitSubagentTreeLogic.resolveAncestorLineage(
                        hostId: childHostId,
                        agentId: agent.agentId,
                        agents: links,
                        hostNames: hostNamesById
                    )
                    let resolvedHostName = childHostId == hostId ? nil : hostNamesById[childHostId]
                    itemsByKey[compositeKey] = OrbitOverviewSubagentItem(
                        id: compositeKey,
                        hostId: childHostId,
                        hostName: resolvedHostName,
                        childAgentId: agent.agentId,
                        title: agent.title.isEmpty ? (agent.handle ?? agent.agentId) : agent.title,
                        role: agent.taskSummary ?? agent.handle ?? "",
                        provider: agent.provider,
                        model: agent.model,
                        status: status,
                        isManaged: true,
                        updatedAtMs: updatedMs,
                        parentAgentId: agent.parentAgentId,
                        parentHostId: agent.parentHostId ?? current.hostId,
                        depth: childDepth,
                        lineage: lineage,
                        avatarSlug: nil,
                        providerSubagentId: nil,
                        rawEntryId: agent.agentId,
                        logPath: logPathByTaskId[agent.agentId],
                        accountSlotId: agent.labels["orbit.account_slot_id"]
                    )
                    queue.append((childHostId, agent.agentId, childDepth))
                }
            }
        }

        // 2. Insights subagents (covers provider-native subagents, enriches role/avatar/lineage metadata).
        for entry in insightsSubagents {
            let entryHostId = (entry.hostId?.isEmpty == false ? entry.hostId : nil) ?? hostId
            let convertedLineage: [OrbitSubagentLineageStep] = entry.lineage.map { step in
                OrbitSubagentLineageStep(
                    hostId: step.hostId,
                    hostName: hostNamesById[step.hostId] ?? step.hostId,
                    agentId: step.agentId,
                    title: step.title
                )
            }
            let matchedLogPath = logPathByTaskId[entry.id]
                ?? entry.providerSubagentId.flatMap { logPathByTaskId[$0] }
                ?? entry.childAgentId.flatMap { logPathByTaskId[$0] }

            if let childId = entry.childAgentId, !childId.isEmpty {
                let key = "\(entryHostId)::\(childId)"
                if let existing = itemsByKey[key] {
                    let enrichedRole = entry.role.isEmpty ? existing.role : entry.role
                    itemsByKey[key] = OrbitOverviewSubagentItem(
                        id: existing.id,
                        hostId: existing.hostId,
                        hostName: existing.hostName,
                        childAgentId: existing.childAgentId,
                        title: existing.title,
                        role: enrichedRole,
                        provider: existing.provider ?? entry.provider,
                        model: existing.model ?? entry.model,
                        status: existing.status,
                        isManaged: true,
                        updatedAtMs: max(existing.updatedAtMs, entry.updatedAtMs ?? 0),
                        parentAgentId: existing.parentAgentId ?? entry.parentAgentId,
                        parentHostId: existing.parentHostId ?? entry.parentHostId,
                        depth: existing.depth,
                        lineage: existing.lineage.isEmpty ? convertedLineage : existing.lineage,
                        avatarSlug: entry.avatarSlug ?? existing.avatarSlug,
                        providerSubagentId: entry.providerSubagentId ?? existing.providerSubagentId,
                        rawEntryId: entry.id,
                        logPath: existing.logPath ?? matchedLogPath,
                        accountSlotId: existing.accountSlotId
                    )
                    continue
                }
                if seenAgentIds.contains(childId) {
                    continue
                }
                // Check if archived on the child host; skip archived managed children.
                if let hostDetail = hostDetailsById[entryHostId],
                   hostDetail.archivedAgents.contains(where: { $0.agentId == childId }) {
                    continue
                }
            } else {
                // Skip provider-native subagents archived locally by the user.
                let archiveKey = providerSubagentArchiveKey(
                    hostId: hostId,
                    parentAgentId: parentAgentId,
                    entryId: entry.id
                )
                if archivedProviderSubagentKeys.contains(archiveKey) {
                    continue
                }
            }

            let status: OrbitOverviewSubagentItem.Status = {
                switch entry.status {
                case .running: return .running
                case .completed: return .completed
                case .failed: return .failed
                case .denied: return .denied
                }
            }()
            let title: String = {
                if !entry.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return entry.role
                }
                let preview = entry.promptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
                return preview.isEmpty ? entry.id : preview
            }()
            let key = entry.childAgentId.map { "\(entryHostId)::\($0)" } ?? "native::\(entry.id)"
            let entryDepth = max(1, min(maxDepth, Int(entry.depth == 0 ? 1 : entry.depth)))
            itemsByKey[key] = OrbitOverviewSubagentItem(
                id: key,
                hostId: entryHostId,
                hostName: entryHostId == hostId ? nil : (entry.hostName ?? hostNamesById[entryHostId]),
                childAgentId: entry.childAgentId,
                title: title,
                role: entry.promptPreview,
                provider: entry.provider,
                model: entry.model,
                status: status,
                isManaged: entry.childAgentId != nil,
                updatedAtMs: entry.updatedAtMs ?? Int64(entry.lastSeq),
                parentAgentId: entry.parentAgentId,
                parentHostId: entry.parentHostId,
                depth: entryDepth,
                lineage: convertedLineage,
                avatarSlug: entry.avatarSlug,
                providerSubagentId: entry.providerSubagentId,
                rawEntryId: entry.id,
                logPath: matchedLogPath
            )
        }

        // 2.5. Reconcile live `hostDetailsById[hostId].providerSubagents[parentAgentId]` so
        // provider-native subagents (e.g. Antigravity / Claude Code `invoke_subagent`) reflect
        // real-time daemon status immediately even before the next Stage insights delta arrives.
        if let parentDetail = hostDetailsById[hostId],
           let liveDescriptors = parentDetail.providerSubagents[parentAgentId],
           !liveDescriptors.isEmpty {
            let parentCard = parentDetail.agents.first(where: { $0.agentId == parentAgentId })
            let parentInactive: Bool = {
                guard let parentCard else { return false }
                if parentCard.archivedAtRfc3339 != nil { return true }
                let lower = parentCard.statusLabel.lowercased()
                return lower.contains("closed") || lower.contains("error")
            }()

            for desc in liveDescriptors {
                let liveStatus: OrbitOverviewSubagentItem.Status = {
                    switch desc.status {
                    case .running: return parentInactive ? .completed : .running
                    case .completed: return .completed
                    case .failed: return .failed
                    case .canceled: return .denied
                    }
                }()
                let descUpdatedMs = parseRfc3339Ms(desc.updatedAtRfc3339)

                let matchedKey: String? = {
                    if let byId = itemsByKey.first(where: { _, item in
                        item.providerSubagentId == desc.subagentId
                            || item.rawEntryId == desc.subagentId
                            || item.id == "native::\(desc.subagentId)"
                            || item.id == "native::provider:\(desc.subagentId)"
                    })?.key {
                        return byId
                    }
                    let cleanTitle = desc.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanTitle.isEmpty else { return nil }
                    return itemsByKey
                        .filter { _, item in
                            !item.isManaged
                                && item.providerSubagentId == nil
                                && item.title.compare(cleanTitle, options: .caseInsensitive) == .orderedSame
                        }
                        .min(by: { $0.value.updatedAtMs < $1.value.updatedAtMs })?
                        .key
                }()

                if let existingKey = matchedKey, let existing = itemsByKey[existingKey] {
                    // Never overwrite an explicit failed launch tool call with a stale running descriptor.
                    let preserveFailedLaunch = existing.status == .failed && liveStatus == .running && existing.providerSubagentId == nil
                    let effectiveStatus = preserveFailedLaunch ? existing.status : liveStatus
                    itemsByKey[existingKey] = OrbitOverviewSubagentItem(
                        id: existing.id,
                        hostId: existing.hostId,
                        hostName: existing.hostName,
                        childAgentId: existing.childAgentId,
                        title: existing.title.isEmpty ? (desc.title.isEmpty ? desc.subagentId : desc.title) : existing.title,
                        role: existing.role.isEmpty ? (desc.subtitle ?? "") : existing.role,
                        provider: existing.provider ?? parentCard?.provider,
                        model: existing.model,
                        status: effectiveStatus,
                        isManaged: existing.isManaged,
                        updatedAtMs: max(existing.updatedAtMs, descUpdatedMs),
                        parentAgentId: existing.parentAgentId ?? parentAgentId,
                        parentHostId: existing.parentHostId ?? hostId,
                        depth: existing.depth,
                        lineage: existing.lineage,
                        avatarSlug: existing.avatarSlug,
                        providerSubagentId: desc.subagentId,
                        rawEntryId: existing.rawEntryId,
                        logPath: existing.logPath ?? logPathByTaskId[desc.subagentId],
                        accountSlotId: existing.accountSlotId
                    )
                } else {
                    let rawKey = "provider:\(desc.subagentId)"
                    let archiveKey = providerSubagentArchiveKey(
                        hostId: hostId,
                        parentAgentId: parentAgentId,
                        entryId: rawKey
                    )
                    let altArchiveKey = providerSubagentArchiveKey(
                        hostId: hostId,
                        parentAgentId: parentAgentId,
                        entryId: desc.subagentId
                    )
                    guard !archivedProviderSubagentKeys.contains(archiveKey),
                          !archivedProviderSubagentKeys.contains(altArchiveKey) else {
                        continue
                    }
                    let compositeKey = "native::\(rawKey)"
                    itemsByKey[compositeKey] = OrbitOverviewSubagentItem(
                        id: compositeKey,
                        hostId: hostId,
                        hostName: nil,
                        childAgentId: nil,
                        title: desc.title.isEmpty ? desc.subagentId : desc.title,
                        role: desc.subtitle ?? "",
                        provider: parentCard?.provider,
                        model: nil,
                        status: liveStatus,
                        isManaged: false,
                        updatedAtMs: descUpdatedMs,
                        parentAgentId: parentAgentId,
                        parentHostId: hostId,
                        depth: 1,
                        lineage: [],
                        avatarSlug: nil,
                        providerSubagentId: desc.subagentId,
                        rawEntryId: rawKey,
                        logPath: logPathByTaskId[desc.subagentId]
                    )
                }
            }
        }

        // 3. Order deterministically using shared depth-8 DFS pre-order `OrbitSubagentTreeLogic`.
        let treeNodes: [OrbitSubagentTreeNode] = itemsByKey.values.map { item in
            let treeStatus: OrbitSubagentStatusKind = {
                switch item.status {
                case .awaitingPermission: return .awaitingPermission
                case .running: return .running
                case .failed: return .failed
                case .denied: return .canceled
                case .completed, .idle: return .completed
                }
            }()
            return OrbitSubagentTreeNode(
                key: item.id,
                callId: item.rawEntryId,
                title: item.title,
                status: treeStatus,
                childHostId: item.hostId,
                childAgentId: item.childAgentId,
                parentHostId: item.parentHostId,
                parentAgentId: item.parentAgentId,
                depth: item.depth,
                sortOrder: item.updatedAtMs,
                lineage: item.lineage
            )
        }
        let orderedKeys = OrbitSubagentTreeLogic.orderSubagentTree(treeNodes).map(\.key)
        let result = orderedKeys.compactMap { itemsByKey[$0] }
        if let resultCacheKey {
            subagentCollectCache.withLock { state in
                if state.results[resultCacheKey] == nil {
                    state.resultOrder.append(resultCacheKey)
                    if state.resultOrder.count > maxSubagentResultCacheEntries {
                        let oldest = state.resultOrder.removeFirst()
                        state.results.removeValue(forKey: oldest)
                    }
                }
                state.results[resultCacheKey] = result
            }
        }
        return result
    }

    public static func resolveIndicatorTone(
        activeGoal: FfiGoalRunRecord?,
        armedTimers: [FfiConditionalTimerRecord],
        backgroundTasks: [FfiSessionBackgroundTask],
        subagents: [OrbitOverviewSubagentItem],
        hasForegroundPendingPermission: Bool = false
    ) -> OrbitOverviewIndicatorTone {
        if hasForegroundPendingPermission
            || subagents.contains(where: { $0.status == .awaitingPermission }) {
            return .approval
        }
        if subagents.contains(where: { $0.status == .running })
            || backgroundTasks.contains(where: { $0.status == .running }) {
            return .running
        }
        if activeGoal != nil || !armedTimers.isEmpty {
            return .goal
        }
        return .none
    }

    /// Resolves the Stage Activity Wave model with full priority ordering:
    /// - Surfaces blocking subagent approvals (`awaitingPermission`) EVEN while the foreground turn runs!
    /// - Counts running subagents, running shell/timer background tasks, armed timers, and active goals.
    /// - Targets the exact `primarySection` (`subagents` > `tasks` > `goals`) for one-click Overview jump.
    public static func resolveActivityWave(
        isForegroundRunning: Bool,
        subagents: [OrbitOverviewSubagentItem],
        backgroundTasks: [FfiSessionBackgroundTask],
        armedTimers: [FfiConditionalTimerRecord],
        activeGoal: FfiGoalRunRecord?
    ) -> OrbitStageOverviewActivityWave? {
        let awaitingSubagents = subagents.filter { $0.status == .awaitingPermission }
        let runningSubagents = subagents.filter { $0.status == .running }
        let runningBgTasks = backgroundTasks.filter { $0.status == .running }
        let runningShellTasks = runningBgTasks.filter { !isTimerBackgroundTask($0) }
        let runningTimerTasks = runningBgTasks.filter(isTimerBackgroundTask)
        let totalTimerCount = armedTimers.count + runningTimerTasks.count
        let hasLiveGoal = activeGoal.map { $0.status != .paused } ?? false
        let hasPausedGoal = activeGoal?.status == .paused

        let canDirectOpen: (OrbitOverviewSubagentItem) -> Bool = { item in
            let hasChild = item.childAgentId.map { !$0.isEmpty } ?? false
            let hasProvider = item.providerSubagentId.map { !$0.isEmpty } ?? false
            return hasChild || hasProvider
        }

        // While foreground is running, ONLY show the wave when a subagent needs urgent approval.
        if isForegroundRunning {
            guard !awaitingSubagents.isEmpty else { return nil }
            let count = awaitingSubagents.count
            let headline = count == 1
                ? OrbitL10n.tr("1 subagent needs approval")
                : OrbitL10n.fmt("%d subagents need approval", count)
            let hint = clippedHint(awaitingSubagents.first?.title)
            let soleAwaiting = (awaitingSubagents.count == 1 && canDirectOpen(awaitingSubagents[0]))
                ? awaitingSubagents[0]
                : nil
            return OrbitStageOverviewActivityWave(
                headline: headline,
                detail: hint,
                hasRunningWork: false,
                hasApprovalAlert: true,
                primarySection: .subagents,
                directSubagent: soleAwaiting
            )
        }

        var parts: [String] = []
        if !awaitingSubagents.isEmpty {
            parts.append(
                awaitingSubagents.count == 1
                    ? OrbitL10n.tr("1 subagent needs approval")
                    : OrbitL10n.fmt("%d subagents need approval", awaitingSubagents.count)
            )
        }
        if !runningSubagents.isEmpty {
            parts.append(
                runningSubagents.count == 1
                    ? OrbitL10n.tr("1 subagent working")
                    : OrbitL10n.fmt("%d subagents working", runningSubagents.count)
            )
        }
        if !runningShellTasks.isEmpty {
            parts.append(
                runningShellTasks.count == 1
                    ? OrbitL10n.tr("1 background task running")
                    : OrbitL10n.fmt("%d background tasks running", runningShellTasks.count)
            )
        }
        if totalTimerCount > 0 {
            parts.append(
                totalTimerCount == 1
                    ? OrbitL10n.tr("1 timer armed")
                    : OrbitL10n.fmt("%d timers armed", totalTimerCount)
            )
        }
        if (hasLiveGoal || hasPausedGoal) && parts.isEmpty {
            parts.append(
                hasPausedGoal
                    ? OrbitL10n.tr("Goal paused")
                    : OrbitL10n.tr("Goal mode active")
            )
        }
        guard !parts.isEmpty else { return nil }

        let primarySection: OrbitOverviewSectionID = {
            if !awaitingSubagents.isEmpty || !runningSubagents.isEmpty {
                return .subagents
            }
            if !runningShellTasks.isEmpty {
                return .tasks
            }
            if hasLiveGoal || hasPausedGoal || !armedTimers.isEmpty {
                return .goals
            }
            if !runningTimerTasks.isEmpty {
                return .tasks
            }
            return .goals
        }()

        let directSubagent: OrbitOverviewSubagentItem? = {
            if awaitingSubagents.count == 1, canDirectOpen(awaitingSubagents[0]) {
                return awaitingSubagents[0]
            }
            if awaitingSubagents.isEmpty,
               runningSubagents.count == 1,
               runningShellTasks.isEmpty,
               totalTimerCount == 0,
               canDirectOpen(runningSubagents[0]) {
                return runningSubagents[0]
            }
            return nil
        }()

        let secondaryHint: String? = {
            if let firstAwaiting = awaitingSubagents.first {
                return clippedHint(firstAwaiting.title)
            }
            if let firstRunning = runningSubagents.first {
                return clippedHint(firstRunning.title)
            }
            if let firstTask = runningShellTasks.first {
                return clippedHint(firstTask.title.isEmpty ? firstTask.subtitle : firstTask.title)
            }
            if let firstTimer = armedTimers.first {
                return clippedHint(firstTimer.prompt.isEmpty ? firstTimer.conditionLabel : firstTimer.prompt)
            }
            if let firstTimerTask = runningTimerTasks.first {
                return clippedHint(firstTimerTask.title.isEmpty ? firstTimerTask.subtitle : firstTimerTask.title)
            }
            if let goal = activeGoal {
                return clippedHint(goal.objective)
            }
            return nil
        }()

        return OrbitStageOverviewActivityWave(
            headline: parts.joined(separator: " · "),
            detail: secondaryHint,
            hasRunningWork: !runningSubagents.isEmpty || !runningShellTasks.isEmpty || hasLiveGoal,
            hasApprovalAlert: !awaitingSubagents.isEmpty,
            primarySection: primarySection,
            directSubagent: directSubagent
        )
    }

    /// Resolves click behavior for the inline Stage Activity Wave (Tauri restraint + direct subagent jump):
    /// - Blocking approval alerts are ALWAYS actionable (direct to sole awaiting subagent or Overview `.subagents`).
    /// - Routine background activity stays calm non-interactive text while Overview is already open,
    ///   and becomes a one-click jump (sole subagent directly, or Overview section) when Overview is hidden.
    public static func resolveActivityWaveTapAction(
        model: OrbitStageOverviewActivityWave,
        isOverviewVisible: Bool
    ) -> OrbitActivityWaveTapAction {
        if model.hasApprovalAlert {
            if let direct = model.directSubagent {
                return .openSubagent(direct)
            }
            return .openOverviewSection(.subagents)
        }
        guard !isOverviewVisible else { return .none }
        if let direct = model.directSubagent {
            return .openSubagent(direct)
        }
        return .openOverviewSection(model.primarySection)
    }

    private static func clippedHint(_ raw: String?, maxLength: Int = 60) -> String? {
        guard let raw else { return nil }
        let single = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !single.isEmpty else { return nil }
        if single.count <= maxLength { return single }
        return String(single.prefix(max(1, maxLength - 1))) + "…"
    }
}
