#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

// MARK: - Drawer Swipe vs Horizontal Scroll Gesture Arbitration (Parity-2)

public enum OrbitDrawerPanLock: Equatable, Sendable {
    case undecided
    case allowDrawer
    case lockToHorizontalScroll
}

public enum OrbitDrawerGestureArbitration {
    public static let leftEdgeEpsilon: Double = 0.5
    private static let horizontalDominanceRatio: Double = 1.15

    /// Evaluates the opening pan gesture at touch-start / first movement:
    /// - When a competing horizontal scroller is scrolled past `leftEdgeEpsilon` (`> 0.5pt`), locks the
    ///   entire gesture to horizontal scroll so mid-stroke reversals past `0` never yank the drawer open.
    /// - When the user first swipes deeper into the horizontal scroller (`forwardDx < -0.5`), locks the
    ///   entire gesture to horizontal scroll even if the finger later reverses without lifting.
    /// - When resting at the leading edge (`<= 0.5pt`) with a fresh forward horizontal swipe
    ///   (`forwardDx > 0 && |dx| > |dy| * 1.15`), allows the sidebar drawer to open.
    public static func evaluateOpenStart(
        hasHorizontalScroller: Bool,
        scrollerLeadingOffset: Double,
        dx: Double,
        dy: Double,
        isRTL: Bool = false
    ) -> OrbitDrawerPanLock {
        guard dx.isFinite, dy.isFinite else { return .undecided }
        let forwardDx = isRTL ? -dx : dx
        let isHorizontalDominant = abs(dx) > abs(dy) * horizontalDominanceRatio

        guard hasHorizontalScroller else {
            return (forwardDx > 0 && isHorizontalDominant) ? .allowDrawer : .undecided
        }
        if !scrollerLeadingOffset.isFinite || scrollerLeadingOffset > leftEdgeEpsilon {
            return .lockToHorizontalScroll
        }
        if forwardDx < -leftEdgeEpsilon {
            return .lockToHorizontalScroll
        }
        if forwardDx > 0 && isHorizontalDominant && scrollerLeadingOffset <= leftEdgeEpsilon {
            return .allowDrawer
        }
        return .undecided
    }

    /// Symmetric arbitration rule for closing an already-open sidebar drawer over a horizontal scroller.
    public static func evaluateCloseStart(
        hasHorizontalScroller: Bool,
        scrollerTrailingOffset: Double,
        dx: Double,
        dy: Double,
        isRTL: Bool = false
    ) -> OrbitDrawerPanLock {
        guard dx.isFinite, dy.isFinite else { return .undecided }
        let forwardDx = isRTL ? -dx : dx
        let backwardDx = -forwardDx
        let isHorizontalDominant = abs(dx) > abs(dy) * horizontalDominanceRatio

        guard hasHorizontalScroller else {
            return (backwardDx > 0 && isHorizontalDominant) ? .allowDrawer : .undecided
        }
        if !scrollerTrailingOffset.isFinite || scrollerTrailingOffset > leftEdgeEpsilon {
            return .lockToHorizontalScroll
        }
        if backwardDx < -leftEdgeEpsilon {
            return .lockToHorizontalScroll
        }
        if backwardDx > 0 && isHorizontalDominant && scrollerTrailingOffset <= leftEdgeEpsilon {
            return .allowDrawer
        }
        return .undecided
    }

    /// Returns `true` when `locationX` lies within the interactive drawer edge band
    /// expanded by the corresponding physical safe-area inset (notch / Dynamic Island in landscape).
    /// In LTR (`isRTL == false`), checks `[0, safeAreaLeading + edgeWidth]`.
    /// In RTL (`isRTL == true`), checks `[containerWidth - (safeAreaTrailing + edgeWidth), containerWidth]`.
    public static func isWithinSafeEdge(
        locationX: Double,
        containerWidth: Double,
        safeAreaLeading: Double,
        safeAreaTrailing: Double,
        edgeWidth: Double,
        isRTL: Bool = false
    ) -> Bool {
        guard locationX.isFinite,
              containerWidth.isFinite,
              safeAreaLeading.isFinite,
              safeAreaTrailing.isFinite,
              edgeWidth.isFinite,
              containerWidth > 0,
              edgeWidth > 0,
              locationX >= 0,
              locationX <= containerWidth else {
            return false
        }
        if isRTL {
            let inset = max(0, safeAreaTrailing)
            return locationX >= max(0, containerWidth - (inset + edgeWidth))
        }
        let inset = max(0, safeAreaLeading)
        return locationX <= min(containerWidth, inset + edgeWidth)
    }
}

// MARK: - Context Window Occupancy Logic (Parity-6)

public enum OrbitOccupancyTier: Equatable, Sendable {
    case normal
    case warning
    case critical
}

public enum OrbitContextOccupancyLogic {
    public static let warningThreshold: Double = 70.0
    public static let criticalThreshold: Double = 90.0
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Classifies raw occupancy percentage: `>= 90` critical, `>= 70` warning, else normal.
    public static func tier(forPercent percent: Double) -> OrbitOccupancyTier {
        guard percent.isFinite else { return .normal }
        if percent >= criticalThreshold { return .critical }
        if percent >= warningThreshold { return .warning }
        return .normal
    }

    /// Rounds and clamps `percent` safely into `0...100`. Non-finite `NaN` yields `0`.
    public static func clampedPercent(_ percent: Double) -> Int {
        guard !percent.isNaN else { return 0 }
        if percent <= 0 { return 0 }
        if percent >= 100 { return 100 }
        return Int(percent.rounded())
    }

    /// Returns an SF Symbol name available since iOS 16.0 matching the occupancy tier.
    public static func symbolName(forPercent percent: Double) -> String {
        switch tier(forPercent: percent) {
        case .critical:
            return "gauge.high"
        case .warning:
            return "gauge.medium"
        case .normal:
            return "gauge.low"
        }
    }

    /// Formats a token count compactly using POSIX decimal punctuation (e.g. `850`, `12.4k`, `1.2M`).
    public static func formatTokenCount(_ tokens: UInt64) -> String {
        if tokens >= 999_950 {
            return String(format: "%.1fM", locale: posixLocale, Double(tokens) / 1_000_000.0)
        }
        if tokens >= 1_000 {
            return String(format: "%.1fk", locale: posixLocale, Double(tokens) / 1_000.0)
        }
        return "\(tokens)"
    }
}

// MARK: - Window Appearance Targeting (Prevents Opaque Paint on UIKit Overlay Windows)

public enum OrbitWindowAppearanceLogic {
    /// Only exact app-owned `UIWindow` instances at `.normal` window level should receive
    /// opaque canvas `backgroundColor` and appearance styling. Private UIKit overlay windows
    /// such as `UITextEffectsWindow` (level 10) and `UIRemoteKeyboardWindow` stay transparent
    /// full-screen layers above the app window; painting them opaque causes a permanent black
    /// screen after returning from background or switching themes.
    public static func shouldStyleWindow(
        isExactUIWindow: Bool,
        windowLevelRaw: Double,
        normalLevelRaw: Double = 0.0
    ) -> Bool {
        isExactUIWindow && windowLevelRaw == normalLevelRaw
    }
}

// MARK: - Goal Slash Command Parsing (Desktop Parity)

public enum OrbitGoalSlashAction: Equatable, Sendable {
    case none
    case inspect
    case edit
    case clear
    case start(objective: String)
}

public enum OrbitGoalSlashCommandLogic {
    private static let clearAliases: Set<String> = [
        "clear", "stop", "off", "cancel", "reset", "none"
    ]

    /// Classifies a composer draft + optional explicit slash directive into a `/goal` action,
    /// matching Desktop `apps/desktop/src/lib/slash-commands.ts` verbatim.
    public static func classify(
        rawText: String,
        explicitDirectiveRaw: String?
    ) -> OrbitGoalSlashAction {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitIsGoal = explicitDirectiveRaw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "goal"

        let goalArg: String?
        if explicitIsGoal {
            goalArg = trimmed
        } else {
            let lower = trimmed.lowercased()
            if lower == "/goal" {
                goalArg = ""
            } else if lower.hasPrefix("/goal"),
                      let afterIndex = trimmed.index(trimmed.startIndex, offsetBy: 5, limitedBy: trimmed.endIndex),
                      afterIndex < trimmed.endIndex,
                      trimmed[afterIndex].isWhitespace {
                goalArg = trimmed[afterIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                goalArg = nil
            }
        }

        guard let arg = goalArg else { return .none }
        let argLower = arg.lowercased()
        if argLower.isEmpty {
            return .inspect
        }
        if argLower == "edit" {
            return .edit
        }
        if clearAliases.contains(argLower) {
            return .clear
        }
        return .start(objective: arg)
    }
}

// MARK: - Personal Agent Candidate Ranking (Core & Desktop Parity)

public struct OrbitPersonalAgentCandidate: Equatable, Sendable {
    public let hostId: String
    public let agentId: String
    public let isPrimaryRouterHost: Bool
    public let isHostOnline: Bool
    public let updatedAtRfc3339: String

    public init(
        hostId: String,
        agentId: String,
        isPrimaryRouterHost: Bool,
        isHostOnline: Bool,
        updatedAtRfc3339: String
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.isPrimaryRouterHost = isPrimaryRouterHost
        self.isHostOnline = isHostOnline
        self.updatedAtRfc3339 = updatedAtRfc3339
    }
}

public enum OrbitPersonalAgentResolutionLogic {
    /// Picks the single canonical Personal Agent across all connected hosts using the exact
    /// tie-breaking order used by `orbit-client-core` and Desktop:
    /// primary router host -> online host -> newest `updatedAtRfc3339` -> deterministic `(hostId, agentId)`.
    public static func selectPrimary(
        from candidates: [OrbitPersonalAgentCandidate]
    ) -> OrbitPersonalAgentCandidate? {
        candidates.min { lhs, rhs in
            if lhs.isPrimaryRouterHost != rhs.isPrimaryRouterHost {
                return lhs.isPrimaryRouterHost
            }
            if lhs.isHostOnline != rhs.isHostOnline {
                return lhs.isHostOnline
            }
            let tsCmp = OrbitDateLogic.compareRfc3339(lhs.updatedAtRfc3339, rhs.updatedAtRfc3339)
            if tsCmp != .orderedSame {
                return tsCmp == .orderedDescending
            }
            if lhs.hostId != rhs.hostId {
                return lhs.hostId < rhs.hostId
            }
            return lhs.agentId < rhs.agentId
        }
    }
}


// MARK: - Composer Draft Sync & Clear Convergence Logic

public enum OrbitComposerDraftSyncLogic {
    /// Normalizes line endings and trims outer whitespace/newlines for comparing
    /// a composer draft against a confirmed remote `UserPrompt` or queued prompt.
    public static func normalizedComparableText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns `true` when `draftText` matches a submitted or server-queued prompt and
    /// should be cleared without ever dropping newly typed local user input.
    public static func shouldClearDraftMatchingSubmittedPrompt(
        draftText: String,
        submittedCandidates: [String],
        isNewlyObservedPrompt: Bool,
        isFromRemote: Bool,
        wasLocallyEditedInSession: Bool,
        isRemoteDraftAbsentOnOnlineHost: Bool
    ) -> Bool {
        let normDraft = normalizedComparableText(draftText)
        guard !normDraft.isEmpty else { return false }
        let matches = submittedCandidates.contains { candidate in
            let norm = normalizedComparableText(candidate)
            return !norm.isEmpty && norm == normDraft
        }
        guard matches else { return false }
        if isNewlyObservedPrompt {
            return isFromRemote || !wasLocallyEditedInSession || isRemoteDraftAbsentOnOnlineHost
        }
        // On cold start / revisiting a session with an already-seen prompt, never wipe text
        // actively edited by the user in this app run.
        guard !wasLocallyEditedInSession else { return false }
        return isFromRemote || isRemoteDraftAbsentOnOnlineHost
    }

    /// Returns `true` when a draft absent from an online sync-capable daemon snapshot
    /// should be cleared locally (clears remote-origin or previously-synced drafts while
    /// preserving genuinely local offline drafts).
    public static func shouldClearMissingRemoteDraft(
        isHostOnlineWithDraftSync: Bool,
        isDraftFromRemote: Bool,
        wasPreviouslyInRemoteSnapshot: Bool,
        wasLocallyEditedInSession: Bool
    ) -> Bool {
        guard isHostOnlineWithDraftSync else { return false }
        if wasLocallyEditedInSession && !isDraftFromRemote {
            return false
        }
        return isDraftFromRemote || wasPreviouslyInRemoteSnapshot
    }
}

// MARK: - Inline Code / Math Pill Display & Copy Normalization

public enum OrbitInlineCodeTextLogic {
    public static let attributeKey = NSAttributedString.Key("dev.orbit.inlinePill")
    public static let maxUnbrokenSpanUTF16Length: Int = 24
    private static let nbsp = "\u{00A0}"

    /// Converts ASCII spaces inside short single-line inline code / math spans into non-breaking
    /// spaces so compact tokens like `` `< -2pt` `` or `` `<30 s` `` stay together on one line
    /// instead of stranding an operator at the end of a wrapped line.
    public static func displayText(forInlinePill raw: String) -> String {
        guard raw.contains(" "),
              raw.utf16.count <= maxUnbrokenSpanUTF16Length,
              !raw.contains("\n"),
              !raw.contains("\r"),
              !raw.contains("\t"),
              !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            return raw
        }
        return raw.replacingOccurrences(of: " ", with: nbsp)
    }

    /// Restores non-breaking spaces injected into `.orbitInlinePill` runs back to standard ASCII
    /// spaces (`0x20`) when copying or quoting selected text, leaving regular prose untouched.
    public static func plainTextNormalizingInlinePills(in attributed: NSAttributedString, range: NSRange) -> String {
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: attributed.length))
        guard clamped.length > 0 else { return "" }
        let nsString = attributed.string as NSString
        var hasPillNBSP = false
        attributed.enumerateAttribute(attributeKey, in: clamped, options: []) { value, subRange, stop in
            if value != nil, nsString.substring(with: subRange).contains(nbsp) {
                hasPillNBSP = true
                stop.pointee = true
            }
        }
        guard hasPillNBSP else {
            return nsString.substring(with: clamped)
        }
        var out = ""
        out.reserveCapacity(clamped.length)
        attributed.enumerateAttribute(attributeKey, in: clamped, options: []) { value, subRange, _ in
            let chunk = nsString.substring(with: subRange)
            if value != nil {
                out.append(chunk.replacingOccurrences(of: nbsp, with: " "))
            } else {
                out.append(chunk)
            }
        }
        return out
    }
}

// MARK: - Fast Scroll & Scrollbar Indicator Scrubbing Policy

public enum OrbitScrollScrubLogic {
    /// Defer automatic top history prefetch while vertical speed exceeds this threshold (pt/s).
    public static let highVelocityDeferThresholdPtsPerSec: Double = 1800
    /// Resume/flush a deferred top prefetch once vertical speed slows to or below this threshold (pt/s).
    public static let settleResumeThresholdPtsPerSec: Double = 1000
    /// Trailing settle wait after indicator release or rapid scroll deceleration before prefetching.
    public static let prefetchSettleDelaySeconds: TimeInterval = 0.12
    /// Dwell debounce on RAM-cache-missed row `.task` work (diagrams, thumbnails, async markdown)
    /// so rows skipped during rapid scrollbar scrubbing trigger zero disk/RPC/WebView work.
    public static let rowAsyncMissDebounceNanoseconds: UInt64 = 90_000_000

    /// Returns `true` when the user is dragging UIKit's native scroll indicator thumb rather than
    /// panning scroll content directly (`panGestureRecognizer` stays inactive during indicator scrubs).
    public static func isIndicatorScrubbing(
        isDragging: Bool,
        isTracking: Bool,
        isPhaseInteracting: Bool,
        isPanGestureActive: Bool
    ) -> Bool {
        (isDragging || isTracking || isPhaseInteracting) && !isPanGestureActive
    }

    /// Computes exponentially smoothed vertical scroll speed in `pt/s`, rejecting degenerate frame intervals.
    public static func smoothedSpeedPtsPerSec(
        deltaY: Double,
        deltaTime: TimeInterval,
        previousSpeed: Double
    ) -> Double {
        guard deltaY.isFinite, deltaTime.isFinite, deltaTime > 0 else {
            return max(0, previousSpeed.isFinite ? previousSpeed : 0)
        }
        // Reset momentum after a brief pause (> 180ms between offset samples).
        if deltaTime > 0.18 {
            return min(40_000, abs(deltaY) / deltaTime)
        }
        let clampedDt = max(0.004, deltaTime)
        let instant = min(40_000, abs(deltaY) / clampedDt)
        let prev = max(0, previousSpeed.isFinite ? previousSpeed : 0)
        return prev * 0.4 + instant * 0.6
    }

    /// Defers automatic top history pagination while holding the scrollbar thumb or scrolling fast
    /// so prepends do not fight UIKit's proportional thumb drag mapping.
    public static func shouldDeferTopPrefetch(
        speedPtsPerSec: Double,
        isIndicatorScrubbing: Bool
    ) -> Bool {
        if isIndicatorScrubbing { return true }
        return speedPtsPerSec.isFinite && speedPtsPerSec > highVelocityDeferThresholdPtsPerSec
    }

    /// Returns `true` when a previously deferred top prefetch is safe to execute.
    public static func shouldFlushDeferredTopPrefetch(
        offsetFromTop: Double,
        viewportHeight: Double,
        isPullToRefreshActive: Bool,
        isIndicatorScrubbing: Bool,
        speedPtsPerSec: Double
    ) -> Bool {
        guard !isPullToRefreshActive,
              !isIndicatorScrubbing,
              viewportHeight > 0,
              offsetFromTop.isFinite,
              offsetFromTop >= -2,
              offsetFromTop <= viewportHeight else {
            return false
        }
        return !speedPtsPerSec.isFinite || speedPtsPerSec <= settleResumeThresholdPtsPerSec
    }

    /// Prevents an in-flight prepend anchor restore from writing `contentOffset` against an active
    /// scrollbar indicator thumb drag.
    public static func shouldSkipPrependOffsetWrite(isIndicatorScrubbing: Bool) -> Bool {
        isIndicatorScrubbing
    }
}
