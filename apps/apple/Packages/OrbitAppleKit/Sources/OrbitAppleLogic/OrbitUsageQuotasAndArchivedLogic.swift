import Foundation

// MARK: - Usage & Quotas Projection Logic (Multi-Account Deterministic Ordering)

public enum OrbitQuotaProbeStatusKind: String, Equatable, Hashable, Sendable {
    case ready
    case unauthenticated
    case unsupportedAuth = "unsupported_auth"
    case error
}

public enum OrbitQuotaErrorCategory: String, Equatable, Hashable, Sendable {
    case authExpired = "auth_expired"
    case rateLimited = "rate_limited"
    case timeout
    case busy
    case unavailable
    case generic
}

public enum OrbitQuotaWindowKind: String, Equatable, Hashable, Sendable {
    case fiveHour = "five_hour"
    case weekly
    case weeklyOpus = "weekly_opus"
    case rateLimit = "rate_limit"
    case custom
}

public enum OrbitUsageBreakdownKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case provider
    case model
    case project
}

public struct OrbitQuotaWindowInput: Equatable, Hashable, Sendable {
    public let label: String
    public let usedPercent: Double
    public let resetsAtRfc3339: String?
    public let unknown: Bool

    public init(label: String, usedPercent: Double, resetsAtRfc3339: String?, unknown: Bool) {
        self.label = label
        self.usedPercent = usedPercent
        self.resetsAtRfc3339 = resetsAtRfc3339
        self.unknown = unknown
    }
}

public struct OrbitQuotaSnapshotInput: Equatable, Hashable, Sendable {
    public let providerSlug: String
    public let providerLabel: String
    public let status: OrbitQuotaProbeStatusKind?
    public let accountSlotId: String?
    public let accountLabel: String?
    public let windows: [OrbitQuotaWindowInput]
    public let creditsRemaining: Double?
    public let error: String?

    public init(
        providerSlug: String,
        providerLabel: String,
        status: OrbitQuotaProbeStatusKind?,
        accountSlotId: String?,
        accountLabel: String?,
        windows: [OrbitQuotaWindowInput],
        creditsRemaining: Double?,
        error: String?
    ) {
        self.providerSlug = providerSlug
        self.providerLabel = providerLabel
        self.status = status
        self.accountSlotId = accountSlotId
        self.accountLabel = accountLabel
        self.windows = windows
        self.creditsRemaining = creditsRemaining
        self.error = error
    }
}

public struct OrbitQuotaForecastInput: Equatable, Hashable, Sendable {
    public let providerSlug: String
    public let accountSlotId: String?
    public let windowLabel: String
    public let burnRatePctPerHour: Double
    public let estimatedDepletionSecs: UInt64?
    public let likelyToExhaustBeforeReset: Bool

    public init(
        providerSlug: String,
        accountSlotId: String?,
        windowLabel: String,
        burnRatePctPerHour: Double,
        estimatedDepletionSecs: UInt64?,
        likelyToExhaustBeforeReset: Bool
    ) {
        self.providerSlug = providerSlug
        self.accountSlotId = accountSlotId
        self.windowLabel = windowLabel
        self.burnRatePctPerHour = burnRatePctPerHour
        self.estimatedDepletionSecs = estimatedDepletionSecs
        self.likelyToExhaustBeforeReset = likelyToExhaustBeforeReset
    }
}

public struct OrbitUsageModelInput: Equatable, Hashable, Sendable {
    public let providerSlug: String
    public let model: String
    public let totalTokens: UInt64
    public let costUsd: Double
    public let turns: UInt32

    public init(providerSlug: String, model: String, totalTokens: UInt64, costUsd: Double, turns: UInt32) {
        self.providerSlug = providerSlug
        self.model = model
        self.totalTokens = totalTokens
        self.costUsd = costUsd
        self.turns = turns
    }
}

public struct OrbitUsageProjectInput: Equatable, Hashable, Sendable {
    public let workspaceCwd: String
    public let totalTokens: UInt64
    public let costUsd: Double
    public let turns: UInt32

    public init(workspaceCwd: String, totalTokens: UInt64, costUsd: Double, turns: UInt32) {
        self.workspaceCwd = workspaceCwd
        self.totalTokens = totalTokens
        self.costUsd = costUsd
        self.turns = turns
    }
}

public struct OrbitUsageDailyInput: Equatable, Hashable, Sendable {
    public let costUsd: Double
    public let turns: UInt32

    public init(costUsd: Double, turns: UInt32) {
        self.costUsd = costUsd
        self.turns = turns
    }
}

public struct OrbitQuotaWindowProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let rawLabel: String
    public let kind: OrbitQuotaWindowKind
    public let fallbackLabel: String
    public let resetsAtRfc3339: String?
    public let paceDurationText: String?
    public let paceLikelyExhaust: Bool
    public let isUnknown: Bool
    public let remainingPercent: Double
    public let remainingPercentRounded: Int
}

public struct OrbitQuotaWindowGroupProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let groupHeading: String?
    public let windows: [OrbitQuotaWindowProjection]
}

public struct OrbitProviderQuotaProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let providerSlug: String
    public let providerLabel: String
    public let normalizedSlotId: String
    public let showSlotBadge: Bool
    public let isDefaultSlot: Bool
    public let slotBadgeText: String
    public let accountLabel: String?
    public let creditsText: String?
    public let windowGroups: [OrbitQuotaWindowGroupProjection]
}

public struct OrbitQuotaErrorProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let providerSlug: String
    public let providerLabel: String
    public let normalizedSlotId: String
    public let showSlotBadge: Bool
    public let isDefaultSlot: Bool
    public let slotBadgeText: String
    public let accountLabel: String?
    public let errorCategory: OrbitQuotaErrorCategory
}

public struct OrbitPartitionedQuotasProjection: Equatable, Hashable, Sendable {
    public let active: [OrbitProviderQuotaProjection]
    public let errors: [OrbitQuotaErrorProjection]
    public let inactiveCount: Int
}

public struct OrbitSpendOverviewProjection: Equatable, Hashable, Sendable {
    public let totalCostText: String
    public let perActiveDayText: String?
    public let cacheSavingsText: String?
    public let totalTokensCompact: String
    public let totalTurns: UInt32
    public let hasActivity: Bool
}

public struct OrbitUsageBreakdownRowProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let providerSlug: String?
    public let valueText: String
    public let compactTokens: String
    public let turns: UInt32
    public let shareText: String
    public let barFraction: Double
}

public enum OrbitUsageQuotasLogic {
    public static func formatProviderLabel(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude_code", "claude": return "Claude Code"
        case "codex": return "Codex"
        case "antigravity", "agy": return "Antigravity"
        case "gemini_cli", "gemini": return "Gemini CLI"
        case "open_code", "opencode": return "OpenCode"
        case "cursor_agent", "cursor": return "Cursor Agent"
        case "copilot": return "Copilot"
        case "goose": return "Goose"
        case "pi": return "Pi"
        case "kimi": return "Kimi"
        case "cline": return "Cline"
        case "mistral_vibe": return "Mistral Vibe"
        case "augment": return "Augment"
        case "dsh", "deepseek": return "DSH"
        case "acp": return "ACP"
        default:
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Provider" : trimmed
        }
    }

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let usdFormatterLock = NSLock()
    private static let usdDecimalFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.decimalSeparator = "."
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    public static func formatUsd(_ amount: Double) -> String {
        guard amount.isFinite, amount > 0 else { return "$0.00" }
        if amount < 0.01 {
            return String(format: "$%.4f", locale: posixLocale, amount)
        }
        usdFormatterLock.lock()
        let formatted = usdDecimalFormatter.string(from: NSNumber(value: amount))
        usdFormatterLock.unlock()
        if let formatted {
            return "$\(formatted)"
        }
        return String(format: "$%.2f", locale: posixLocale, amount)
    }

    public static func formatTokenCompact(_ count: UInt64) -> String {
        if count >= 999_950_000 {
            return String(format: "%.2fB", locale: posixLocale, Double(count) / 1_000_000_000.0)
        }
        if count >= 999_950 {
            return String(format: "%.1fM", locale: posixLocale, Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", locale: posixLocale, Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    public static func formatCompactDuration(secs: UInt64) -> String {
        if secs == 0 { return "<1m" }
        let mins = max(1, Int((Double(secs) / 60.0).rounded()))
        if mins < 60 { return "\(mins)m" }
        let hours = mins / 60
        let remMins = mins % 60
        if hours < 24 {
            return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
    }

    public static func normalizeSlotId(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "default" {
            return ""
        }
        return trimmed
    }

    public static func providerRank(_ slug: String) -> Int {
        switch slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "antigravity", "agy": return 0
        case "codex": return 1
        case "claude_code", "claude": return 2
        case "pi": return 3
        default: return 4
        }
    }

    private static func slotSortTuple(_ normalizedSlotId: String) -> (Int, UInt64, String) {
        if normalizedSlotId.isEmpty {
            return (0, 0, "")
        }
        if normalizedSlotId.hasPrefix("slot_"),
           let num = UInt64(normalizedSlotId.dropFirst(5)) {
            return (1, num, normalizedSlotId)
        }
        return (2, 0, normalizedSlotId)
    }

    private static func compareCanonical(_ lhs: OrbitQuotaSnapshotInput, _ rhs: OrbitQuotaSnapshotInput) -> Bool {
        let lr = providerRank(lhs.providerSlug)
        let rr = providerRank(rhs.providerSlug)
        if lr != rr { return lr < rr }
        let lp = lhs.providerSlug.lowercased()
        let rp = rhs.providerSlug.lowercased()
        if lp != rp { return lp < rp }
        let ls = slotSortTuple(normalizeSlotId(lhs.accountSlotId))
        let rs = slotSortTuple(normalizeSlotId(rhs.accountSlotId))
        if ls.0 != rs.0 { return ls.0 < rs.0 }
        if ls.1 != rs.1 { return ls.1 < rs.1 }
        if ls.2 != rs.2 { return ls.2 < rs.2 }
        let ll = (lhs.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rl = (rhs.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ll < rl
    }

    public static func resolveStatus(_ q: OrbitQuotaSnapshotInput) -> OrbitQuotaProbeStatusKind {
        if let explicit = q.status {
            return explicit
        }
        let trimmedErr = (q.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedErr.isEmpty && (!q.windows.isEmpty || q.creditsRemaining != nil) {
            return .ready
        }
        if !trimmedErr.isEmpty {
            let lower = trimmedErr.lowercased()
            if lower.contains("api key") || lower.contains("no subscription") || lower.contains("adc") {
                return .unsupportedAuth
            }
            if lower.contains("not found")
                || lower.contains("not signed in")
                || lower.contains("not logged in")
                || lower.contains("unauthenticated")
                || lower.contains("missing")
                || lower.contains("no stored token")
                || lower.contains("please sign in")
            {
                return .unauthenticated
            }
            return .error
        }
        return .ready
    }

    public static func resolveErrorCategory(_ rawError: String?) -> OrbitQuotaErrorCategory {
        let lower = (rawError ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("401")
            || lower.contains("403")
            || lower.contains("unauthorized")
            || lower.contains("invalid_grant")
            || lower.contains("revoked")
            || lower.contains("expired")
        {
            return .authExpired
        }
        if lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests") {
            return .rateLimited
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return .timeout
        }
        if lower.contains("already in progress") {
            return .busy
        }
        if lower.contains("http 5")
            || lower.contains("network")
            || lower.contains("dns")
            || lower.contains("connect")
            || lower.contains("error sending request")
            || lower.contains("failed to send")
        {
            return .unavailable
        }
        return .generic
    }

    private static func isRedundantPrefix(provider: String, prefixLower: String) -> Bool {
        switch provider.lowercased() {
        case "codex":
            return prefixLower == "codex"
        case "claude_code", "claude":
            return prefixLower == "claude" || prefixLower == "claude code" || prefixLower == "claude_code"
        case "antigravity", "agy":
            return prefixLower == "antigravity" || prefixLower == "agy"
        case "gemini_cli":
            return prefixLower == "gemini cli" || prefixLower == "gemini_cli"
        default:
            return false
        }
    }

    private static func stripSuffixInsensitive(_ text: String, _ suffix: String) -> String {
        guard text.count >= suffix.count else { return text }
        if text.lowercased().hasSuffix(suffix) {
            return String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func classifyWindowKind(_ cleanedLower: String) -> OrbitQuotaWindowKind {
        switch cleanedLower {
        case "five hour", "five-hour", "5-hour", "5 hour", "5h", "5-h", "five hour limit", "5-hour limit":
            return .fiveHour
        case "weekly", "7-day", "7 day", "7d", "seven day", "weekly limit":
            return .weekly
        case "weekly opus", "7-day opus", "seven day opus", "opus weekly", "opus weekly limit":
            return .weeklyOpus
        case "rate", "rate limit":
            return .rateLimit
        default:
            return .custom
        }
    }

    private static func windowKindRank(_ kind: OrbitQuotaWindowKind) -> Int {
        switch kind {
        case .fiveHour: return 0
        case .weekly: return 1
        case .weeklyOpus: return 2
        case .rateLimit: return 3
        case .custom: return 4
        }
    }

    private static func groupHeadingRank(_ heading: String?) -> Int {
        switch heading {
        case "Gemini Models": return 0
        case "Claude & GPT Models": return 1
        default: return 100
        }
    }

    private struct ParsedWindow {
        let rawLabel: String
        let groupHeading: String?
        let kind: OrbitQuotaWindowKind
        let fallbackLabel: String
        let originalIdx: Int
        let window: OrbitQuotaWindowInput
    }

    private static func parseWindow(provider: String, window: OrbitQuotaWindowInput, idx: Int) -> ParsedWindow {
        let trimmed = window.label.trimmingCharacters(in: .whitespacesAndNewlines)
        var rawPrefix: String? = nil
        var rawRest = trimmed
        if let sepRange = trimmed.range(of: "·") {
            let left = trimmed[..<sepRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let right = trimmed[sepRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty && !right.isEmpty {
                rawPrefix = left
                rawRest = right
            }
        }
        var groupHeading: String? = nil
        if let prefix = rawPrefix {
            let lower = prefix.lowercased()
            if !isRedundantPrefix(provider: provider, prefixLower: lower) {
                groupHeading = lower == "claude and gpt models" ? "Claude & GPT Models" : prefix
            }
        }
        var cleaned = stripSuffixInsensitive(rawRest, " limit remaining")
        cleaned = stripSuffixInsensitive(cleaned, " remaining")
        let withoutWindow = stripSuffixInsensitive(cleaned, " window")
        if !withoutWindow.isEmpty {
            cleaned = withoutWindow
        }
        let kind = classifyWindowKind(cleaned.lowercased())
        let fallback = !cleaned.isEmpty ? cleaned : (!rawRest.isEmpty ? rawRest : window.label)
        return ParsedWindow(
            rawLabel: window.label,
            groupHeading: groupHeading,
            kind: kind,
            fallbackLabel: fallback,
            originalIdx: idx,
            window: window
        )
    }

    public static func projectQuotas(
        _ rawQuotas: [OrbitQuotaSnapshotInput],
        forecasts: [OrbitQuotaForecastInput]
    ) -> OrbitPartitionedQuotasProjection {
        var deduped: [OrbitQuotaSnapshotInput] = []
        var indexByKey: [String: Int] = [:]
        for q in rawQuotas {
            let normSlot = normalizeSlotId(q.accountSlotId)
            let key = "\(q.providerSlug.lowercased())::\(normSlot)"
            if let existingIdx = indexByKey[key] {
                deduped[existingIdx] = q
            } else {
                indexByKey[key] = deduped.count
                deduped.append(q)
            }
        }

        var activeRaw: [OrbitQuotaSnapshotInput] = []
        var errorRaw: [OrbitQuotaSnapshotInput] = []
        var inactiveCount = 0

        for q in deduped {
            switch resolveStatus(q) {
            case .ready:
                if !q.windows.isEmpty || q.creditsRemaining != nil {
                    activeRaw.append(q)
                } else {
                    inactiveCount += 1
                }
            case .error:
                errorRaw.append(q)
            case .unauthenticated, .unsupportedAuth:
                inactiveCount += 1
            }
        }

        activeRaw.sort(by: compareCanonical)
        errorRaw.sort(by: compareCanonical)

        var visibleCountByProvider: [String: Int] = [:]
        for q in activeRaw {
            let p = q.providerSlug.lowercased()
            visibleCountByProvider[p, default: 0] += 1
        }
        for q in errorRaw {
            let p = q.providerSlug.lowercased()
            visibleCountByProvider[p, default: 0] += 1
        }

        var exactForecastMap: [String: OrbitQuotaForecastInput] = [:]
        var wildcardForecastMap: [String: OrbitQuotaForecastInput] = [:]
        for fc in forecasts {
            let normSlot = normalizeSlotId(fc.accountSlotId)
            let p = OrbitAgentLogic.normalizedProviderId(fc.providerSlug)
            exactForecastMap["\(p)::\(normSlot)::\(fc.windowLabel)"] = fc
            let wildcardKey = "\(p)::\(fc.windowLabel)"
            if wildcardForecastMap[wildcardKey] == nil {
                wildcardForecastMap[wildcardKey] = fc
            }
        }

        let active: [OrbitProviderQuotaProjection] = activeRaw.map { q in
            let normSlot = normalizeSlotId(q.accountSlotId)
            let slotKey = normSlot.isEmpty ? "default" : normSlot
            let pKey = q.providerSlug.lowercased()
            let canonicalPKey = OrbitAgentLogic.normalizedProviderId(q.providerSlug)
            let multiAccount = (visibleCountByProvider[pKey] ?? 0) >= 2
            let acctLabel = q.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let creditsText: String? = q.creditsRemaining.flatMap { c in
                c.isFinite ? formatUsd(c) : nil
            }

            var groupedOrder: [String?] = []
            var groupedItems: [String: [ParsedWindow]] = [:]
            for (idx, w) in q.windows.enumerated() {
                let parsed = parseWindow(provider: pKey, window: w, idx: idx)
                let mapKey = parsed.groupHeading ?? "__default__"
                if groupedItems[mapKey] == nil {
                    groupedOrder.append(parsed.groupHeading)
                }
                groupedItems[mapKey, default: []].append(parsed)
            }

            let sortedGroups = groupedOrder.enumerated().sorted { lhs, rhs in
                let lr = groupHeadingRank(lhs.element)
                let rr = groupHeadingRank(rhs.element)
                if lr != rr { return lr < rr }
                return lhs.offset < rhs.offset
            }.map { $0.element }

            let windowGroups: [OrbitQuotaWindowGroupProjection] = sortedGroups.map { heading in
                let mapKey = heading ?? "__default__"
                let sortedWindows = (groupedItems[mapKey] ?? []).sorted { lhs, rhs in
                    let lr = windowKindRank(lhs.kind)
                    let rr = windowKindRank(rhs.kind)
                    if lr != rr { return lr < rr }
                    return lhs.originalIdx < rhs.originalIdx
                }
                let projectedWins: [OrbitQuotaWindowProjection] = sortedWindows.enumerated().map { wIdx, parsed in
                    let w = parsed.window
                    let isUnknown = w.unknown || !w.usedPercent.isFinite
                    let remaining = isUnknown ? 0.0 : min(100.0, max(0.0, 100.0 - w.usedPercent))
                    let rounded = Int(remaining.rounded())
                    // When multiple accounts exist for the same provider, strictly require an exact
                    // slot forecast match so one slot's depletion never bleeds onto sibling slots.
                    let fc = exactForecastMap["\(canonicalPKey)::\(normSlot)::\(parsed.rawLabel)"]
                        ?? (multiAccount ? nil : wildcardForecastMap["\(canonicalPKey)::\(parsed.rawLabel)"])
                    let hasPace = !isUnknown
                        && fc != nil
                        && fc?.estimatedDepletionSecs != nil
                        && (fc?.burnRatePctPerHour ?? 0.0) > 0.01
                    let paceDuration = hasPace ? fc?.estimatedDepletionSecs.map { formatCompactDuration(secs: $0) } : nil
                    return OrbitQuotaWindowProjection(
                        id: "qw::\(pKey)::\(slotKey)::\(parsed.rawLabel)::\(wIdx)",
                        rawLabel: parsed.rawLabel,
                        kind: parsed.kind,
                        fallbackLabel: parsed.fallbackLabel,
                        resetsAtRfc3339: w.resetsAtRfc3339,
                        paceDurationText: paceDuration,
                        paceLikelyExhaust: hasPace && (fc?.likelyToExhaustBeforeReset ?? false),
                        isUnknown: isUnknown,
                        remainingPercent: remaining,
                        remainingPercentRounded: rounded
                    )
                }
                return OrbitQuotaWindowGroupProjection(
                    id: "qg::\(pKey)::\(slotKey)::\(mapKey)",
                    groupHeading: heading,
                    windows: projectedWins
                )
            }

            return OrbitProviderQuotaProjection(
                id: "pq::\(pKey)::\(slotKey)",
                providerSlug: q.providerSlug,
                providerLabel: q.providerLabel.isEmpty ? formatProviderLabel(q.providerSlug) : q.providerLabel,
                normalizedSlotId: normSlot,
                showSlotBadge: multiAccount,
                isDefaultSlot: normSlot.isEmpty,
                slotBadgeText: normSlot,
                accountLabel: acctLabel?.isEmpty == false ? acctLabel : nil,
                creditsText: creditsText,
                windowGroups: windowGroups
            )
        }

        let errors: [OrbitQuotaErrorProjection] = errorRaw.map { q in
            let normSlot = normalizeSlotId(q.accountSlotId)
            let slotKey = normSlot.isEmpty ? "default" : normSlot
            let pKey = q.providerSlug.lowercased()
            let multiAccount = (visibleCountByProvider[pKey] ?? 0) >= 2
            let acctLabel = q.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            return OrbitQuotaErrorProjection(
                id: "pe::\(pKey)::\(slotKey)",
                providerSlug: q.providerSlug,
                providerLabel: q.providerLabel.isEmpty ? formatProviderLabel(q.providerSlug) : q.providerLabel,
                normalizedSlotId: normSlot,
                showSlotBadge: multiAccount,
                isDefaultSlot: normSlot.isEmpty,
                slotBadgeText: normSlot,
                accountLabel: acctLabel?.isEmpty == false ? acctLabel : nil,
                errorCategory: resolveErrorCategory(q.error)
            )
        }

        return OrbitPartitionedQuotasProjection(
            active: active,
            errors: errors,
            inactiveCount: inactiveCount
        )
    }

    public static func buildSpendOverview(
        totalCostUsd: Double,
        totalCacheSavingsUsd: Double,
        totalTokens: UInt64,
        totalTurns: UInt32,
        daily: [OrbitUsageDailyInput],
        selectedDays: UInt32,
        hasBreakdownItems: Bool
    ) -> OrbitSpendOverviewProjection {
        let activeDays = daily.filter { $0.turns > 0 || $0.costUsd > 0 }.count
        let divisor = max(1, activeDays > 0 ? activeDays : Int(selectedDays))
        let hasPositiveCost = totalCostUsd.isFinite && totalCostUsd > 0
        let hasCacheSavings = totalCacheSavingsUsd.isFinite && totalCacheSavingsUsd >= 0.01
        return OrbitSpendOverviewProjection(
            totalCostText: formatUsd(totalCostUsd),
            perActiveDayText: hasPositiveCost ? formatUsd(totalCostUsd / Double(divisor)) : nil,
            cacheSavingsText: hasCacheSavings ? formatUsd(totalCacheSavingsUsd) : nil,
            totalTokensCompact: formatTokenCompact(totalTokens),
            totalTurns: totalTurns,
            hasActivity: hasPositiveCost || totalTokens > 0 || totalTurns > 0 || hasBreakdownItems
        )
    }

    public static func buildBreakdownRows(
        models: [OrbitUsageModelInput],
        projects: [OrbitUsageProjectInput],
        view: OrbitUsageBreakdownKind
    ) -> [OrbitUsageBreakdownRowProjection] {
        struct Acc {
            let id: String
            let label: String
            let providerSlug: String?
            var cost: Double
            var tokens: UInt64
            var turns: UInt32
        }

        func sanitizedCost(_ raw: Double) -> Double {
            raw.isFinite ? max(0.0, raw) : 0.0
        }

        var rows: [Acc] = []
        switch view {
        case .project:
            var idxByProj: [String: Int] = [:]
            for p in projects {
                let normPath = OrbitPathLogic.normalizePath(p.workspaceCwd)
                let dedupeKey = normPath.isEmpty ? p.workspaceCwd : normPath
                let safeCost = sanitizedCost(p.costUsd)
                if let idx = idxByProj[dedupeKey] {
                    rows[idx].cost += safeCost
                    rows[idx].tokens = rows[idx].tokens &+ p.totalTokens
                    rows[idx].turns = rows[idx].turns &+ p.turns
                } else {
                    let base = OrbitPathLogic.basename(p.workspaceCwd)
                    let name = base.isEmpty ? p.workspaceCwd : base
                    idxByProj[dedupeKey] = rows.count
                    rows.append(
                        Acc(
                            id: "proj::\(dedupeKey)",
                            label: name,
                            providerSlug: nil,
                            cost: safeCost,
                            tokens: p.totalTokens,
                            turns: p.turns
                        )
                    )
                }
            }
        case .model:
            var idxByModel: [String: Int] = [:]
            for m in models {
                let normProv = OrbitAgentLogic.normalizedProviderId(m.providerSlug)
                let dedupeKey = "\(normProv)::\(m.model)"
                let safeCost = sanitizedCost(m.costUsd)
                if let idx = idxByModel[dedupeKey] {
                    rows[idx].cost += safeCost
                    rows[idx].tokens = rows[idx].tokens &+ m.totalTokens
                    rows[idx].turns = rows[idx].turns &+ m.turns
                } else {
                    idxByModel[dedupeKey] = rows.count
                    rows.append(
                        Acc(
                            id: "model::\(normProv)::\(m.model)",
                            label: m.model,
                            providerSlug: m.providerSlug,
                            cost: safeCost,
                            tokens: m.totalTokens,
                            turns: m.turns
                        )
                    )
                }
            }
        case .provider:
            var idxByProv: [String: Int] = [:]
            for m in models {
                let key = OrbitAgentLogic.normalizedProviderId(m.providerSlug)
                let safeCost = sanitizedCost(m.costUsd)
                if let idx = idxByProv[key] {
                    rows[idx].cost += safeCost
                    rows[idx].tokens = rows[idx].tokens &+ m.totalTokens
                    rows[idx].turns = rows[idx].turns &+ m.turns
                } else {
                    idxByProv[key] = rows.count
                    rows.append(
                        Acc(
                            id: "prov::\(key)",
                            label: formatProviderLabel(m.providerSlug),
                            providerSlug: m.providerSlug,
                            cost: safeCost,
                            tokens: m.totalTokens,
                            turns: m.turns
                        )
                    )
                }
            }
        }

        let costSum = rows.reduce(0.0) { $0 + $1.cost }
        let tokenSum = rows.reduce(0.0) { $0 + Double($1.tokens) }
        let useCost = costSum > 0
        rows.sort { lhs, rhs in
            let lm = useCost ? lhs.cost : Double(lhs.tokens)
            let rm = useCost ? rhs.cost : Double(rhs.tokens)
            if lm != rm { return lm > rm }
            return lhs.label < rhs.label
        }

        let totalMetric = useCost ? costSum : tokenSum
        let peakMetric = rows.first.map { useCost ? $0.cost : Double($0.tokens) } ?? 0.0

        return rows.map { row in
            let rowMetric = useCost ? row.cost : Double(row.tokens)
            let ratio = totalMetric > 0 ? rowMetric / totalMetric : 0.0
            let shareText: String = {
                if !ratio.isFinite || ratio <= 0 { return "0%" }
                if ratio * 100.0 < 1.0 { return "<1%" }
                return "\(Int((ratio * 100.0).rounded()))%"
            }()
            let barFraction = peakMetric > 0 ? min(1.0, max(0.0, rowMetric / peakMetric)) : 0.0
            return OrbitUsageBreakdownRowProjection(
                id: row.id,
                label: row.label,
                providerSlug: row.providerSlug,
                valueText: useCost ? formatUsd(row.cost) : formatTokenCompact(row.tokens),
                compactTokens: formatTokenCompact(row.tokens),
                turns: row.turns,
                shareText: shareText,
                barFraction: barFraction
            )
        }
    }
}

// MARK: - Archived Sessions Time Bucketing & Scoped Filtering Logic

public enum OrbitArchivedTimeBucket: String, CaseIterable, Equatable, Hashable, Sendable {
    case today
    case thisWeek = "this_week"
    case earlier
}

public struct OrbitArchivedSessionInput: Equatable, Sendable {
    public let id: String
    public let hostId: String
    public let hostCompactLabel: String
    public let hostDisplayName: String
    public let hostname: String
    public let agentId: String
    public let title: String
    public let cwd: String
    public let handle: String?
    public let model: String?
    public let providerLabel: String
    public let timestampRfc3339: String

    public init(
        id: String,
        hostId: String,
        hostCompactLabel: String,
        hostDisplayName: String,
        hostname: String,
        agentId: String,
        title: String,
        cwd: String,
        handle: String? = nil,
        model: String? = nil,
        providerLabel: String,
        timestampRfc3339: String
    ) {
        self.id = id
        self.hostId = hostId
        self.hostCompactLabel = hostCompactLabel
        self.hostDisplayName = hostDisplayName
        self.hostname = hostname
        self.agentId = agentId
        self.title = title
        self.cwd = cwd
        self.handle = handle
        self.model = model
        self.providerLabel = providerLabel
        self.timestampRfc3339 = timestampRfc3339
    }
}

public struct OrbitArchivedBucketSection: Equatable, Identifiable, Sendable {
    public let bucket: OrbitArchivedTimeBucket
    public let ids: [String]
    public var id: String { bucket.rawValue }

    public init(bucket: OrbitArchivedTimeBucket, ids: [String]) {
        self.bucket = bucket
        self.ids = ids
    }
}

public struct OrbitArchivedSessionsProjection: Equatable, Sendable {
    public let totalCount: Int
    public let filteredCount: Int
    public let effectiveHostFilterId: String
    public let effectiveProjectFilter: String
    public let projectOptions: [String]
    public let filteredIds: [String]
    public let sections: [OrbitArchivedBucketSection]
}

public enum OrbitArchivedSessionsLogic {
    /// Classifies an epoch timestamp into Today / This Week (last 7 calendar days) / Earlier,
    /// matching Desktop `archived-section.tsx` and HarmonyOS `OrbitArchivedSessionsModel.ets`.
    public static func classifyTimeBucket(
        epochSeconds: TimeInterval?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> OrbitArchivedTimeBucket {
        guard let epochSeconds, epochSeconds.isFinite, epochSeconds > 0 else {
            return .earlier
        }
        let todayStart = calendar.startOfDay(for: now)
        let targetDate = Date(timeIntervalSince1970: epochSeconds)
        if targetDate >= todayStart {
            return .today
        }
        if let weekStart = calendar.date(byAdding: .day, value: -6, to: todayStart),
           targetDate >= weekStart {
            return .thisWeek
        }
        return .earlier
    }

    public static func project(
        items: [OrbitArchivedSessionInput],
        query: String,
        hostFilterId: String,
        projectFilter: String,
        validHostIds: Set<String>? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> OrbitArchivedSessionsProjection {
        let trimmedHost = hostFilterId.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost: String = {
            guard !trimmedHost.isEmpty else { return "" }
            if let validHostIds, !validHostIds.contains(trimmedHost) {
                return ""
            }
            return trimmedHost
        }()
        let trimmedProject = projectFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var projectSet: Set<String> = []
        var scoped: [(item: OrbitArchivedSessionInput, folder: String)] = []
        scoped.reserveCapacity(items.count)

        for item in items {
            if !effectiveHost.isEmpty && item.hostId != effectiveHost {
                continue
            }
            let folder = OrbitPathLogic.basename(item.cwd).trimmingCharacters(in: .whitespacesAndNewlines)
            if !folder.isEmpty {
                projectSet.insert(folder)
            }
            scoped.append((item, folder))
        }

        let projectOptions = projectSet.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let effectiveProject = (!trimmedProject.isEmpty && projectSet.contains(trimmedProject))
            ? trimmedProject
            : ""

        var filteredIds: [String] = []
        var todayIds: [String] = []
        var weekIds: [String] = []
        var earlierIds: [String] = []

        for entry in scoped {
            if !effectiveProject.isEmpty && entry.folder != effectiveProject {
                continue
            }
            let item = entry.item
            if !needle.isEmpty {
                let matched = item.title.lowercased().contains(needle)
                    || item.cwd.lowercased().contains(needle)
                    || entry.folder.lowercased().contains(needle)
                    || (item.handle?.lowercased().contains(needle) ?? false)
                    || (item.model?.lowercased().contains(needle) ?? false)
                    || item.providerLabel.lowercased().contains(needle)
                    || item.hostCompactLabel.lowercased().contains(needle)
                    || item.hostDisplayName.lowercased().contains(needle)
                    || item.hostname.lowercased().contains(needle)
                if !matched {
                    continue
                }
            }

            filteredIds.append(item.id)
            let epoch = OrbitDateLogic.parseRfc3339EpochSeconds(item.timestampRfc3339)
            switch classifyTimeBucket(epochSeconds: epoch, now: now, calendar: calendar) {
            case .today:
                todayIds.append(item.id)
            case .thisWeek:
                weekIds.append(item.id)
            case .earlier:
                earlierIds.append(item.id)
            }
        }

        var sections: [OrbitArchivedBucketSection] = []
        if !todayIds.isEmpty {
            sections.append(OrbitArchivedBucketSection(bucket: .today, ids: todayIds))
        }
        if !weekIds.isEmpty {
            sections.append(OrbitArchivedBucketSection(bucket: .thisWeek, ids: weekIds))
        }
        if !earlierIds.isEmpty {
            sections.append(OrbitArchivedBucketSection(bucket: .earlier, ids: earlierIds))
        }

        return OrbitArchivedSessionsProjection(
            totalCount: items.count,
            filteredCount: filteredIds.count,
            effectiveHostFilterId: effectiveHost,
            effectiveProjectFilter: effectiveProject,
            projectOptions: projectOptions,
            filteredIds: filteredIds,
            sections: sections
        )
    }
}
