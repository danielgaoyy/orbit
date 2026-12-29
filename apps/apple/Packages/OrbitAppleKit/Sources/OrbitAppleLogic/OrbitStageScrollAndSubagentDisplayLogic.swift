#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

// MARK: - Sidebar, Navigation, & Board Logic

public enum OrbitSidebarLogic {
    /// Generates collision-free row IDs across Needs Attention, Pinned, Workspace Groups, Projects, and Standalone sections.
    public static func scopedRowId(
        section: String,
        hostId: String,
        agentId: String,
        containerId: String? = nil
    ) -> String {
        if let containerId, !containerId.isEmpty {
            return "\(section)::\(hostId)::\(containerId)::\(agentId)"
        }
        return "\(section)::\(hostId)::\(agentId)"
    }

    public static func matchesSearch(
        query: String,
        fields: [String?]
    ) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        return fields.compactMap { $0?.lowercased() }.contains { $0.contains(q) }
    }

    public static func shouldShowLegacyInbox(itemCount: Int) -> Bool {
        itemCount > 0
    }

    /// Matches Desktop `WorkspacePeerStrip` (`workspace-peer-strip.tsx`):
    /// hidden (0px) on standalone ungrouped single-agent threads; shown only for
    /// explicitly curated Mission Workspaces, multi-peer workspaces (`peerCount > 1`),
    /// or workspaces carrying an active conflict warning.
    public static func shouldShowWorkspacePeerStrip(
        isExplicitCluster: Bool,
        peerCount: Int,
        hasConflictWarning: Bool = false,
        groupTitle: String? = nil
    ) -> Bool {
        _ = groupTitle
        return isExplicitCluster || peerCount > 1 || hasConflictWarning
    }
}

/// Pure scroll-follow suppression logic for manual disclosure toggles in the conversation stage.
public enum OrbitStageDisclosureScrollLogic {
    /// True while a manual expand/collapse settle window is active and content-size changes
    /// should not force-scroll the viewport back to the bottom anchor.
    public static func shouldSuppressBottomFollow(
        nowUptime: Double,
        suppressUntilUptime: Double
    ) -> Bool {
        suppressUntilUptime > 0 && nowUptime < suppressUntilUptime
    }

    /// True when a manual disclosure expansion pushed content past the near-bottom zone,
    /// meaning auto-follow should unpin so the reader stays anchored on the top of what they opened.
    public static func shouldReleaseBottomPin(
        isSuppressedForExpansion: Bool,
        isNearBottom: Bool
    ) -> Bool {
        isSuppressedForExpansion && !isNearBottom
    }

    /// True when `offsetY` rests flush at the bottom extent (`max(minY, rawMaxY)`), clamping short
    /// conversations (`contentHeight < boundsHeight`) so they are not treated as perpetually un-flushed,
    /// and rejecting unmaterialized blank viewports (`!hasVisibleMountedRow`).
    public static func isFlushAtBottom(
        contentHeight: Double,
        boundsHeight: Double,
        topInset: Double,
        bottomInset: Double,
        offsetY: Double,
        hasVisibleMountedRow: Bool,
        tolerance: Double = 2.0
    ) -> Bool {
        guard boundsHeight > 0, contentHeight > 1, hasVisibleMountedRow else { return false }
        let minY = -topInset
        let rawMaxY = contentHeight + bottomInset - boundsHeight
        let targetMaxY = max(minY, rawMaxY)
        return abs(offsetY - targetMaxY) <= max(0, tolerance)
    }

    /// True when a captured rewind request still matches the active `(hostId, agentId)` scope.
    public static func rewindScopeMatches(
        requestHostId: String?,
        requestAgentId: String?,
        activeHostId: String?,
        activeAgentId: String?
    ) -> Bool {
        guard let reqHost = requestHostId, !reqHost.isEmpty,
              let reqAgent = requestAgentId, !reqAgent.isEmpty else {
            return false
        }
        return reqHost == activeHostId && reqAgent == activeAgentId
    }

    /// Smooth cosine-wave opacity curve for `TimelineView`-driven status shimmer (`maxOpacity ↔ minOpacity`).
    /// Drives opacity directly without a SwiftUI `.repeatForever` animation transaction, preventing
    /// `LazyVStack` layout/position updates from being captured into an infinite bounce.
    public static func pulseOpacity(
        at timeInterval: Double,
        halfPeriod: Double,
        minOpacity: Double,
        maxOpacity: Double
    ) -> Double {
        guard halfPeriod > 0, timeInterval.isFinite else { return maxOpacity }
        let t = 0.5 - 0.5 * cos(timeInterval * Double.pi / halfPeriod)
        return maxOpacity - (maxOpacity - minOpacity) * t
    }

    /// Resolves authoritative user-scroll interaction without latching `interactionActive` on pre-iOS 18,
    /// where no SwiftUI `onScrollPhaseChange` callback exists to clear a previously OR'd flag.
    public static func resolveInteractionState(
        isIOS18OrNewer: Bool,
        uikitDragging: Bool,
        uikitTracking: Bool,
        uikitDecelerating: Bool,
        swiftUIPhaseInteracting: Bool
    ) -> Bool {
        let uikitInteracting = uikitDragging || uikitTracking || uikitDecelerating
        if isIOS18OrNewer {
            return uikitInteracting || swiftUIPhaseInteracting
        }
        return uikitInteracting
    }

    /// True only when a scheduled bottom-follow retry still owns the active generation and will not
    /// fight an in-flight animated seek, user interaction, or already-flush viewport.
    public static func isValidFollowRetry(
        scheduledGeneration: UInt64,
        currentGeneration: UInt64,
        isBottomSeekActive: Bool,
        isUserInteracting: Bool,
        hasVisibleTailContent: Bool,
        isFlushAtBottom: Bool
    ) -> Bool {
        guard scheduledGeneration == currentGeneration,
              !isBottomSeekActive,
              !isUserInteracting else {
            return false
        }
        return !hasVisibleTailContent || !isFlushAtBottom
    }

    /// Preserves `nearBottom = true` across programmatic streaming growth while any bottom seek or
    /// pending bottom-follow (including its retry task) is in flight, preventing Jump-to-Bottom flicker.
    public static func effectiveNearBottom(
        rawNearBottom: Bool,
        wasNearBottom: Bool,
        isBottomSeekActive: Bool,
        hasPendingBottomFollow: Bool,
        isInteracting: Bool,
        movedUp: Bool
    ) -> Bool {
        if !rawNearBottom
            && (isBottomSeekActive || (wasNearBottom && hasPendingBottomFollow))
            && !isInteracting
            && !movedUp {
            return true
        }
        return rawNearBottom
    }

    /// Deterministic card precedence shared by `activeAgent` and stage delta projection:
    /// strictly newer `stageSeq` wins; on equal `latestSeq`, `detailCard` wins so `HostChanged`
    /// transitions (`Running -> Idle / waiting`) reflect identically in rows and `StageActivityWave`.
    public static func shouldPreferStageCard(stageLatestSeq: UInt64, detailLatestSeq: UInt64) -> Bool {
        stageLatestSeq > detailLatestSeq
    }

    /// Resolves composer autocomplete panel max height while honoring explicit zero budgets
    /// (preventing an unavailable budget from falling back to an 88–116pt panel).
    public static func resolveAutocompleteMaxHeight(
        budgetLimit: Double?,
        isCompact: Bool,
        isMultilineOrLong: Bool,
        topPadding: Double
    ) -> Double {
        if let limit = budgetLimit {
            guard limit > 0 else { return 0 }
            let panelCap = max(0, limit - topPadding)
            if isCompact { return min(88, panelCap) }
            if isMultilineOrLong { return min(116, panelCap) }
            return min(176, panelCap)
        }
        let defaultCap: Double = isCompact ? 88 : 116
        let panelCap = max(0, defaultCap - topPadding)
        if isCompact { return min(88, panelCap) }
        if isMultilineOrLong { return min(116, panelCap) }
        return min(176, panelCap)
    }
}

/// Pure ownership & deferred bottom-seek state transitions for `StageScrollAnchorController`.
/// Prevents SwiftUI `.id(sessionKey)` view replacement races where an outgoing session's `.onDisappear`
/// runs after the incoming session's `.onAppear` and wipes shared scroll callbacks or detaches the
/// newly mounted `UIScrollView`, and ensures initial bottom-seeks queued before `StageScrollViewBridge`
/// attaches resume automatically the instant the session's `UIScrollView` mounts.
public enum OrbitStageScrollOwnershipLogic {
    /// Advances a monotonic owner token (`0` is reserved for unowned state).
    public static func nextOwnerToken(current: UInt64) -> UInt64 {
        let next = current &+ 1
        return next == 0 ? 1 : next
    }

    /// True only when the disappearing view instance still owns the shared scroll controller.
    public static func shouldReleaseOwnership(
        disappearingToken: UInt64,
        activeToken: UInt64
    ) -> Bool {
        disappearingToken != 0 && disappearingToken == activeToken
    }

    /// True when the currently attached `UIScrollView` belongs to a different session than the
    /// incoming owner and must be detached before starting the incoming session's bottom seek.
    public static func shouldDetachMismatchedScrollView(
        hasAttachedScrollView: Bool,
        attachedSessionId: String?,
        incomingSessionId: String
    ) -> Bool {
        hasAttachedScrollView && attachedSessionId != incomingSessionId
    }

    /// True when `startJumpToBottom` can drive an attached `UIScrollView` immediately rather than
    /// deferring into `pendingBottomSeek` until `StageScrollViewBridge` attaches the session's scroll view.
    public static func canDriveBottomSeekImmediately(
        hasAttachedScrollView: Bool,
        attachedSessionId: String?,
        activeOwnerSessionId: String?
    ) -> Bool {
        guard hasAttachedScrollView,
              let attached = attachedSessionId,
              let active = activeOwnerSessionId else {
            return false
        }
        return attached == active
    }

    /// True when attaching a `UIScrollView` for `attachingSessionId` should preserve and immediately
    /// launch a queued `pendingBottomSeek` for `activeOwnerSessionId`.
    public static func shouldResumePendingBottomSeekOnAttach(
        hasPendingBottomSeek: Bool,
        attachingSessionId: String,
        activeOwnerSessionId: String?
    ) -> Bool {
        guard hasPendingBottomSeek, let active = activeOwnerSessionId else {
            return false
        }
        return attachingSessionId == active
    }
}

public enum OrbitBoardLogic {
    /// Converts any legacy localized Shared Blackboard headings into standard English headings matching Desktop.
    public static func englishSectionTitle(_ rawTitle: String) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "目标", "任务目标":
            return "Goal"
        case "决策与契约", "约定与契约":
            return "Decisions & Contracts"
        case "任务列表", "任务分工", "待办":
            return "Tasks"
        case "发现与问题", "审查发现":
            return "Findings"
        case "笔记", "备注":
            return "Notes"
        default:
            return trimmed
        }
    }
}

// MARK: - Time, Duration & Hex Color Logic

// MARK: - Store Shared Value Types

public enum OrbitGitReviewScope: String, CaseIterable, Identifiable, Equatable, Sendable {
    case workingTree = "working_tree"
    case staged = "staged"
    case all = "all"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .workingTree: return "Unstaged"
        case .staged: return "Staged"
        case .all: return "All Changes"
        }
    }
}

public enum OrbitComposerUploadState: Equatable, Hashable, Sendable {
    case idle
    case uploading
    case uploaded
    case failed(String)
}

public struct OrbitPendingArchiveUndo: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let agentId: String
    public let title: String
    public let archivedAt: Date

    public init(hostId: String, agentId: String, title: String, archivedAt: Date = Date()) {
        self.id = "\(hostId)::\(agentId)::\(archivedAt.timeIntervalSince1970)"
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.archivedAt = archivedAt
    }
}

public struct OrbitSubagentInspectorTarget: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let parentHostId: String?
    public let parentAgentId: String
    public let childAgentId: String?
    public let providerSubagentId: String?
    public let title: String
    public let fallbackPrompt: String?

    public var resolvedParentHostId: String {
        if let parentHostId {
            let trimmed = parentHostId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return hostId
    }

    public init(
        hostId: String,
        parentHostId: String? = nil,
        parentAgentId: String,
        childAgentId: String? = nil,
        providerSubagentId: String? = nil,
        title: String,
        fallbackPrompt: String? = nil
    ) {
        let subKey = childAgentId ?? providerSubagentId ?? UUID().uuidString
        self.id = "\(hostId)::\(parentAgentId)::\(subKey)"
        self.hostId = hostId
        self.parentHostId = parentHostId
        self.parentAgentId = parentAgentId
        self.childAgentId = childAgentId
        self.providerSubagentId = providerSubagentId
        self.title = title
        self.fallbackPrompt = fallbackPrompt
    }
}

public enum OrbitSubagentDisplayLogic {
    /// Mirrors Desktop `SubagentTab`'s `projectedPromptOnly` guard:
    /// returns true when `providerSubagentTurns` only contains a single synthetic fallback prompt
    /// (`seq == 0`, `messageId == "sub_prompt_<providerSubagentId>"`) and no actual work or reply rows.
    public static func isProjectedProviderPromptOnly(
        turnCount: Int,
        hasContent: Bool,
        promptSeq: UInt64?,
        promptMessageId: String?,
        providerSubagentId: String
    ) -> Bool {
        guard turnCount == 1, !hasContent, let promptSeq, let promptMessageId else {
            return false
        }
        return promptSeq == 0 && promptMessageId == "sub_prompt_\(providerSubagentId)"
    }

    /// Matches `orbit-client-core` placeholder provider-name filter so passing an explicit
    /// `fallbackPrompt` never bypasses Rust Core's subtitle filtering.
    public static func sanitizedProviderFallbackPrompt(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        switch trimmed.lowercased() {
        case "antigravity", "codex", "claude", "claude code", "opencode", "gemini", "gemini cli", "pi":
            return nil
        default:
            return trimmed
        }
    }

    public static let delegatedDirectiveCollapseCharThreshold: Int = 240
    public static let delegatedDirectiveCollapseLineThreshold: Int = 4

    /// Canonical 4-client threshold: collapse delegated directives over 240 chars or 4 lines.
    public static func isDelegatedDirectiveLong(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count > delegatedDirectiveCollapseCharThreshold {
            return true
        }
        let normalized = trimmed.replacingOccurrences(of: "\r\n", with: "\n")
        let lineCount = normalized.split(separator: "\n", omittingEmptySubsequences: false).count
        return lineCount > delegatedDirectiveCollapseLineThreshold
    }

    /// Scheme B cross-client rule routing delegated prompts to the shared right-aligned elevated
    /// prompt bubble with a quiet outside top-right provenance label (`From {source}`, no rewind):
    /// - All prompts inside provider-native subagents are parent-delegated directives.
    /// - Legacy managed child opening prompts (`turnIndex == 0`, no attachment badges, non-empty `parentAgentId`)
    ///   also render with delegated parent provenance.
    /// - Subsequent (`turnIndex > 0` or badge-bearing) prompts in managed subagents remain plain human bubbles.
    public static func shouldRenderUserPromptAsDelegatedDirective(
        isProviderSubagent: Bool,
        turnIndex: Int,
        parentAgentId: String?,
        badgeCount: Int
    ) -> Bool {
        let hasParent = !(parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return OrbitSubagentTreeLogic.shouldRenderUserPromptAsDelegatedDirective(
            isProviderSubagent: isProviderSubagent,
            turnIndex: turnIndex,
            hasParentAgent: hasParent,
            badgeCount: badgeCount
        )
    }

    /// "Silent when normal" delivery status filter: hide routine `dispatched` / `settled` states
    /// and surface only non-normal `queued` ("Queued") or `dropped` ("Canceled") indicators.
    public static func visibleDeliveryStatus(
        _ status: OrbitAgentMessageDeliveryStatusKind?
    ) -> OrbitVisibleDeliveryStatus? {
        guard let status else { return nil }
        switch status {
        case .queued:
            return .queued
        case .dropped:
            return .dropped
        case .dispatched, .settled:
            return nil
        }
    }

    /// Returns the localization key for non-normal delivery status text, or `nil` when normal.
    public static func visibleDeliveryStatusLabel(
        _ status: OrbitAgentMessageDeliveryStatusKind?
    ) -> String? {
        visibleDeliveryStatus(status)?.localizationKey
    }

    /// True when a raw source title refers to the Personal Agent (including legacy `"Personal Router"`).
    public static func isPersonalAgentSourceTitle(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        switch trimmed.lowercased() {
        case "personal router", "personal agent", "router", "@router", "个人代理", "个人助手", "パーソナルエージェント":
            return true
        default:
            return false
        }
    }

    /// True when text starts with an internal Orbit XML/context wrapper tag that should never leak via precomputed blocks.
    public static func isInternalDirectiveWrapperPrefix(_ text: String) -> Bool {
        let lower = text.drop { $0.isWhitespace || $0.isNewline }.lowercased()
        return lower.hasPrefix("<orbit-")
            || lower.hasPrefix("<workspace_rules")
            || lower.hasPrefix("<workflow_instruction")
            || lower.hasPrefix("<attached_context")
    }

    /// Strips leading Orbit protocol noise blocks (`<orbit-fleet-state>`, `<orbit-fleet-delta>`,
    /// `<orbit-control>`, `<orbit-context>`, `<orbit-workspace>`, etc.) and unwraps enclosing
    /// `<orbit-system ...>...</orbit-system>` / `<USER_REQUEST>...</USER_REQUEST>` envelopes so
    /// delegated bubbles never leak raw XML scaffolding.
    public static func sanitizeDelegatedDirectiveText(_ raw: String) -> String {
        var working = OrbitStageParityLogic.stripLeadingProtocolTagBlocks(raw).text
        guard !working.isEmpty else { return "" }

        let lowerWorking = working.lowercased()
        let hasOrbitSystemTag: Bool = {
            let prefix = "<orbit-system"
            guard lowerWorking.hasPrefix(prefix) else { return false }
            let afterIdx = working.index(working.startIndex, offsetBy: prefix.count)
            guard afterIdx < working.endIndex else { return false }
            let nextChar = working[afterIdx]
            return nextChar.isWhitespace || nextChar == ">"
        }()
        if hasOrbitSystemTag,
           let openEnd = working.range(of: ">") {
            let afterOpen = working[openEnd.upperBound...]
            if let closeRange = afterOpen.range(of: "</orbit-system>", options: [.caseInsensitive, .backwards]) {
                let trailing = afterOpen[closeRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if trailing.isEmpty {
                    working = String(afterOpen[..<closeRange.lowerBound])
                }
            } else {
                working = String(afterOpen)
            }
            working = working
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&apos;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
            working = OrbitStageParityLogic.stripLeadingProtocolTagBlocks(working).text
        }

        return OrbitStageParityLogic.unwrapUserRequestEnvelope(working).text
    }
}

public enum OrbitAgentMessageDeliveryStatusKind: String, Equatable, Hashable, Sendable {
    case queued
    case dispatched
    case settled
    case dropped
}

public enum OrbitVisibleDeliveryStatus: String, Equatable, Hashable, Sendable {
    case queued
    case dropped

    /// Canonical localization key matching `Localizable.xcstrings`.
    public var localizationKey: String {
        switch self {
        case .queued: return "Queued"
        case .dropped: return "Canceled"
        }
    }

    public var isFailure: Bool {
        self == .dropped
    }
}

public enum OrbitStepDisplayMode: String, CaseIterable, Identifiable, Equatable, Hashable, Codable, Sendable {
    case alwaysCollapsed = "always_collapsed"
    case expandActive = "expand_active"
    case alwaysExpanded = "always_expanded"

    public static let defaultMode: OrbitStepDisplayMode = .expandActive

    public var id: String { rawValue }

    /// Whether settled outer step groups collapse by default (`false` only for `.alwaysExpanded`).
    public var coalescesExploration: Bool {
        self != .alwaysExpanded
    }

    public static func fromLegacyCoalesceExploration(_ coalesceExploration: Bool) -> OrbitStepDisplayMode {
        coalesceExploration ? .expandActive : .alwaysExpanded
    }

    /// Resolves persisted `stepDisplayMode`, falling back to legacy `coalesceExploration`
    /// when `stepDisplayMode` is unset or unrecognized (`false -> .alwaysExpanded`,
    /// `true -> .expandActive`, both unset -> `.expandActive`).
    public static func fromStorage(
        rawMode: String?,
        legacyCoalesceExploration: Bool? = nil
    ) -> OrbitStepDisplayMode {
        if let raw = rawMode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let parsed = OrbitStepDisplayMode(rawValue: raw) {
            return parsed
        }
        if let legacy = legacyCoalesceExploration {
            return fromLegacyCoalesceExploration(legacy)
        }
        return .defaultMode
    }

    /// Produces initial UI-preferences seed values without overwriting synced remote
    /// preferences with local defaults.
    public static func initialSeedPreference(
        rawMode: String?,
        legacyCoalesceExploration: Bool?
    ) -> (stepDisplayMode: OrbitStepDisplayMode?, legacyCoalesceExploration: Bool?) {
        if let raw = rawMode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let parsed = OrbitStepDisplayMode(rawValue: raw) {
            return (parsed, nil)
        }
        if let legacy = legacyCoalesceExploration {
            return (nil, legacy)
        }
        return (nil, nil)
    }
}

public struct OrbitStepAutoCollapseHoldState: Equatable, Hashable, Sendable {
    public let scopeKey: String
    public let mode: OrbitStepDisplayMode
    public let wasCandidate: Bool
    public let holding: Bool

    public init(
        scopeKey: String,
        mode: OrbitStepDisplayMode,
        wasCandidate: Bool,
        holding: Bool
    ) {
        self.scopeKey = scopeKey
        self.mode = mode
        self.wasCandidate = wasCandidate
        self.holding = holding
    }
}

public enum OrbitStepGroupExpansionLogic {
    public static let autoCollapseDelayMs: Int = 300
    public static let autoCollapseDelayNanoseconds: UInt64 = 300_000_000

    /// Only the latest actively running trailing outer step group in the latest turn
    /// qualifies for automatic expansion under `.expandActive`.
    public static func isAutoExpandCandidate(
        stepDisplayMode: OrbitStepDisplayMode,
        isLiveActive: Bool,
        hasFollowingContent: Bool,
        isLastVisibleSegment: Bool,
        isLastTurn: Bool,
        itemCount: Int
    ) -> Bool {
        stepDisplayMode == .expandActive
            && isLiveActive
            && !hasFollowingContent
            && isLastVisibleSegment
            && isLastTurn
            && itemCount > 0
    }

    /// Resolves outer step-group disclosure state (never inner earlier-step folding or item details).
    /// Explicit user toggles (`userExpanded != nil`) always take precedence over automatic mode
    /// and trailing failure keep-open.
    public static func resolveTargetExpanded(
        stepDisplayMode: OrbitStepDisplayMode,
        userExpanded: Bool?,
        keepOpenForTrailingFailure: Bool,
        isAutoExpandCandidate: Bool,
        holdingAutoCollapse: Bool,
        forceExpanded: Bool = false
    ) -> Bool {
        if forceExpanded {
            return true
        }
        if let userExpanded {
            return userExpanded
        }
        if stepDisplayMode == .alwaysExpanded {
            return true
        }
        if keepOpenForTrailingFailure {
            return true
        }
        if stepDisplayMode == .expandActive {
            return isAutoExpandCandidate || holdingAutoCollapse
        }
        return false
    }

    /// Advances the outer step-group 300ms auto-collapse hold state machine.
    /// - Enters `holding = true` only when `isAutoExpandCandidate` transitions `true -> false`
    ///   for the same `scopeKey` while remaining in `.expandActive`, with no manual user override
    ///   and `!keepOpenForTrailingFailure`.
    /// - Historical/settled groups start with `holding = false` (`0ms` collapse).
    /// - Returning to `isAutoExpandCandidate == true`, changing `scopeKey`, switching
    ///   `stepDisplayMode`, setting a manual `userExpanded`, or entering `keepOpenForTrailingFailure`
    ///   clears `holding` immediately (`0ms`).
    public static func advanceHoldState(
        _ prev: OrbitStepAutoCollapseHoldState,
        scopeKey: String,
        mode: OrbitStepDisplayMode,
        isAutoExpandCandidate: Bool,
        userExpanded: Bool?,
        keepOpenForTrailingFailure: Bool
    ) -> OrbitStepAutoCollapseHoldState {
        let canHold = mode == .expandActive
            && !isAutoExpandCandidate
            && userExpanded == nil
            && !keepOpenForTrailingFailure
        if prev.scopeKey == scopeKey,
           prev.mode == mode,
           prev.wasCandidate == isAutoExpandCandidate {
            if prev.holding && !canHold {
                return OrbitStepAutoCollapseHoldState(
                    scopeKey: scopeKey,
                    mode: mode,
                    wasCandidate: isAutoExpandCandidate,
                    holding: false
                )
            }
            return prev
        }
        let enteredCooldown = prev.scopeKey == scopeKey
            && prev.mode == .expandActive
            && mode == .expandActive
            && prev.wasCandidate
            && !isAutoExpandCandidate
            && userExpanded == nil
            && !keepOpenForTrailingFailure
        return OrbitStepAutoCollapseHoldState(
            scopeKey: scopeKey,
            mode: mode,
            wasCandidate: isAutoExpandCandidate,
            holding: enteredCooldown
        )
    }
}

public struct OrbitCloudSyncUiPreferences: Codable, Equatable, Sendable {
    public var sidebarProjectSort: String?
    public var sidebarThreadFilter: String?
    public var drawerFilter: String?
    public var stepDisplayMode: String?
    public var coalesceExploration: Bool?
    public var defaultPermissionMode: String?
    public var appearanceMode: String?

    public init(
        sidebarProjectSort: String? = nil,
        sidebarThreadFilter: String? = nil,
        drawerFilter: String? = nil,
        stepDisplayMode: String? = nil,
        coalesceExploration: Bool? = nil,
        defaultPermissionMode: String? = nil,
        appearanceMode: String? = nil
    ) {
        self.sidebarProjectSort = sidebarProjectSort
        self.sidebarThreadFilter = sidebarThreadFilter
        self.drawerFilter = drawerFilter
        self.stepDisplayMode = stepDisplayMode
        self.coalesceExploration = coalesceExploration
        self.defaultPermissionMode = defaultPermissionMode
        self.appearanceMode = appearanceMode
    }
}

public enum OrbitTimeLogic {
    public static func formatDurationCompact(_ milliseconds: UInt64) -> String {
        if milliseconds == 0 {
            return "0s"
        }
        if milliseconds < 1_000 {
            return "\(milliseconds)ms"
        }
        let totalSeconds = milliseconds / 1_000
        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return seconds > 0 ? "\(minutes)m \(seconds)s" : "\(minutes)m"
    }

    public static func parseHexColor(_ hex: String) -> (red: Double, green: Double, blue: Double, alpha: Double)? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard let intVal = UInt64(cleaned, radix: 16) else { return nil }
        switch cleaned.count {
        case 3:
            let r = Double((intVal >> 8) & 0xF) / 15.0
            let g = Double((intVal >> 4) & 0xF) / 15.0
            let b = Double(intVal & 0xF) / 15.0
            return (r, g, b, 1.0)
        case 6:
            let r = Double((intVal >> 16) & 0xFF) / 255.0
            let g = Double((intVal >> 8) & 0xFF) / 255.0
            let b = Double(intVal & 0xFF) / 255.0
            return (r, g, b, 1.0)
        case 8:
            let a = Double((intVal >> 24) & 0xFF) / 255.0
            let r = Double((intVal >> 16) & 0xFF) / 255.0
            let g = Double((intVal >> 8) & 0xFF) / 255.0
            let b = Double(intVal & 0xFF) / 255.0
            return (r, g, b, a)
        default:
            return nil
        }
    }
}
