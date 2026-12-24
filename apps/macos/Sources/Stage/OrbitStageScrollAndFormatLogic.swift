import Foundation
import OrbitAppleDesign

// MARK: - Formatting, Bounded JSON/Diff Cache Lifecycle & Scroll Geometry

extension OrbitMacStageLogic {
    private static let cachePurgeHookRegistration: Void = {
        OrbitDesignCacheManager.registerPurgeHook("OrbitMacStageLogic") {
            OrbitMacStageLogic.clearCaches()
        }
    }()

    static func ensureCachePurgeHookRegistered() {
        _ = cachePurgeHookRegistration
    }

    public static func clearCaches() {
        unifiedDiffCache.removeAllObjects()
        prettyJsonCache.removeAllObjects()
    }

    static func contentFingerprint(for text: String) -> (key: NSString, byteCost: Int, prefix64: String, suffix64: String, sampleHash: Int) {
        let utf8 = text.utf8
        let byteCost = utf8.count
        let prefix64 = String(text.prefix(64))
        let suffix64 = String(text.suffix(64))
        var hasher = Hasher()
        hasher.combine(byteCost)
        hasher.combine(prefix64)
        hasher.combine(suffix64)
        if byteCost > 128 {
            // Sample 8 evenly spaced interior slices so large diffs/JSON collide with probability ~0 in O(1).
            let step = max(1, byteCost / 8)
            var offset = step
            while offset < byteCost - 16 {
                let start = utf8.index(utf8.startIndex, offsetBy: offset)
                let end = utf8.index(start, offsetBy: min(16, byteCost - offset))
                for byte in utf8[start..<end] {
                    hasher.combine(byte)
                }
                offset += step
            }
        }
        let sampleHash = hasher.finalize()
        let key: NSString = byteCost <= 4_096
            ? (text as NSString)
            : ("fp:\(byteCost):\(sampleHash)" as NSString)
        return (key, byteCost, prefix64, suffix64, sampleHash)
    }

    public static func formatCompactDuration(ms: Int64) -> String {
        let totalSeconds = max(0, Int(ms / 1_000))
        if totalSeconds < 60 {
            return OrbitL10n.fmtKey("stage.elapsedSeconds", defaultValue: "%ds", totalSeconds)
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes < 60 {
            return seconds > 0
                ? OrbitL10n.fmtKey("stage.elapsedMinutesSeconds", defaultValue: "%dm %ds", minutes, seconds)
                : OrbitL10n.fmtKey("stage.elapsedMinutes", defaultValue: "%dm", minutes)
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return remMinutes > 0
            ? OrbitL10n.fmtKey("stage.elapsedHoursMinutes", defaultValue: "%dh %dm", hours, remMinutes)
            : OrbitL10n.fmtKey("stage.elapsedHours", defaultValue: "%dh", hours)
    }

    public static func formatRelativeTime(timestampMs: Int64, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
        let deltaSec = max(0, Int((nowMs - timestampMs) / 1_000))
        if deltaSec < 60 {
            return OrbitL10n.tr("just now")
        }
        let minutes = max(1, deltaSec / 60)
        if minutes < 60 {
            return OrbitL10n.fmt("%dm ago", minutes)
        }
        let hours = minutes / 60
        if hours < 24 {
            return OrbitL10n.fmt("%dh ago", hours)
        }
        let days = hours / 24
        if days < 14 {
            return OrbitL10n.fmt("%dd ago", days)
        }
        let date = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1_000.0)
        return shortDateFormatter.string(from: date)
    }

    public static func formatFullTimestamp(timestampMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1_000.0)
        return fullTimestampFormatter.string(from: date)
    }

    public static func stripWorkspacePrefix(_ path: String, cwd: String) -> String {
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanPath.isEmpty else { return "" }
        let normalizedPath = cleanPath.replacingOccurrences(of: "\\", with: "/")
        if !cleanCwd.isEmpty {
            let prefix = "/\(cleanCwd)/"
            if normalizedPath.hasPrefix(prefix) {
                return String(normalizedPath.dropFirst(prefix.count))
            }
            if normalizedPath.hasPrefix("\(cleanCwd)/") {
                return String(normalizedPath.dropFirst(cleanCwd.count + 1))
            }
        }
        return cleanPath
    }

    final class PrettyJsonBox: NSObject {
        let byteCost: Int
        let prefix64: String
        let suffix64: String
        let sampleHash: Int
        let formatted: String

        init(byteCost: Int, prefix64: String, suffix64: String, sampleHash: Int, formatted: String) {
            self.byteCost = byteCost
            self.prefix64 = prefix64
            self.suffix64 = suffix64
            self.sampleHash = sampleHash
            self.formatted = formatted
        }
    }

    static let prettyJsonCache: NSCache<NSString, PrettyJsonBox> = {
        let cache = NSCache<NSString, PrettyJsonBox>()
        cache.countLimit = 128
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    public static func formatPrettyJSONPreview(_ raw: String) -> String {
        ensureCachePurgeHookRegistered()
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let fp = contentFingerprint(for: trimmed)
        if let cached = prettyJsonCache.object(forKey: fp.key),
           cached.byteCost == fp.byteCost,
           cached.sampleHash == fp.sampleHash,
           cached.prefix64 == fp.prefix64,
           cached.suffix64 == fp.suffix64 {
            return cached.formatted
        }
        let formatted: String
        if fp.byteCost > 262_144 {
            formatted = String(trimmed.prefix(32_768)) + "\n… [truncated \(fp.byteCost) bytes]"
        } else if let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
                  let output = String(data: pretty, encoding: .utf8) {
            formatted = output
        } else {
            formatted = trimmed
        }
        let box = PrettyJsonBox(
            byteCost: fp.byteCost,
            prefix64: fp.prefix64,
            suffix64: fp.suffix64,
            sampleHash: fp.sampleHash,
            formatted: formatted
        )
        prettyJsonCache.setObject(box, forKey: fp.key, cost: max(1, min(formatted.utf8.count, 512_000)))
        return formatted
    }

    public static func isVideoPath(_ pathOrName: String) -> Bool {
        let ext = (pathOrName as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm", "mkv", "avi"].contains(ext)
    }

    static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    /// Zero-allocation check whether `text` exceeds `threshold` lines, exiting immediately.
    static func lineCountExceeds(_ text: String, threshold: Int) -> Bool {
        if threshold < 0 { return true }
        if text.isEmpty { return false }
        if threshold == 0 { return true }
        var lines = 1
        var prevWasCR = false
        for byte in text.utf8 {
            if byte == 0x0A {
                if !prevWasCR {
                    lines += 1
                    if lines > threshold { return true }
                }
                prevWasCR = false
            } else if byte == 0x0D {
                lines += 1
                if lines > threshold { return true }
                prevWasCR = true
            } else {
                prevWasCR = false
            }
        }
        return false
    }

    private static let fullTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// Resolves which turn is currently active in the reading viewport for the Outline Jump Rail
    /// using O(log N) binary search over monotonically ordered turn frames (120Hz scroll safe).
    public static func resolveActiveVisibleTurnKey(
        framesByKey: [String: CGRect],
        orderedTurnKeys: [String],
        viewportAnchorY: CGFloat
    ) -> String? {
        guard !orderedTurnKeys.isEmpty else { return nil }
        if !framesByKey.isEmpty {
            var lo = 0
            var hi = orderedTurnKeys.count - 1
            var bestIdx: Int? = nil
            var missingFrame = false
            while lo <= hi {
                let mid = (lo + hi) >> 1
                guard let rect = framesByKey[orderedTurnKeys[mid]] else {
                    missingFrame = true
                    break
                }
                if rect.minY <= viewportAnchorY {
                    bestIdx = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            if !missingFrame {
                if let bestIdx {
                    return orderedTurnKeys[bestIdx]
                }
                return orderedTurnKeys.first
            }
        }

        var active: String?
        for key in orderedTurnKeys {
            guard let rect = framesByKey[key] else { continue }
            if active == nil {
                active = key
            }
            if rect.minY <= viewportAnchorY {
                active = key
            } else {
                break
            }
        }
        return active ?? orderedTurnKeys.last
    }
}

/// Pure scroll-geometry model for `NSScrollView`-backed Stage streams.
/// Accounts for `isFlipped` and unified-toolbar `contentInsets` so bottom-pinning,
/// forward-only auto-follow, prepend compensation, and top-pagination never drift or bounce upward.
public struct OrbitMacStageScrollGeometry: Equatable, Sendable {
    public let documentHeight: CGFloat
    public let visibleHeight: CGFloat
    public let contentOriginY: CGFloat
    public let topInset: CGFloat
    public let bottomInset: CGFloat
    public let isFlipped: Bool

    public init(
        documentHeight: CGFloat,
        visibleHeight: CGFloat,
        contentOriginY: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        isFlipped: Bool = true
    ) {
        self.documentHeight = documentHeight
        self.visibleHeight = visibleHeight
        self.contentOriginY = contentOriginY
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.isFlipped = isFlipped
    }

    public var minOriginY: CGFloat {
        -topInset
    }

    public var maxOriginY: CGFloat {
        max(minOriginY, documentHeight + bottomInset - visibleHeight)
    }

    public var scrollableHeight: CGFloat {
        max(0, maxOriginY - minOriginY)
    }

    public var topOriginY: CGFloat {
        isFlipped ? minOriginY : maxOriginY
    }

    public var bottomOriginY: CGFloat {
        isFlipped ? maxOriginY : minOriginY
    }

    public var distanceFromTop: CGFloat {
        if isFlipped {
            return max(0, contentOriginY - minOriginY)
        }
        return max(0, maxOriginY - contentOriginY)
    }

    public var distanceFromBottom: CGFloat {
        if isFlipped {
            return max(0, maxOriginY - contentOriginY)
        }
        return max(0, contentOriginY - minOriginY)
    }

    public var isNearBottom: Bool {
        scrollableHeight <= 16 || distanceFromBottom <= OrbitMacStageLogic.jumpToLatestThresholdPx
    }

    /// Tight threshold used to re-engage automatic bottom pinning when scrolling downward back to bottom.
    public var isInPinReengageZone: Bool {
        scrollableHeight <= 16 || distanceFromBottom <= 20
    }

    /// Returns the target `origin.y` to advance forward to the exact bottom during streaming or
    /// layout growth, or `nil` if already at/past bottom so auto-follow NEVER scrolls upward.
    public var forwardAutoFollowOriginY: CGFloat? {
        if isFlipped {
            return bottomOriginY > contentOriginY + 0.5 ? bottomOriginY : nil
        }
        return bottomOriginY < contentOriginY - 0.5 ? bottomOriginY : nil
    }

    /// Gates upward history pagination so opening a conversation never triggers a spurious prepend
    /// while the scroll view is still settling at the bottom.
    public func shouldTriggerTopPagination(initialScrollSettled: Bool) -> Bool {
        guard initialScrollSettled,
              scrollableHeight > 80,
              !isNearBottom else {
            return false
        }
        return distanceFromTop <= OrbitMacStageLogic.topPaginateThresholdPx
    }

    /// Target `origin.y` to bring a turn's `minY` (in top-down SwiftUI coordinates) cleanly below the unified toolbar.
    public func originYForTurn(frameMinY: CGFloat, topPadding: CGFloat = 16) -> CGFloat {
        let desired = isFlipped
            ? (frameMinY - topInset - topPadding)
            : (maxOriginY - (frameMinY - topPadding))
        return min(maxOriginY, max(minOriginY, desired))
    }

    /// Compensated `origin.y` after prepending older turns above the viewport (`0.0pt` drift).
    public func compensatedOriginYAfterPrepend(previousOriginY: CGFloat, addedHeight: CGFloat) -> CGFloat {
        guard addedHeight > 0.5 else { return previousOriginY }
        let shifted = isFlipped ? (previousOriginY + addedHeight) : previousOriginY
        return min(maxOriginY, max(minOriginY, shifted))
    }

    /// Converts a top-down viewport offset (`distanceFromTop`) back into clamped AppKit `bounds.origin.y`.
    public func originY(forDistanceFromTop topY: CGFloat) -> CGFloat {
        let clampedTopY = min(scrollableHeight, max(0, topY))
        let raw = isFlipped ? (minOriginY + clampedTopY) : (maxOriginY - clampedTopY)
        return min(maxOriginY, max(minOriginY, raw))
    }
}

/// Deterministic, multi-pass scroll-anchor stabilization state for upward history pagination.
/// Preserves live user trackpad/wheel inertia while keeping the anchored turn locked to the exact
/// same viewport pixel across SwiftUI's multi-pass markdown/table/code/image layout refinements.
public struct OrbitPrependAnchorState: Equatable, Sendable {
    public let anchorTurnKey: String?
    public var lastAnchorMinY: CGFloat
    public var lastAnchorHeight: CGFloat
    /// Signed offset `viewportTopY - anchorMinY`. Shifts with live user scroll so inertia never snaps back.
    public var anchorIntraOffsetY: CGFloat
    /// Scales `anchorIntraOffsetY` proportionally when the anchored turn itself re-wraps to a new
    /// height during a width transition (keeping the exact reading line anchored even inside Turn 0
    /// or tall multi-paragraph turns), while prepend pagination keeps exact pixel offset.
    public let scaleIntraOffsetWithHeight: Bool
    public var lastDocHeight: CGFloat
    public var lastObservedTopY: CGFloat
    public let token: UInt64
    public let startedAtMediaTime: CFTimeInterval
    public var hasAppliedInitialShift: Bool

    public init(
        anchorTurnKey: String?,
        lastAnchorMinY: CGFloat,
        lastAnchorHeight: CGFloat = 0,
        anchorIntraOffsetY: CGFloat,
        scaleIntraOffsetWithHeight: Bool = false,
        lastDocHeight: CGFloat,
        lastObservedTopY: CGFloat,
        token: UInt64,
        startedAtMediaTime: CFTimeInterval,
        hasAppliedInitialShift: Bool = false
    ) {
        self.anchorTurnKey = anchorTurnKey
        self.lastAnchorMinY = lastAnchorMinY
        self.lastAnchorHeight = lastAnchorHeight
        self.anchorIntraOffsetY = anchorIntraOffsetY
        self.scaleIntraOffsetWithHeight = scaleIntraOffsetWithHeight
        self.lastDocHeight = lastDocHeight
        self.lastObservedTopY = lastObservedTopY
        self.token = token
        self.startedAtMediaTime = startedAtMediaTime
        self.hasAppliedInitialShift = hasAppliedInitialShift
    }

    /// Incorporates genuine user scroll motion occurring during an active prepend stabilization window
    /// without cancelling anchor lock or snapping the user's momentum back.
    public mutating func recordUserScroll(currentTopY: CGFloat) {
        let userDeltaTopY = currentTopY - lastObservedTopY
        guard abs(userDeltaTopY) > 0.1 else { return }
        anchorIntraOffsetY += userDeltaTopY
        lastObservedTopY = currentTopY
    }

    /// Computes exact clamped `bounds.origin.y` whenever the anchored turn's `GeometryReader` frame shifts.
    public mutating func compensateForAnchorFrameUpdate(
        turnKey: String,
        rect: CGRect,
        geometry: OrbitMacStageScrollGeometry
    ) -> CGFloat? {
        guard let anchorKey = anchorTurnKey,
              anchorKey == turnKey,
              rect.height > 0 else {
            return nil
        }
        let minYChanged = abs(rect.minY - lastAnchorMinY) > 0.5
        let heightChanged = scaleIntraOffsetWithHeight
            && lastAnchorHeight > 1
            && abs(rect.height - lastAnchorHeight) > 0.5
        guard minYChanged || heightChanged else {
            return nil
        }
        if heightChanged && anchorIntraOffsetY > 0 && anchorIntraOffsetY < lastAnchorHeight {
            anchorIntraOffsetY *= (rect.height / lastAnchorHeight)
        }
        let desiredTopY = rect.minY + anchorIntraOffsetY
        let clampedTopY = min(geometry.scrollableHeight, max(0, desiredTopY))
        lastAnchorMinY = rect.minY
        lastAnchorHeight = rect.height
        lastDocHeight = geometry.documentHeight
        lastObservedTopY = clampedTopY
        hasAppliedInitialShift = true
        let targetOriginY = geometry.originY(forDistanceFromTop: clampedTopY)
        return abs(targetOriginY - geometry.contentOriginY) > 0.5 ? targetOriginY : nil
    }

    /// Computes synchronous Pass-1 compensation on `NSView.frameDidChangeNotification`.
    /// Prefers exact `anchorFrame` whenever available; once initial prepend shift has landed and an
    /// `anchorTurnKey` exists, ignores height-only deltas so streaming updates below the viewport never
    /// perturb the user's reading position.
    public mutating func compensateForDocumentHeightChange(
        geometry: OrbitMacStageScrollGeometry,
        anchorFrame: CGRect?,
        allowShrinkOnInitialPass: Bool = false
    ) -> CGFloat? {
        if let anchorKey = anchorTurnKey,
           let rect = anchorFrame,
           rect.height > 0,
           abs(rect.minY - lastAnchorMinY) > 0.5 {
            return compensateForAnchorFrameUpdate(
                turnKey: anchorKey,
                rect: rect,
                geometry: geometry
            )
        }
        if anchorTurnKey != nil && hasAppliedInitialShift {
            lastDocHeight = geometry.documentHeight
            return nil
        }
        let heightDelta = geometry.documentHeight - lastDocHeight
        let shouldShift = (hasAppliedInitialShift || allowShrinkOnInitialPass)
            ? (abs(heightDelta) > 0.5)
            : (heightDelta > 0.5)
        guard shouldShift else { return nil }
        let desiredTopY = lastObservedTopY + heightDelta
        let clampedTopY = min(geometry.scrollableHeight, max(0, desiredTopY))
        lastDocHeight = geometry.documentHeight
        lastObservedTopY = clampedTopY
        hasAppliedInitialShift = true
        let targetOriginY = geometry.originY(forDistanceFromTop: clampedTopY)
        return abs(targetOriginY - geometry.contentOriginY) > 0.5 ? targetOriginY : nil
    }

    /// Resolves whether the document layout has ALREADY shifted prior to `beginPrependCompensation`
    /// running (e.g., when AppKit fires `frameDidChangeNotification` before SwiftUI's `updateNSView`
    /// observes `prependCommitVersion`), so we fall back to the preserved pre-prepend anchor instead
    /// of capturing a post-shift anchor from newly prepended turns.
    public static func didPrependLayoutAlreadyShift(
        stableAnchor: OrbitPrependAnchorState?,
        currentDocHeight: CGFloat,
        currentAnchorFrame: CGRect?,
        lastKnownContentHeight: CGFloat
    ) -> Bool {
        if let stable = stableAnchor {
            if currentDocHeight > stable.lastDocHeight + 1.0 {
                return true
            }
            if let rect = currentAnchorFrame,
               rect.height > 0,
               abs(rect.minY - stable.lastAnchorMinY) > 1.0 {
                return true
            }
        }
        return lastKnownContentHeight > 0 && currentDocHeight > lastKnownContentHeight + 1.0
    }
}
