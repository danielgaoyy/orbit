import Foundation

// MARK: - Hermes Account Models (`apps/desktop/src/components/accounts/hermes-models.ts`)

public struct OrbitHermesLoginMethod: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let shortName: String
    public let isApiKey: Bool
    public let acceptsCodeInput: Bool
    public let requiresPlugin: String?
    public let isCustom: Bool

    public init(
        id: String,
        name: String,
        shortName: String,
        isApiKey: Bool,
        acceptsCodeInput: Bool = false,
        requiresPlugin: String? = nil,
        isCustom: Bool = false
    ) {
        self.id = id
        self.name = name
        self.shortName = shortName
        self.isApiKey = isApiKey
        self.acceptsCodeInput = acceptsCodeInput
        self.requiresPlugin = requiresPlugin
        self.isCustom = isCustom
    }
}

public struct OrbitHermesLoginMethodInput: Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let isolationKind: String
    public let acceptsCodeInput: Bool
    public let requiresPlugin: String?
    public let isCustom: Bool

    public init(
        id: String,
        label: String,
        isolationKind: String,
        acceptsCodeInput: Bool = false,
        requiresPlugin: String? = nil,
        isCustom: Bool = false
    ) {
        self.id = id
        self.label = label
        self.isolationKind = isolationKind
        self.acceptsCodeInput = acceptsCodeInput
        self.requiresPlugin = requiresPlugin
        self.isCustom = isCustom
    }
}

public struct OrbitHermesModelDisplay: Equatable, Hashable, Sendable {
    public let name: String
    public let source: String
    public let sourceLabel: String
    public let shortSource: String

    public init(name: String, source: String, sourceLabel: String, shortSource: String) {
        self.name = name
        self.source = source
        self.sourceLabel = sourceLabel
        self.shortSource = shortSource
    }
}

public struct OrbitHermesAccountSlotRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { slotId }
    public let provider: String
    public let slotId: String
    public let label: String
    public let isDefault: Bool
    public let isolationKind: String
    public let createdAtMs: Int64

    public init(
        provider: String,
        slotId: String,
        label: String,
        isDefault: Bool = false,
        isolationKind: String = "oauth",
        createdAtMs: Int64 = 0
    ) {
        self.provider = provider
        self.slotId = slotId
        self.label = label
        self.isDefault = isDefault
        self.isolationKind = isolationKind
        self.createdAtMs = createdAtMs
    }
}

public struct OrbitHermesCredentialGroup: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { pool }
    public let pool: String
    public let label: String
    public let shortLabel: String
    public let loginMethod: OrbitHermesLoginMethod?
    public let credentials: [OrbitHermesAccountSlotRecord]

    public init(
        pool: String,
        label: String,
        shortLabel: String,
        loginMethod: OrbitHermesLoginMethod?,
        credentials: [OrbitHermesAccountSlotRecord]
    ) {
        self.pool = pool
        self.label = label
        self.shortLabel = shortLabel
        self.loginMethod = loginMethod
        self.credentials = credentials
    }
}

public enum OrbitHermesAccountModels {
    private static let sourceRegex = try? NSRegularExpression(pattern: #"^(custom:[^:]+|[^:]+):.+"#)
    private static let parenSuffixRegex = try? NSRegularExpression(pattern: #"\s*\([^)]+\)$"#)
    private static let labelNoiseSuffixRegex = try? NSRegularExpression(
        pattern: #"\s+(?:Subscription|API\s*key|API|plan|Portal|Research)$"#,
        options: [.caseInsensitive]
    )

    public static let fallbackLoginMethods: [OrbitHermesLoginMethod] = [
        OrbitHermesLoginMethod(id: "openai-codex", name: "ChatGPT · Codex", shortName: "Codex", isApiKey: false),
        OrbitHermesLoginMethod(id: "nous", name: "Nous Portal", shortName: "Nous", isApiKey: false),
        OrbitHermesLoginMethod(id: "google-ai-ultra", name: "Google AI Ultra", shortName: "Gemini", isApiKey: false, acceptsCodeInput: true, requiresPlugin: "google"),
        OrbitHermesLoginMethod(id: "openrouter", name: "OpenRouter", shortName: "OpenRouter", isApiKey: true, acceptsCodeInput: true),
        OrbitHermesLoginMethod(id: "openai-api", name: "OpenAI", shortName: "OpenAI", isApiKey: true, acceptsCodeInput: true),
        OrbitHermesLoginMethod(id: "anthropic", name: "Anthropic", shortName: "Anthropic", isApiKey: true, acceptsCodeInput: true),
        OrbitHermesLoginMethod(id: "gemini", name: "Google Gemini", shortName: "Gemini", isApiKey: true, acceptsCodeInput: true, requiresPlugin: "google"),
        OrbitHermesLoginMethod(id: "deepseek", name: "DeepSeek", shortName: "DeepSeek", isApiKey: true, acceptsCodeInput: true),
    ]

    private static let compactSourceOverrides: [String: String] = [
        "openai-codex": "Codex",
        "nous": "Nous",
        "google-ai-ultra": "Gemini",
        "gemini": "Gemini",
        "openai-api": "OpenAI",
        "xai-oauth": "Grok",
        "minimax-oauth": "MiniMax",
        "kimi-coding": "Kimi",
        "kimi-coding-cn": "Kimi CN",
        "zai": "Z.AI",
    ]

    public static func hermesSource(forModelId id: String) -> String {
        guard let regex = sourceRegex else { return "" }
        let range = NSRange(id.startIndex..<id.endIndex, in: id)
        guard let match = regex.firstMatch(in: id, options: [], range: range),
              let r = Range(match.range(at: 1), in: id)
        else {
            return ""
        }
        return String(id[r])
    }

    private static func deriveCompactLabel(id: String, fullLabel: String) -> String {
        if let override = compactSourceOverrides[id] { return override }
        if id.hasPrefix("custom:") {
            let slug = String(id.dropFirst("custom:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !slug.isEmpty { return slug }
        }
        var cleaned = fullLabel
        if let r = parenSuffixRegex {
            cleaned = r.stringByReplacingMatches(in: cleaned, options: [], range: NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned), withTemplate: "")
        }
        if let r = labelNoiseSuffixRegex {
            cleaned = r.stringByReplacingMatches(in: cleaned, options: [], range: NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned), withTemplate: "")
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty && cleaned.count <= 18 { return cleaned }
        return id
    }

    public static func toLoginMethod(_ opt: OrbitHermesLoginMethodInput) -> OrbitHermesLoginMethod {
        let trimmedLabel = opt.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmedLabel.isEmpty ? opt.id : trimmedLabel
        return OrbitHermesLoginMethod(
            id: opt.id,
            name: name,
            shortName: deriveCompactLabel(id: opt.id, fullLabel: name),
            isApiKey: opt.isolationKind == "api_key",
            acceptsCodeInput: opt.acceptsCodeInput,
            requiresPlugin: opt.requiresPlugin,
            isCustom: opt.isCustom || opt.id.hasPrefix("custom:")
        )
    }

    public static func resolveLoginMethods(
        dynamicOptions: [OrbitHermesLoginMethodInput]?
    ) -> [OrbitHermesLoginMethod] {
        if let dynamicOptions, !dynamicOptions.isEmpty {
            return dynamicOptions.map(toLoginMethod)
        }
        return fallbackLoginMethods
    }

    public static func formatSourceLabel(
        _ source: String,
        compact: Bool = false,
        dynamicMethods: [OrbitHermesLoginMethod]? = nil
    ) -> String {
        guard !source.isEmpty else { return "" }
        if compact, let override = compactSourceOverrides[source] {
            return override
        }
        let match = dynamicMethods?.first { item in
            item.id == source
                || (source.hasPrefix("custom:") && item.isCustom && item.id == String(source.dropFirst("custom:".count)))
        } ?? fallbackLoginMethods.first { $0.id == source }

        if let match {
            return compact ? match.shortName : match.name
        }
        if source.hasPrefix("custom:") {
            let slug = String(source.dropFirst("custom:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !slug.isEmpty { return slug }
        }
        return source
    }

    public static func formatModelDisplay(
        id: String,
        label: String? = nil,
        dynamicMethods: [OrbitHermesLoginMethod]? = nil
    ) -> OrbitHermesModelDisplay {
        let source = hermesSource(forModelId: id)
        let sourceLabel = formatSourceLabel(source, compact: false, dynamicMethods: dynamicMethods)
        let shortSource = formatSourceLabel(source, compact: true, dynamicMethods: dynamicMethods)
        let rawLabel = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        var name = ""
        if !rawLabel.isEmpty {
            if let sepRange = rawLabel.range(of: " · "),
               sepRange.lowerBound > rawLabel.startIndex,
               sepRange.upperBound < rawLabel.endIndex
            {
                name = String(rawLabel[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !source.isEmpty && rawLabel.hasPrefix("\(source):") {
                name = String(rawLabel.dropFirst(source.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                name = rawLabel
            }
        }
        if name.isEmpty {
            if !source.isEmpty && id.hasPrefix("\(source):") {
                let tail = String(id.dropFirst(source.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                name = tail.isEmpty ? id : tail
            } else {
                name = id
            }
        }

        return OrbitHermesModelDisplay(
            name: name,
            source: source,
            sourceLabel: sourceLabel,
            shortSource: shortSource
        )
    }

    public static func isHermesAccountSlot(provider: String, slotId: String) -> Bool {
        provider == "acp" && slotId.hasPrefix("hermes:")
    }

    public static func parseHermesSlotId(_ slotId: String) -> (pool: String, credId: String?)? {
        guard slotId.hasPrefix("hermes:") else { return nil }
        let rest = String(slotId.dropFirst("hermes:".count))
        guard !rest.isEmpty else { return nil }

        if rest.hasPrefix("custom:") {
            let afterCustom = String(rest.dropFirst("custom:".count))
            if let sep = afterCustom.firstIndex(of: ":"),
               sep > afterCustom.startIndex,
               afterCustom.index(after: sep) < afterCustom.endIndex
            {
                let slug = String(afterCustom[..<sep])
                let cred = String(afterCustom[afterCustom.index(after: sep)...])
                return (pool: "custom:\(slug)", credId: cred)
            }
            return (pool: rest, credId: nil)
        }

        if let sep = rest.firstIndex(of: ":"),
           sep > rest.startIndex,
           rest.index(after: sep) < rest.endIndex
        {
            return (pool: String(rest[..<sep]), credId: String(rest[rest.index(after: sep)...]))
        }
        return (pool: rest, credId: nil)
    }

    public static func groupCredentialsByPool(
        _ slots: [OrbitHermesAccountSlotRecord],
        dynamicMethods: [OrbitHermesLoginMethod]? = nil
    ) -> [OrbitHermesCredentialGroup] {
        let methods = (dynamicMethods?.isEmpty == false) ? (dynamicMethods ?? fallbackLoginMethods) : fallbackLoginMethods
        var byPool: [String: [OrbitHermesAccountSlotRecord]] = [:]
        for slot in slots where isHermesAccountSlot(provider: slot.provider, slotId: slot.slotId) {
            guard let parsed = parseHermesSlotId(slot.slotId) else { continue }
            byPool[parsed.pool, default: []].append(slot)
        }

        var order: [String: Int] = [:]
        for (idx, m) in methods.enumerated() where order[m.id] == nil {
            order[m.id] = idx
        }

        var groups: [OrbitHermesCredentialGroup] = []
        for (pool, creds) in byPool {
            let sorted = creds.sorted { a, b in
                if a.isDefault != b.isDefault { return a.isDefault }
                if a.createdAtMs != b.createdAtMs { return a.createdAtMs < b.createdAtMs }
                return a.label.localizedCompare(b.label) == .orderedAscending
            }
            let preferredKindIsKey = sorted.first?.isolationKind == "api_key"
            let loginMethod =
                methods.first(where: { $0.id == pool && $0.isApiKey == preferredKindIsKey })
                ?? methods.first(where: { $0.id == pool })
            groups.append(
                OrbitHermesCredentialGroup(
                    pool: pool,
                    label: formatSourceLabel(pool, compact: false, dynamicMethods: methods),
                    shortLabel: formatSourceLabel(pool, compact: true, dynamicMethods: methods),
                    loginMethod: loginMethod,
                    credentials: sorted
                )
            )
        }

        groups.sort { a, b in
            let oa = order[a.pool] ?? 999
            let ob = order[b.pool] ?? 999
            if oa != ob { return oa < ob }
            return a.label.localizedCompare(b.label) == .orderedAscending
        }
        return groups
    }
}

// MARK: - Accounts, Pool-Aware Remaining %, Depletion Forecast & Quota Grouping (`accounts.ts`, `usage-quotas.ts`)

public enum OrbitAccountSlotAuthState: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case ready
    case exhausted
    case authRequired = "auth_required"
    case unauthenticated
    case cooldown
    case unknown
}

public enum OrbitAccountSlotSchedulingRole: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case auto
    case standby
    case paused
}

public struct OrbitSlotPoolQuotaMetrics: Equatable, Hashable, Sendable {
    public let shortRemaining: Double?
    public let shortResetsAtMs: Int64?
    public let weeklyRemaining: Double?
    public let weeklyResetsAtMs: Int64?
    public let effectiveRemaining: Double?
    public let earliestResetAtMs: Int64?
    public let isExhausted: Bool

    public init(
        shortRemaining: Double? = nil,
        shortResetsAtMs: Int64? = nil,
        weeklyRemaining: Double? = nil,
        weeklyResetsAtMs: Int64? = nil,
        effectiveRemaining: Double? = nil,
        earliestResetAtMs: Int64? = nil,
        isExhausted: Bool = false
    ) {
        self.shortRemaining = shortRemaining
        self.shortResetsAtMs = shortResetsAtMs
        self.weeklyRemaining = weeklyRemaining
        self.weeklyResetsAtMs = weeklyResetsAtMs
        self.effectiveRemaining = effectiveRemaining
        self.earliestResetAtMs = earliestResetAtMs
        self.isExhausted = isExhausted
    }

    public var meetsSafeHeadroom: Bool {
        guard !isExhausted else { return false }
        let shortOk = shortRemaining.map { $0 >= OrbitAccountsQuotaLogic.soonestResetShortHeadroomFloor } ?? true
        let weeklyOk = weeklyRemaining.map { $0 >= OrbitAccountsQuotaLogic.soonestResetWeeklyHeadroomFloor } ?? true
        return shortOk && weeklyOk
    }

    public func primaryFutureResetAtMs(nowMs: Int64) -> Int64? {
        let shortFuture = shortResetsAtMs.flatMap { $0 > nowMs ? $0 : nil }
        let weeklyFuture = weeklyResetsAtMs.flatMap { $0 > nowMs ? $0 : nil }
        let shortUsed = shortRemaining.map { $0 < 99.5 } ?? false
        if let st = shortFuture, shortUsed || weeklyFuture == nil {
            return st
        }
        return weeklyFuture ?? shortFuture ?? earliestResetAtMs.flatMap { $0 > nowMs ? $0 : nil }
    }
}

public struct OrbitProviderAvailabilitySummary: Equatable, Hashable, Sendable {
    public let readyCount: Int
    public let totalSignedIn: Int
    public let earliestExhaustedResetAtMs: Int64?

    public init(readyCount: Int, totalSignedIn: Int, earliestExhaustedResetAtMs: Int64?) {
        self.readyCount = readyCount
        self.totalSignedIn = totalSignedIn
        self.earliestExhaustedResetAtMs = earliestExhaustedResetAtMs
    }
}

public struct OrbitAccountSlotRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { "\(provider)::\(slotId)" }
    public let provider: String
    public let slotId: String
    public let label: String
    public let accountEmail: String?
    public let isDefault: Bool
    public let isSystemDefault: Bool
    public let authState: OrbitAccountSlotAuthState
    public let cooldownUntilMs: Int64?

    public init(
        provider: String,
        slotId: String,
        label: String,
        accountEmail: String? = nil,
        isDefault: Bool = false,
        isSystemDefault: Bool = false,
        authState: OrbitAccountSlotAuthState = .ready,
        cooldownUntilMs: Int64? = nil
    ) {
        self.provider = provider
        self.slotId = slotId
        self.label = label
        self.accountEmail = accountEmail
        self.isDefault = isDefault
        self.isSystemDefault = isSystemDefault
        self.authState = authState
        self.cooldownUntilMs = cooldownUntilMs
    }
}

public struct OrbitQuotaWindowRecord: Codable, Equatable, Hashable, Sendable {
    public let label: String
    public let usedPercent: Double
    public let unknown: Bool
    public let resetsAtMs: Int64?

    public init(label: String, usedPercent: Double, unknown: Bool = false, resetsAtMs: Int64? = nil) {
        self.label = label
        self.usedPercent = usedPercent
        self.unknown = unknown
        self.resetsAtMs = resetsAtMs
    }
}

public struct OrbitQuotaSnapshotRecord: Codable, Equatable, Hashable, Sendable {
    public let provider: String
    public let accountSlotId: String?
    public let accountLabel: String?
    public let windows: [OrbitQuotaWindowRecord]
    public let creditsRemaining: Double?
    public let error: String?

    public init(
        provider: String,
        accountSlotId: String? = nil,
        accountLabel: String? = nil,
        windows: [OrbitQuotaWindowRecord] = [],
        creditsRemaining: Double? = nil,
        error: String? = nil
    ) {
        self.provider = provider
        self.accountSlotId = accountSlotId
        self.accountLabel = accountLabel
        self.windows = windows
        self.creditsRemaining = creditsRemaining
        self.error = error
    }
}

public struct OrbitParsedQuotaWindow: Equatable, Hashable, Sendable {
    public let rawLabel: String
    public let group: String?
    public let kind: OrbitQuotaWindowKind
    public let fallbackLabel: String
    public let window: OrbitQuotaWindowRecord

    public init(
        rawLabel: String,
        group: String?,
        kind: OrbitQuotaWindowKind,
        fallbackLabel: String,
        window: OrbitQuotaWindowRecord
    ) {
        self.rawLabel = rawLabel
        self.group = group
        self.kind = kind
        self.fallbackLabel = fallbackLabel
        self.window = window
    }
}

public struct OrbitQuotaWindowGroup: Equatable, Hashable, Sendable {
    public let group: String?
    public let windows: [OrbitParsedQuotaWindow]

    public init(group: String?, windows: [OrbitParsedQuotaWindow]) {
        self.group = group
        self.windows = windows
    }
}

public struct OrbitDepletionForecast: Equatable, Hashable, Sendable {
    public let remainingPercent: Double
    public let burnRatePercentPerHour: Double
    public let estimatedHoursUntilDepletion: Double
    public let willDepleteBeforeReset: Bool

    public init(
        remainingPercent: Double,
        burnRatePercentPerHour: Double,
        estimatedHoursUntilDepletion: Double,
        willDepleteBeforeReset: Bool
    ) {
        self.remainingPercent = remainingPercent
        self.burnRatePercentPerHour = burnRatePercentPerHour
        self.estimatedHoursUntilDepletion = estimatedHoursUntilDepletion
        self.willDepleteBeforeReset = willDepleteBeforeReset
    }
}

public enum OrbitDraftAccountSource: String, Equatable, Hashable, Sendable {
    case draftOverride
    case projectPin
    case autoLeastUsed
    case autoSoonestReset
    case autoFallback
    case hostDefault
}

public struct OrbitResolvedDraftAccount: Equatable, Hashable, Sendable {
    public let slot: OrbitAccountSlotRecord?
    public let source: OrbitDraftAccountSource
    /// Concrete slot ID to pass in `CreateSessionRequest.accountSlotId` (`nil` when letting daemon apply host policy).
    public let explicitRequestSlotId: String?
    /// `true` when an exhausted/unavailable default or project-pinned slot was automatically skipped.
    public let skippedExhaustedPreferred: Bool

    public init(
        slot: OrbitAccountSlotRecord?,
        source: OrbitDraftAccountSource,
        explicitRequestSlotId: String?,
        skippedExhaustedPreferred: Bool = false
    ) {
        self.slot = slot
        self.source = source
        self.explicitRequestSlotId = explicitRequestSlotId
        self.skippedExhaustedPreferred = skippedExhaustedPreferred
    }
}

public enum OrbitAccountsQuotaLogic {
    public static let defaultSlotId = "default"
    public static let multiAccountProviders: [String] = ["antigravity", "codex", "claude_code", "pi"]
    public static let soonestResetShortHeadroomFloor: Double = 15.0
    public static let soonestResetWeeklyHeadroomFloor: Double = 10.0

    public static func accountSlotRoleKey(provider: String, slotId: String) -> String {
        let trimmed = slotId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normSlot = trimmed.isEmpty ? defaultSlotId : trimmed
        return "\(canonicalProvider(provider))::\(normSlot)"
    }

    public static func schedulingRole(
        for slot: OrbitAccountSlotRecord,
        in slotRoles: [String: String]
    ) -> OrbitAccountSlotSchedulingRole {
        let key = accountSlotRoleKey(provider: slot.provider, slotId: slot.slotId)
        guard let raw = slotRoles[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let parsed = OrbitAccountSlotSchedulingRole(rawValue: raw)
        else {
            return .auto
        }
        return parsed
    }

    private static let autoGeneratedLabelRegex = try? NSRegularExpression(
        pattern: #"^(?:(?:antigravity|codex|claude\s+code|claude|pi|acp)\s+(?:\(default\)|#\d+)|account\s+\d+|slot_\d+)$"#,
        options: [.caseInsensitive]
    )
    private static let weeklyWordRegex = try? NSRegularExpression(
        pattern: #"\b(?:weekly|7[\s-]?day|seven[\s-]?day|7d)\b"#,
        options: [.caseInsensitive]
    )

    private static let redundantPrefixes: [String: Set<String>] = [
        "codex": ["codex"],
        "claude_code": ["claude", "claude code", "claude_code"],
        "antigravity": ["antigravity", "agy"],
        "gemini_cli": ["gemini cli", "gemini_cli"],
    ]

    private static let windowKindMap: [String: OrbitQuotaWindowKind] = [
        "five hour": .fiveHour,
        "five-hour": .fiveHour,
        "5-hour": .fiveHour,
        "5 hour": .fiveHour,
        "5h": .fiveHour,
        "5-h": .fiveHour,
        "five hour limit": .fiveHour,
        "5-hour limit": .fiveHour,
        "weekly": .weekly,
        "7-day": .weekly,
        "7 day": .weekly,
        "7d": .weekly,
        "seven day": .weekly,
        "weekly limit": .weekly,
        "weekly opus": .weeklyOpus,
        "7-day opus": .weeklyOpus,
        "seven day opus": .weeklyOpus,
        "opus weekly": .weeklyOpus,
        "opus weekly limit": .weeklyOpus,
        "rate": .rateLimit,
        "rate limit": .rateLimit,
    ]

    private static let quotaGroupOrder: [String: Int] = [
        "Gemini Models": 0,
        "Claude & GPT Models": 1,
    ]

    public static func hasCustomAccountAlias(_ slot: OrbitAccountSlotRecord) -> Bool {
        let label = slot.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return false }
        if let email = slot.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
           !email.isEmpty,
           label.lowercased() == email.lowercased()
        {
            return false
        }
        if label.lowercased() == slot.slotId.lowercased() { return false }
        if let regex = autoGeneratedLabelRegex {
            let range = NSRange(label.startIndex..<label.endIndex, in: label)
            if regex.firstMatch(in: label, options: [], range: range) != nil {
                return false
            }
        }
        return true
    }

    public static func formatAccountDisplayName(_ slot: OrbitAccountSlotRecord, defaultLabel: String = "Default") -> String {
        if hasCustomAccountAlias(slot) {
            return slot.label.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let email = slot.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            return email
        }
        let label = slot.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty { return label }
        return (slot.isSystemDefault || slot.slotId == defaultSlotId) ? defaultLabel : slot.slotId
    }

    public static func formatAccountShortLabel(_ slot: OrbitAccountSlotRecord, defaultLabel: String = "Default") -> String {
        let full = formatAccountDisplayName(slot, defaultLabel: defaultLabel)
        if let atIdx = full.firstIndex(of: "@"), atIdx > full.startIndex {
            let prefix = String(full[..<atIdx])
            return prefix.count > 18 ? String(prefix.prefix(17)) + "…" : prefix
        }
        return full.count > 18 ? String(full.prefix(17)) + "…" : full
    }

    private static func canonicalProvider(_ raw: String) -> String {
        OrbitAgentLogic.normalizedProviderId(raw)
    }

    public static func findQuotaSnapshot(
        for slot: OrbitAccountSlotRecord,
        in quotas: [OrbitQuotaSnapshotRecord]
    ) -> OrbitQuotaSnapshotRecord? {
        let isDefault = slot.isSystemDefault || slot.slotId == defaultSlotId
        let slotProvider = canonicalProvider(slot.provider)
        for q in quotas where canonicalProvider(q.provider) == slotProvider {
            if isDefault {
                if q.accountSlotId == nil || q.accountSlotId?.isEmpty == true || q.accountSlotId == defaultSlotId {
                    return q
                }
            } else if q.accountSlotId == slot.slotId {
                return q
            }
        }
        return nil
    }

    private static func stripWindowSuffixes(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = cleaned.lowercased()
        if lower.hasSuffix(" limit remaining") {
            cleaned = String(cleaned.dropLast(" limit remaining".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if lower.hasSuffix(" remaining") {
            cleaned = String(cleaned.dropLast(" remaining".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleaned.lowercased().hasSuffix(" window") {
            let withoutWindow = String(cleaned.dropLast(" window".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !withoutWindow.isEmpty { cleaned = withoutWindow }
        }
        return cleaned
    }

    public static func isWeeklyQuotaWindow(_ window: OrbitQuotaWindowRecord) -> Bool {
        let raw = window.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let rest: String
        if let sepRange = raw.range(of: "·") {
            rest = String(raw[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            rest = raw
        }
        let normalized = stripWindowSuffixes(rest).lowercased()
        if let kind = windowKindMap[normalized], kind == .weekly || kind == .weeklyOpus {
            return true
        }
        if let regex = weeklyWordRegex {
            let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            return regex.firstMatch(in: normalized, options: [], range: range) != nil
        }
        return false
    }

    private static func minRemainingOverKnownWindows(
        _ windows: [OrbitQuotaWindowRecord],
        preferWeekly: Bool
    ) -> (remainingPercent: Int?, isWeekly: Bool) {
        let known = windows.filter { !$0.unknown && $0.usedPercent.isFinite }
        guard !known.isEmpty else { return (nil, false) }
        let weekly = preferWeekly ? known.filter(isWeeklyQuotaWindow) : []
        let isWeekly = !weekly.isEmpty
        let target = isWeekly ? weekly : known
        var minRem: Double?
        for w in target {
            let rem = max(0.0, min(100.0, 100.0 - w.usedPercent))
            minRem = minRem.map { min($0, rem) } ?? rem
        }
        return (minRem.map { Int($0.rounded()) }, isWeekly)
    }

    private static func filterRelevantQuotaWindows(
        _ windows: [OrbitQuotaWindowRecord],
        provider: String,
        model: String
    ) -> [OrbitQuotaWindowRecord] {
        let canonical = canonicalProvider(provider)
        if canonical == "antigravity" {
            let isGemini = model.contains("gemini")
            let isClaudeOrGpt = model.contains("claude") || model.contains("opus")
                || model.contains("sonnet") || model.contains("haiku") || model.contains("gpt")
            if isGemini {
                let matched = windows.filter { w in
                    let lbl = w.label.lowercased()
                    if lbl.isEmpty || lbl.contains("gemini") { return true }
                    return !(lbl.contains("claude") || lbl.contains("gpt") || lbl.contains("opus") || lbl.contains("sonnet"))
                }
                if !matched.isEmpty { return matched }
            } else if isClaudeOrGpt {
                let matched = windows.filter { w in
                    let lbl = w.label.lowercased()
                    if lbl.isEmpty || lbl.contains("claude") || lbl.contains("gpt") || lbl.contains("opus") || lbl.contains("sonnet") {
                        return true
                    }
                    return !lbl.contains("gemini")
                }
                if !matched.isEmpty { return matched }
            }
        }
        if canonical == "claude_code" {
            if !model.contains("opus") && (model.contains("sonnet") || model.contains("haiku")) {
                let matched = windows.filter { !$0.label.lowercased().contains("opus") }
                if !matched.isEmpty { return matched }
            }
        }
        return windows
    }

    public static func resolvePoolAwareQuotaSelection(
        windows: [OrbitQuotaWindowRecord],
        provider: String?,
        model: String? = nil,
        preferWeekly: Bool = false
    ) -> (remainingPercent: Int?, isWeekly: Bool) {
        guard !windows.isEmpty else { return (nil, false) }
        let normProvider = canonicalProvider(provider ?? "")
        let normModel = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let hasModelPool: Bool = {
            guard !normModel.isEmpty else { return false }
            if normProvider == "antigravity" {
                return normModel.contains("gemini") || normModel.contains("claude")
                    || normModel.contains("opus") || normModel.contains("sonnet")
                    || normModel.contains("haiku") || normModel.contains("gpt")
            }
            if normProvider == "claude_code" {
                return normModel.contains("opus") || normModel.contains("sonnet") || normModel.contains("haiku")
            }
            return false
        }()

        if hasModelPool {
            let relevant = filterRelevantQuotaWindows(windows, provider: normProvider, model: normModel)
            return minRemainingOverKnownWindows(relevant, preferWeekly: preferWeekly)
        }

        if normProvider == "antigravity" {
            var gemini: [OrbitQuotaWindowRecord] = []
            var claudeGpt: [OrbitQuotaWindowRecord] = []
            var shared: [OrbitQuotaWindowRecord] = []
            for w in windows {
                let lower = w.label.lowercased()
                if lower.contains("gemini") {
                    gemini.append(w)
                } else if lower.contains("claude") || lower.contains("gpt") || lower.contains("opus") || lower.contains("sonnet") {
                    claudeGpt.append(w)
                } else {
                    shared.append(w)
                }
            }
            if !gemini.isEmpty || !claudeGpt.isEmpty {
                var best: (remainingPercent: Int?, isWeekly: Bool)?
                for pool in [gemini, claudeGpt] where !pool.isEmpty {
                    let cand = minRemainingOverKnownWindows(pool + shared, preferWeekly: preferWeekly)
                    if let candRem = cand.remainingPercent {
                        if let bestRem = best?.remainingPercent {
                            if candRem > bestRem { best = cand }
                        } else {
                            best = cand
                        }
                    }
                }
                if let best { return best }
            }
        }

        if normProvider == "claude_code" {
            let general = windows.filter { !$0.label.lowercased().contains("opus") }
            let cand = minRemainingOverKnownWindows(general, preferWeekly: preferWeekly)
            if cand.remainingPercent != nil { return cand }
        }

        return minRemainingOverKnownWindows(windows, preferWeekly: preferWeekly)
    }

    public static func getSlotRemainingPercent(
        slot: OrbitAccountSlotRecord,
        quotas: [OrbitQuotaSnapshotRecord],
        model: String? = nil,
        preferWeekly: Bool = false
    ) -> Int? {
        guard let snap = findQuotaSnapshot(for: slot, in: quotas),
              snap.error == nil,
              !snap.windows.isEmpty
        else {
            return nil
        }
        return resolvePoolAwareQuotaSelection(
            windows: snap.windows,
            provider: snap.provider,
            model: model,
            preferWeekly: preferWeekly
        ).remainingPercent
    }

    public static func getSlotUsedPercent(
        slot: OrbitAccountSlotRecord,
        quotas: [OrbitQuotaSnapshotRecord],
        model: String? = nil,
        preferWeekly: Bool = false
    ) -> Int? {
        guard let rem = getSlotRemainingPercent(slot: slot, quotas: quotas, model: model, preferWeekly: preferWeekly) else {
            return nil
        }
        return 100 - rem
    }

    public static func isSlotExhausted(
        slot: OrbitAccountSlotRecord,
        quotas: [OrbitQuotaSnapshotRecord],
        nowMs: Int64,
        model: String? = nil
    ) -> Bool {
        let remaining = getSlotRemainingPercent(slot: slot, quotas: quotas, model: model, preferWeekly: false)
        if let rem = remaining, rem <= 0 { return true }
        if let cooldownUntil = slot.cooldownUntilMs, cooldownUntil > nowMs { return true }
        if slot.authState == .exhausted {
            let normProv = canonicalProvider(slot.provider)
            let isMultiPool = normProv == "antigravity" || normProv == "claude_code"
            if isMultiPool,
               let m = model?.trimmingCharacters(in: .whitespacesAndNewlines),
               !m.isEmpty,
               let rem = remaining,
               rem > 0
            {
                return false
            }
            return true
        }
        return false
    }

    public static func resolveActiveSlotForAgent(
        pinnedSlotId: String?,
        failoverStatus: String?,
        failoverCurrentSlotId: String?,
        slotsForProvider: [OrbitAccountSlotRecord]
    ) -> OrbitAccountSlotRecord? {
        guard !slotsForProvider.isEmpty else { return nil }
        if let pinned = pinnedSlotId?.trimmingCharacters(in: .whitespacesAndNewlines), !pinned.isEmpty,
           let matched = slotsForProvider.first(where: { $0.slotId == pinned })
        {
            return matched
        }
        if let status = failoverStatus, status != "idle",
           let failoverId = failoverCurrentSlotId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !failoverId.isEmpty,
           let matched = slotsForProvider.first(where: { $0.slotId == failoverId })
        {
            return matched
        }
        return slotsForProvider.first(where: \.isDefault)
            ?? slotsForProvider.first(where: { $0.isSystemDefault || $0.slotId == defaultSlotId })
            ?? slotsForProvider.first
    }

    /// Sorts provider account slots: active default first, then ready non-exhausted slots by
    /// descending remaining %, with system default / slot ID tie-breakers.
    public static func sortAccountSlots(
        _ slots: [OrbitAccountSlotRecord],
        quotas: [OrbitQuotaSnapshotRecord],
        nowMs: Int64
    ) -> [OrbitAccountSlotRecord] {
        slots.sorted { a, b in
            if a.isDefault != b.isDefault { return a.isDefault }
            let aAuth = a.authState != .unauthenticated && a.authState != .authRequired
            let bAuth = b.authState != .unauthenticated && b.authState != .authRequired
            if aAuth != bAuth { return aAuth }
            let aExh = isSlotExhausted(slot: a, quotas: quotas, nowMs: nowMs)
            let bExh = isSlotExhausted(slot: b, quotas: quotas, nowMs: nowMs)
            if aExh != bExh { return !aExh }
            let remA = getSlotRemainingPercent(slot: a, quotas: quotas) ?? 50
            let remB = getSlotRemainingPercent(slot: b, quotas: quotas) ?? 50
            if remA != remB { return remA > remB }
            let aSys = a.isSystemDefault || a.slotId == defaultSlotId
            let bSys = b.isSystemDefault || b.slotId == defaultSlotId
            if aSys != bSys { return !aSys }
            return a.slotId.localizedCompare(b.slotId) == .orderedAscending
        }
    }

    public static func parseQuotaWindow(
        provider: String,
        window: OrbitQuotaWindowRecord
    ) -> OrbitParsedQuotaWindow {
        let trimmed = window.label.trimmingCharacters(in: .whitespacesAndNewlines)
        var rawPrefix: String?
        var rawRest = trimmed

        if let sepRange = trimmed.range(of: "·") {
            let left = String(trimmed[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(trimmed[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty && !right.isEmpty {
                rawPrefix = left
                rawRest = right
            }
        }

        let normProvider = canonicalProvider(provider)
        let group: String? = {
            guard let prefix = rawPrefix else { return nil }
            let lower = prefix.lowercased()
            if redundantPrefixes[normProvider]?.contains(lower) == true { return nil }
            if lower == "claude and gpt models" { return "Claude & GPT Models" }
            return prefix
        }()

        let cleaned = stripWindowSuffixes(rawRest)
        let kind = windowKindMap[cleaned.lowercased()] ?? .custom
        let fallbackLabel = !cleaned.isEmpty ? cleaned : (!rawRest.isEmpty ? rawRest : window.label)

        return OrbitParsedQuotaWindow(
            rawLabel: window.label,
            group: group,
            kind: kind,
            fallbackLabel: fallbackLabel,
            window: window
        )
    }

    /// Groups parsed quota windows with deterministic column order (`Gemini Models` left, `Claude & GPT Models` right).
    public static func groupQuotaWindows(
        provider: String,
        windows: [OrbitQuotaWindowRecord]
    ) -> [OrbitQuotaWindowGroup] {
        var orderKeys: [String?] = []
        var grouped: [String: [OrbitParsedQuotaWindow]] = [:]
        var ungrouped: [OrbitParsedQuotaWindow] = []
        var hasUngrouped = false

        for w in windows {
            let parsed = parseQuotaWindow(provider: provider, window: w)
            if let g = parsed.group {
                if grouped[g] == nil { orderKeys.append(g) }
                grouped[g, default: []].append(parsed)
            } else {
                if !hasUngrouped {
                    hasUngrouped = true
                    orderKeys.append(nil)
                }
                ungrouped.append(parsed)
            }
        }

        let indexed: [(group: String?, items: [OrbitParsedQuotaWindow], rank: Int, origIdx: Int)] =
            orderKeys.enumerated().map { idx, key in
                let items = key.flatMap { grouped[$0] } ?? ungrouped
                let rank = key.flatMap { quotaGroupOrder[$0] } ?? Int.max
                return (key, items, rank, idx)
            }

        return indexed
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.origIdx < rhs.origIdx
            }
            .map { OrbitQuotaWindowGroup(group: $0.group, windows: $0.items) }
    }

    /// Computes quota depletion forecast given current usage %, elapsed window hours, and hours until reset.
    public static func estimateDepletionForecast(
        usedPercent: Double,
        elapsedHours: Double,
        resetsInHours: Double?
    ) -> OrbitDepletionForecast? {
        guard usedPercent.isFinite, elapsedHours.isFinite, elapsedHours > 0, usedPercent > 0 else {
            return nil
        }
        let clampedUsed = max(0.0, min(100.0, usedPercent))
        let remaining = max(0.0, 100.0 - clampedUsed)
        let burnRate = clampedUsed / elapsedHours
        guard burnRate > 0 else { return nil }
        let hoursLeft = remaining / burnRate
        let willDeplete = resetsInHours.map { $0.isFinite && $0 > 0 && hoursLeft < $0 } ?? false
        return OrbitDepletionForecast(
            remainingPercent: remaining,
            burnRatePercentPerHour: burnRate,
            estimatedHoursUntilDepletion: hoursLeft,
            willDepleteBeforeReset: willDeplete
        )
    }

    public static func countExtraManagedSlots(
        _ slots: [OrbitAccountSlotRecord],
        provider: String
    ) -> Int {
        let normProvider = canonicalProvider(provider)
        return slots.reduce(into: 0) { count, slot in
            guard canonicalProvider(slot.provider) == normProvider else { return }
            if !slot.isSystemDefault && slot.slotId != defaultSlotId {
                count += 1
            }
        }
    }

    public static func countSignedInAccounts(
        _ slots: [OrbitAccountSlotRecord],
        provider: String
    ) -> Int {
        let normProvider = canonicalProvider(provider)
        return slots.reduce(into: 0) { count, slot in
            guard canonicalProvider(slot.provider) == normProvider else { return }
            if slot.authState != .unauthenticated {
                count += 1
            }
        }
    }

    public static func normalizeProjectPathForAccountPin(_ rawPath: String) -> String {
        var trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        trimmed = trimmed.replacingOccurrences(of: "\\", with: "/")
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    public static func projectAccountSlotKey(
        hostId: String,
        cwd: String,
        provider: String
    ) -> String {
        let h = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = normalizeProjectPathForAccountPin(cwd)
        let prov = canonicalProvider(provider)
        guard !h.isEmpty, !p.isEmpty, !prov.isEmpty else { return "" }
        return "\(h)::\(p)::\(prov)"
    }

    /// Resolves a project-pinned account slot ID for `(hostId, cwd, provider)` using exact match
    /// first, then longest matching ancestor directory prefix so sub-paths inherit project pins.
    public static func resolveProjectAccountSlotId(
        from map: [String: String],
        hostId: String,
        cwd: String,
        provider: String
    ) -> String? {
        let h = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normCwd = normalizeProjectPathForAccountPin(cwd)
        let prov = canonicalProvider(provider)
        guard !h.isEmpty, !normCwd.isEmpty, !prov.isEmpty, !map.isEmpty else { return nil }

        let exactKey = "\(h)::\(normCwd)::\(prov)"
        if let exact = map[exactKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !exact.isEmpty {
            return exact
        }

        let prefix = "\(h)::"
        let suffix = "::\(prov)"
        var bestLen = -1
        var bestSlot: String?
        for (k, rawVal) in map {
            let val = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty, k.hasPrefix(prefix), k.hasSuffix(suffix) else { continue }
            let start = k.index(k.startIndex, offsetBy: prefix.count)
            let end = k.index(k.endIndex, offsetBy: -suffix.count)
            guard start < end else { continue }
            let pinnedDir = normalizeProjectPathForAccountPin(String(k[start..<end]))
            guard !pinnedDir.isEmpty else { continue }
            if pinnedDir == normCwd {
                return val
            }
            let dirWithSlash = pinnedDir == "/" ? "/" : "\(pinnedDir)/"
            if normCwd.hasPrefix(dirWithSlash), pinnedDir.count > bestLen {
                bestLen = pinnedDir.count
                bestSlot = val
            }
        }
        return bestSlot
    }

    /// Extract pool-scoped short-window, weekly-window, and reset metrics matching Rust
    /// `orbit_protocol::quota_snapshot_pool_metrics`.
    public static func getSlotPoolQuotaMetrics(
        slot: OrbitAccountSlotRecord,
        quotas: [OrbitQuotaSnapshotRecord],
        model: String? = nil
    ) -> OrbitSlotPoolQuotaMetrics {
        guard let snap = findQuotaSnapshot(for: slot, in: quotas),
              snap.error == nil,
              !snap.windows.isEmpty
        else {
            return OrbitSlotPoolQuotaMetrics(earliestResetAtMs: slot.cooldownUntilMs)
        }

        let normProvider = canonicalProvider(snap.provider)
        let normModel = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasModelPool: Bool = {
            guard !normModel.isEmpty else { return false }
            if normProvider == "antigravity" {
                return normModel.contains("gemini") || normModel.contains("claude")
                    || normModel.contains("opus") || normModel.contains("sonnet")
                    || normModel.contains("haiku") || normModel.contains("gpt")
            }
            if normProvider == "claude_code" {
                return normModel.contains("opus") || normModel.contains("sonnet") || normModel.contains("haiku")
            }
            return false
        }()

        let targetWindows: [OrbitQuotaWindowRecord]
        if hasModelPool {
            targetWindows = filterRelevantQuotaWindows(snap.windows, provider: normProvider, model: normModel)
        } else if normProvider == "antigravity" {
            var gemini: [OrbitQuotaWindowRecord] = []
            var claudeGpt: [OrbitQuotaWindowRecord] = []
            var shared: [OrbitQuotaWindowRecord] = []
            for w in snap.windows {
                let lower = w.label.lowercased()
                if lower.contains("gemini") {
                    gemini.append(w)
                } else if lower.contains("claude") || lower.contains("gpt") || lower.contains("opus") || lower.contains("sonnet") {
                    claudeGpt.append(w)
                } else {
                    shared.append(w)
                }
            }
            if !gemini.isEmpty || !claudeGpt.isEmpty {
                var bestPool: (rem: Double, windows: [OrbitQuotaWindowRecord])?
                for pool in [gemini, claudeGpt] where !pool.isEmpty {
                    let combined = pool + shared
                    let rem = minRemainingOverKnownWindows(combined, preferWeekly: false).remainingPercent.map(Double.init) ?? -1.0
                    if bestPool == nil || rem > (bestPool?.rem ?? -2.0) {
                        bestPool = (rem, combined)
                    }
                }
                targetWindows = bestPool?.windows ?? snap.windows
            } else {
                targetWindows = snap.windows
            }
        } else if normProvider == "claude_code" {
            let general = snap.windows.filter { !$0.label.lowercased().contains("opus") }
            targetWindows = general.isEmpty ? snap.windows : general
        } else {
            targetWindows = snap.windows
        }

        var shortRemaining: Double?
        var shortResetsAtMs: Int64?
        var weeklyRemaining: Double?
        var weeklyResetsAtMs: Int64?
        var effectiveRemaining: Double?
        var earliestResetAtMs: Int64? = slot.cooldownUntilMs

        for w in targetWindows {
            if let r = w.resetsAtMs {
                earliestResetAtMs = earliestResetAtMs.map { min($0, r) } ?? r
            }
            let weekly = isWeeklyQuotaWindow(w)
            if weekly {
                if let r = w.resetsAtMs {
                    weeklyResetsAtMs = weeklyResetsAtMs.map { min($0, r) } ?? r
                }
            } else if let r = w.resetsAtMs {
                shortResetsAtMs = shortResetsAtMs.map { min($0, r) } ?? r
            }
            if !w.unknown, w.usedPercent.isFinite {
                let rem = max(0.0, min(100.0, 100.0 - w.usedPercent))
                effectiveRemaining = effectiveRemaining.map { min($0, rem) } ?? rem
                if weekly {
                    weeklyRemaining = weeklyRemaining.map { min($0, rem) } ?? rem
                } else {
                    shortRemaining = shortRemaining.map { min($0, rem) } ?? rem
                }
            }
        }

        return OrbitSlotPoolQuotaMetrics(
            shortRemaining: shortRemaining,
            shortResetsAtMs: shortResetsAtMs,
            weeklyRemaining: weeklyRemaining,
            weeklyResetsAtMs: weeklyResetsAtMs,
            effectiveRemaining: effectiveRemaining,
            earliestResetAtMs: earliestResetAtMs,
            isExhausted: effectiveRemaining.map { $0 <= 0.01 } ?? false
        )
    }

    public static func getSlotPrimaryResetAtMs(
        slot: OrbitAccountSlotRecord,
        quotas: [OrbitQuotaSnapshotRecord],
        model: String? = nil,
        nowMs: Int64
    ) -> Int64? {
        let metrics = getSlotPoolQuotaMetrics(slot: slot, quotas: quotas, model: model)
        return metrics.primaryFutureResetAtMs(nowMs: nowMs)
            ?? slot.cooldownUntilMs.flatMap { $0 > nowMs ? $0 : nil }
    }

    public static func summarizeProviderAvailability(
        slots: [OrbitAccountSlotRecord],
        quotas: [OrbitQuotaSnapshotRecord],
        slotRoles: [String: String] = [:],
        model: String? = nil,
        nowMs: Int64
    ) -> OrbitProviderAvailabilitySummary {
        var readyCount = 0
        var totalSignedIn = 0
        var earliestExhaustedReset: Int64?
        for slot in slots {
            guard slot.authState != .unauthenticated else { continue }
            totalSignedIn += 1
            let role = schedulingRole(for: slot, in: slotRoles)
            let exhausted = isSlotExhausted(slot: slot, quotas: quotas, nowMs: nowMs, model: model)
            if slot.authState != .authRequired && !exhausted && role != .paused {
                readyCount += 1
            } else if exhausted {
                if let resetMs = getSlotPrimaryResetAtMs(slot: slot, quotas: quotas, model: model, nowMs: nowMs) {
                    earliestExhaustedReset = earliestExhaustedReset.map { min($0, resetMs) } ?? resetMs
                }
            }
        }
        return OrbitProviderAvailabilitySummary(
            readyCount: readyCount,
            totalSignedIn: totalSignedIn,
            earliestExhaustedResetAtMs: earliestExhaustedReset
        )
    }

    /// Mirrors Rust `orbit_protocol::rank_account_slot_candidates` across all 3 strategies
    /// (`default_slot`, `least_used_weekly`, `soonest_reset`) and per-slot roles (`auto` > `standby`,
    /// excluding `paused`).
    public static func predictAutoSelectedSlot(
        slots: [OrbitAccountSlotRecord],
        quotas: [OrbitQuotaSnapshotRecord],
        strategy: String,
        slotRoles: [String: String] = [:],
        model: String? = nil,
        nowMs: Int64
    ) -> OrbitAccountSlotRecord? {
        struct Candidate {
            let slot: OrbitAccountSlotRecord
            let roleRank: Int
            let metrics: OrbitSlotPoolQuotaMetrics
            let primaryReset: Int64?
        }

        var eligible: [Candidate] = []
        for slot in slots {
            if slot.authState == .unauthenticated || slot.authState == .authRequired || slot.authState == .exhausted {
                continue
            }
            if let cooldownUntil = slot.cooldownUntilMs, cooldownUntil > nowMs {
                continue
            }
            let role = schedulingRole(for: slot, in: slotRoles)
            if role == .paused {
                continue
            }
            if isSlotExhausted(slot: slot, quotas: quotas, nowMs: nowMs, model: model) {
                continue
            }
            let metrics = getSlotPoolQuotaMetrics(slot: slot, quotas: quotas, model: model)
            if metrics.isExhausted {
                continue
            }
            eligible.append(
                Candidate(
                    slot: slot,
                    roleRank: role == .auto ? 0 : 1,
                    metrics: metrics,
                    primaryReset: metrics.primaryFutureResetAtMs(nowMs: nowMs)
                )
            )
        }

        guard !eligible.isEmpty else { return nil }

        eligible.sort { a, b in
            if a.roleRank != b.roleRank { return a.roleRank < b.roleRank }
            switch strategy {
            case "least_used_weekly":
                let aW = a.metrics.weeklyRemaining ?? a.metrics.effectiveRemaining
                let bW = b.metrics.weeklyRemaining ?? b.metrics.effectiveRemaining
                let aKnown = aW != nil
                let bKnown = bW != nil
                if aKnown != bKnown { return aKnown }
                let aVal = aW ?? -1.0
                let bVal = bW ?? -1.0
                if abs(aVal - bVal) > 0.001 { return aVal > bVal }
                let aEff = a.metrics.effectiveRemaining ?? -1.0
                let bEff = b.metrics.effectiveRemaining ?? -1.0
                if abs(aEff - bEff) > 0.001 { return aEff > bEff }
                if a.slot.isDefault != b.slot.isDefault { return a.slot.isDefault }
                return a.slot.slotId < b.slot.slotId

            case "soonest_reset":
                func bucket(_ c: Candidate) -> Int {
                    if c.metrics.meetsSafeHeadroom {
                        return c.primaryReset != nil ? 0 : 1
                    }
                    return 2
                }
                let ba = bucket(a)
                let bb = bucket(b)
                if ba != bb { return ba < bb }
                switch ba {
                case 0:
                    let ra = a.primaryReset ?? Int64.max
                    let rb = b.primaryReset ?? Int64.max
                    if ra != rb { return ra < rb }
                    let aEff = a.metrics.effectiveRemaining ?? -1.0
                    let bEff = b.metrics.effectiveRemaining ?? -1.0
                    if abs(aEff - bEff) > 0.001 { return aEff > bEff }
                    if a.slot.isDefault != b.slot.isDefault { return a.slot.isDefault }
                    return a.slot.slotId < b.slot.slotId
                case 1:
                    let aVal = a.metrics.weeklyRemaining ?? a.metrics.effectiveRemaining ?? -1.0
                    let bVal = b.metrics.weeklyRemaining ?? b.metrics.effectiveRemaining ?? -1.0
                    if abs(aVal - bVal) > 0.001 { return aVal > bVal }
                    if a.slot.isDefault != b.slot.isDefault { return a.slot.isDefault }
                    return a.slot.slotId < b.slot.slotId
                default:
                    let aEff = a.metrics.effectiveRemaining ?? -1.0
                    let bEff = b.metrics.effectiveRemaining ?? -1.0
                    if abs(aEff - bEff) > 0.001 { return aEff > bEff }
                    let aW = a.metrics.weeklyRemaining ?? -1.0
                    let bW = b.metrics.weeklyRemaining ?? -1.0
                    if abs(aW - bW) > 0.001 { return aW > bW }
                    let ra = a.primaryReset ?? Int64.max
                    let rb = b.primaryReset ?? Int64.max
                    if ra != rb { return ra < rb }
                    if a.slot.isDefault != b.slot.isDefault { return a.slot.isDefault }
                    return a.slot.slotId < b.slot.slotId
                }

            default: // "default_slot"
                if a.slot.isDefault != b.slot.isDefault { return a.slot.isDefault }
                if a.metrics.meetsSafeHeadroom != b.metrics.meetsSafeHeadroom {
                    return a.metrics.meetsSafeHeadroom
                }
                let aRem = a.metrics.weeklyRemaining ?? a.metrics.effectiveRemaining ?? -1.0
                let bRem = b.metrics.weeklyRemaining ?? b.metrics.effectiveRemaining ?? -1.0
                if abs(aRem - bRem) > 0.001 { return aRem > bRem }
                let aEff = a.metrics.effectiveRemaining ?? -1.0
                let bEff = b.metrics.effectiveRemaining ?? -1.0
                if abs(aEff - bEff) > 0.001 { return aEff > bEff }
                return a.slot.slotId < b.slot.slotId
            }
        }

        return eligible.first?.slot
    }

    /// Mirrors `crates/orbit-daemon/src/account_slots.rs::select_slot_for_new_session` for `least_used_weekly`.
    public static func predictLeastUsedWeeklySlot(
        slots: [OrbitAccountSlotRecord],
        quotas: [OrbitQuotaSnapshotRecord],
        model: String? = nil,
        nowMs: Int64
    ) -> OrbitAccountSlotRecord? {
        predictAutoSelectedSlot(
            slots: slots,
            quotas: quotas,
            strategy: "least_used_weekly",
            slotRoles: [:],
            model: model,
            nowMs: nowMs
        )
    }

    /// Resolves effective new-session account with strict precedence:
    /// `draftOverride > healthy projectPin > hostPolicy (soonest_reset / least_used_weekly / default_slot)`
    /// automatically skipping exhausted project-pinned or default slots when a healthy spare exists.
    public static func resolveEffectiveDraftAccount(
        draftOverrideSlotId: String?,
        projectPinnedSlotId: String?,
        slotsForProvider: [OrbitAccountSlotRecord],
        quotas: [OrbitQuotaSnapshotRecord],
        newSessionStrategy: String,
        slotRoles: [String: String] = [:],
        model: String? = nil,
        nowMs: Int64
    ) -> OrbitResolvedDraftAccount {
        func findAuthenticated(_ rawId: String?) -> OrbitAccountSlotRecord? {
            guard let id = rawId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                return nil
            }
            guard let matched = slotsForProvider.first(where: { $0.slotId == id }) else {
                return nil
            }
            guard matched.authState != .unauthenticated && matched.authState != .authRequired else {
                return nil
            }
            return matched
        }

        // 1. Explicit per-chat manual override is always honored.
        if let draftSlot = findAuthenticated(draftOverrideSlotId) {
            return OrbitResolvedDraftAccount(
                slot: draftSlot,
                source: .draftOverride,
                explicitRequestSlotId: draftSlot.slotId
            )
        }

        let autoPredicted = slotsForProvider.count > 1
            ? predictAutoSelectedSlot(
                slots: slotsForProvider,
                quotas: quotas,
                strategy: newSessionStrategy,
                slotRoles: slotRoles,
                model: model,
                nowMs: nowMs
            )
            : nil

        // 2. Project pin is honored while healthy; if its active pool is exhausted and a healthy
        // spare exists, gracefully fall back to the auto-selected healthy spare.
        if let projectSlot = findAuthenticated(projectPinnedSlotId) {
            let projectExhausted = isSlotExhausted(
                slot: projectSlot,
                quotas: quotas,
                nowMs: nowMs,
                model: model
            )
            if projectExhausted, let spare = autoPredicted, spare.slotId != projectSlot.slotId {
                return OrbitResolvedDraftAccount(
                    slot: spare,
                    source: .autoFallback,
                    explicitRequestSlotId: nil,
                    skippedExhaustedPreferred: true
                )
            }
            return OrbitResolvedDraftAccount(
                slot: projectSlot,
                source: .projectPin,
                explicitRequestSlotId: projectSlot.slotId
            )
        }

        // 3. Host scheduling strategy (`soonest_reset` / `least_used_weekly` / `default_slot` with exhausted-default skip).
        if let predicted = autoPredicted {
            if newSessionStrategy == "soonest_reset" {
                return OrbitResolvedDraftAccount(
                    slot: predicted,
                    source: .autoSoonestReset,
                    explicitRequestSlotId: nil
                )
            }
            if newSessionStrategy == "least_used_weekly" {
                return OrbitResolvedDraftAccount(
                    slot: predicted,
                    source: .autoLeastUsed,
                    explicitRequestSlotId: nil
                )
            }
            let defaultSlot = resolveActiveSlotForAgent(
                pinnedSlotId: nil,
                failoverStatus: nil,
                failoverCurrentSlotId: nil,
                slotsForProvider: slotsForProvider
            )
            if let def = defaultSlot, def.slotId != predicted.slotId {
                return OrbitResolvedDraftAccount(
                    slot: predicted,
                    source: .autoFallback,
                    explicitRequestSlotId: nil,
                    skippedExhaustedPreferred: true
                )
            }
            return OrbitResolvedDraftAccount(
                slot: predicted,
                source: .hostDefault,
                explicitRequestSlotId: nil
            )
        }

        let fallback = resolveActiveSlotForAgent(
            pinnedSlotId: nil,
            failoverStatus: nil,
            failoverCurrentSlotId: nil,
            slotsForProvider: slotsForProvider
        )
        return OrbitResolvedDraftAccount(
            slot: fallback,
            source: .hostDefault,
            explicitRequestSlotId: nil
        )
    }

    /// Returns the set of raw window labels governing `(provider, model)` so UI popovers
    /// can visually highlight the active model's quota pool.
    public static func activePoolWindowLabels(
        windows: [OrbitQuotaWindowRecord],
        provider: String,
        model: String?
    ) -> Set<String> {
        let normProvider = canonicalProvider(provider)
        let normModel = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let relevant = normModel.isEmpty
            ? windows
            : filterRelevantQuotaWindows(windows, provider: normProvider, model: normModel)
        let known = relevant.filter { !$0.unknown && $0.usedPercent.isFinite }
        let weekly = known.filter(isWeeklyQuotaWindow)
        let chosen = weekly.isEmpty ? known : weekly
        return Set(chosen.map(\.label))
    }
}
