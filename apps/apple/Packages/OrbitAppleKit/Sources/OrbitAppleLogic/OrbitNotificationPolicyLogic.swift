import Foundation

// MARK: - Notification Trigger & Sound Types

public enum OrbitNotificationTriggerKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case approval
    case turnComplete = "turn_complete"
    case agentError = "agent_error"
    case goalFinished = "goal_finished"

    public var defaultSoundKind: OrbitNotificationSoundKind {
        switch self {
        case .approval:
            return .approval
        case .agentError:
            return .error
        case .turnComplete, .goalFinished:
            return .default
        }
    }
}

public enum OrbitNotificationSoundKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case `default`
    case approval
    case error
}

// MARK: - Notification Action Safety Policy (`apps/desktop/src-tauri/src/notifications.rs:191-208`)

public enum OrbitNotificationActionPolicy: Equatable, Hashable, Sendable {
    /// Plan review, `human_only`, high/critical risk, or missing `permissionRequestId`:
    /// strictly forbids blind Approve/Deny buttons and exposes only `"Open to Review"`.
    case openToReviewOnly

    /// Standard permission gate: exposes inline Approve / Deny using exact wire decision tokens.
    case inlineApproveDeny(allowDecision: String, denyDecision: String)

    public var wireActionsMode: String {
        switch self {
        case .openToReviewOnly:
            return "open_to_review_only"
        case .inlineApproveDeny:
            return "approve_deny_open"
        }
    }

    public var permitsInlineApproval: Bool {
        if case .inlineApproveDeny = self { return true }
        return false
    }
}

public enum OrbitParsedNotificationAction: String, Equatable, Hashable, Sendable {
    case approve
    case deny
    case open
    case dismissed
}

public enum OrbitNotificationSafetyPolicy {
    public static let defaultAllowDecisionToken = "allow"
    public static let defaultDenyDecisionToken = "deny"

    /// Authoritative policy mirroring `apps/desktop/src-tauri/src/notifications.rs:191-208`:
    /// - `isPlanApproval || humanOnly || riskLevel in (.high, .critical) || requestId.isEmpty` => `.openToReviewOnly`
    /// - Otherwise `.inlineApproveDeny(allowDecision:denyDecision:)` preserving exact wire tokens.
    public static func resolveActionPolicy(
        permissionRequestId: String?,
        isPlanApproval: Bool,
        humanOnly: Bool,
        riskLevel: OrbitPermissionRiskLevel?,
        allowDecision: String? = nil,
        denyDecision: String? = nil
    ) -> OrbitNotificationActionPolicy {
        let trimmedReqId = permissionRequestId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isHighRisk = riskLevel == .high || riskLevel == .critical
        if trimmedReqId.isEmpty || isPlanApproval || humanOnly || isHighRisk {
            return .openToReviewOnly
        }

        let trimmedAllow = allowDecision?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedDeny = denyDecision?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .inlineApproveDeny(
            allowDecision: trimmedAllow.isEmpty ? defaultAllowDecisionToken : trimmedAllow,
            denyDecision: trimmedDeny.isEmpty ? defaultDenyDecisionToken : trimmedDeny
        )
    }

    /// String risk-level overload directly mirroring `notifications.rs` wire deserialization.
    public static func resolveActionPolicy(
        permissionRequestId: String?,
        isPlanApproval: Bool,
        humanOnly: Bool,
        riskLevelString: String?,
        allowDecision: String? = nil,
        denyDecision: String? = nil
    ) -> OrbitNotificationActionPolicy {
        let parsedRisk: OrbitPermissionRiskLevel? = {
            guard let raw = riskLevelString?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !raw.isEmpty
            else {
                return nil
            }
            // Fail closed on unrecognized non-empty risk strings so unknown future risk tiers
            // never bypass review and allow blind lock-screen inline approvals.
            return OrbitPermissionRiskLevel(rawValue: raw) ?? .critical
        }()
        return resolveActionPolicy(
            permissionRequestId: permissionRequestId,
            isPlanApproval: isPlanApproval,
            humanOnly: humanOnly,
            riskLevel: parsedRisk,
            allowDecision: allowDecision,
            denyDecision: denyDecision
        )
    }

    /// Parses OS notification action tokens (`notifications.rs:218-228`).
    public static func parseActionToken(_ raw: String) -> OrbitParsedNotificationAction {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "approve", "allow":
            return .approve
        case "deny", "reject":
            return .deny
        case "open", "review", "open to review", "@contentclicked", "default":
            return .open
        default:
            return .dismissed
        }
    }

    /// Strips control characters and enforces a safe character bound (`notifications.rs:231-244`).
    public static func sanitizeNotificationText(_ raw: String, maxChars: Int) -> String {
        let cleaned = String(raw.unicodeScalars.map { scalar -> Character in
            if CharacterSet.controlCharacters.contains(scalar) {
                return " "
            }
            return Character(scalar)
        }).trimmingCharacters(in: .whitespacesAndNewlines)

        let bound = max(0, maxChars)
        if cleaned.count <= bound {
            return cleaned
        }
        guard bound > 0 else { return "" }
        let prefixCount = max(0, bound - 1)
        return String(cleaned.prefix(prefixCount)) + "…"
    }
}

// MARK: - Quiet Hours (Midnight Wrap-Around)

public struct OrbitNotificationQuietHours: Codable, Equatable, Hashable, Sendable {
    public static let defaultStartHour = 23
    public static let defaultEndHour = 7

    public var enabled: Bool
    public var startHour: Int
    public var endHour: Int

    public init(
        enabled: Bool = false,
        startHour: Int = OrbitNotificationQuietHours.defaultStartHour,
        endHour: Int = OrbitNotificationQuietHours.defaultEndHour
    ) {
        self.enabled = enabled
        self.startHour = Self.normalizeHour(startHour)
        self.endHour = Self.normalizeHour(endHour)
    }

    public static func normalizeHour(_ hour: Int) -> Int {
        ((hour % 24) + 24) % 24
    }

    /// Midnight wrap-around window check mirroring `store-helpers.ts:isHourInQuietWindow`:
    /// - `start == end` -> `false` (empty window)
    /// - `start < end` -> `hour >= start && hour < end`
    /// - `start > end` (crosses midnight, e.g. `23:00–07:00`) -> `hour >= start || hour < end`
    public static func isHourInQuietWindow(
        hour: Int,
        startHour: Int = defaultStartHour,
        endHour: Int = defaultEndHour
    ) -> Bool {
        let h = normalizeHour(hour)
        let s = normalizeHour(startHour)
        let e = normalizeHour(endHour)
        if s == e { return false }
        if s < e { return h >= s && h < e }
        return h >= s || h < e
    }

    public func isQuiet(atHour hour: Int) -> Bool {
        guard enabled else { return false }
        return Self.isHourInQuietWindow(hour: hour, startHour: startHour, endHour: endHour)
    }

    public func isQuiet(at date: Date, calendar: Calendar = .current) -> Bool {
        guard enabled else { return false }
        let hour = calendar.component(.hour, from: date)
        return Self.isHourInQuietWindow(hour: hour, startHour: startHour, endHour: endHour)
    }
}

// MARK: - Foreground Suppression & Dispatch Decision

public enum OrbitNotificationSuppressionReason: String, Codable, Equatable, Hashable, Sendable {
    case triggerDisabled = "trigger_disabled"
    case appForegroundFocused = "app_foreground_focused"
    case quietHours = "quiet_hours"
}

public struct OrbitNotificationDeliveryPreferences: Codable, Equatable, Hashable, Sendable {
    public var notifyApproval: Bool
    public var notifyTurnComplete: Bool
    public var notifyAgentError: Bool
    public var notifyGoalFinished: Bool
    public var soundEnabled: Bool
    public var quietHours: OrbitNotificationQuietHours

    public init(
        notifyApproval: Bool = true,
        notifyTurnComplete: Bool = true,
        notifyAgentError: Bool = true,
        notifyGoalFinished: Bool = true,
        soundEnabled: Bool = true,
        quietHours: OrbitNotificationQuietHours = OrbitNotificationQuietHours()
    ) {
        self.notifyApproval = notifyApproval
        self.notifyTurnComplete = notifyTurnComplete
        self.notifyAgentError = notifyAgentError
        self.notifyGoalFinished = notifyGoalFinished
        self.soundEnabled = soundEnabled
        self.quietHours = quietHours
    }

    public func isTriggerEnabled(_ trigger: OrbitNotificationTriggerKind) -> Bool {
        switch trigger {
        case .approval:
            return notifyApproval
        case .turnComplete:
            return notifyTurnComplete
        case .agentError:
            return notifyAgentError
        case .goalFinished:
            return notifyGoalFinished
        }
    }
}

public struct OrbitNotificationDispatchDecision: Equatable, Hashable, Sendable {
    public let shouldDeliver: Bool
    public let shouldPlaySound: Bool
    public let soundKind: OrbitNotificationSoundKind
    public let suppressionReason: OrbitNotificationSuppressionReason?

    public init(
        shouldDeliver: Bool,
        shouldPlaySound: Bool,
        soundKind: OrbitNotificationSoundKind,
        suppressionReason: OrbitNotificationSuppressionReason? = nil
    ) {
        self.shouldDeliver = shouldDeliver
        self.shouldPlaySound = shouldPlaySound
        self.soundKind = soundKind
        self.suppressionReason = suppressionReason
    }
}

public enum OrbitNotificationPolicyLogic {
    /// Decides whether to deliver a desktop/mobile notification and whether to play its chime,
    /// mirroring `apps/desktop/src/lib/notifications.ts`.
    public static func evaluateDispatch(
        trigger: OrbitNotificationTriggerKind,
        preferences: OrbitNotificationDeliveryPreferences,
        isAppVisibleAndFocused: Bool,
        currentHour: Int,
        soundOverride: OrbitNotificationSoundKind? = nil,
        forceEvenIfVisible: Bool = false
    ) -> OrbitNotificationDispatchDecision {
        let resolvedSound = soundOverride ?? trigger.defaultSoundKind

        if !forceEvenIfVisible && !preferences.isTriggerEnabled(trigger) {
            return OrbitNotificationDispatchDecision(
                shouldDeliver: false,
                shouldPlaySound: false,
                soundKind: resolvedSound,
                suppressionReason: .triggerDisabled
            )
        }

        let inQuietHours = preferences.quietHours.isQuiet(atHour: currentHour)

        if !forceEvenIfVisible {
            if isAppVisibleAndFocused {
                return OrbitNotificationDispatchDecision(
                    shouldDeliver: false,
                    shouldPlaySound: false,
                    soundKind: resolvedSound,
                    suppressionReason: .appForegroundFocused
                )
            }
            if inQuietHours {
                return OrbitNotificationDispatchDecision(
                    shouldDeliver: false,
                    shouldPlaySound: false,
                    soundKind: resolvedSound,
                    suppressionReason: .quietHours
                )
            }
        }

        let shouldPlaySound = preferences.soundEnabled && (forceEvenIfVisible || !inQuietHours)
        return OrbitNotificationDispatchDecision(
            shouldDeliver: true,
            shouldPlaySound: shouldPlaySound,
            soundKind: resolvedSound,
            suppressionReason: nil
        )
    }
}
