import Foundation

// MARK: - Composer Telemetry Footer Preferences & Formatting Logic (macOS / Apple Parity)

public struct OrbitComposerFooterMetricsPrefs: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var tps: Bool
    public var ttft: Bool
    public var tokens: Bool
    public var cache: Bool
    public var cost: Bool

    public static let defaults = OrbitComposerFooterMetricsPrefs(
        enabled: true,
        tps: true,
        ttft: true,
        tokens: true,
        cache: true,
        cost: true
    )

    public init(
        enabled: Bool = true,
        tps: Bool = true,
        ttft: Bool = true,
        tokens: Bool = true,
        cache: Bool = true,
        cost: Bool = true
    ) {
        self.enabled = enabled
        self.tps = tps
        self.ttft = ttft
        self.tokens = tokens
        self.cache = cache
        self.cost = cost
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? Self.defaults.enabled
        self.tps = try container.decodeIfPresent(Bool.self, forKey: .tps) ?? Self.defaults.tps
        self.ttft = try container.decodeIfPresent(Bool.self, forKey: .ttft) ?? Self.defaults.ttft
        self.tokens = try container.decodeIfPresent(Bool.self, forKey: .tokens) ?? Self.defaults.tokens
        self.cache = try container.decodeIfPresent(Bool.self, forKey: .cache) ?? Self.defaults.cache
        self.cost = try container.decodeIfPresent(Bool.self, forKey: .cost) ?? Self.defaults.cost
    }

    public var isCustomized: Bool {
        self != Self.defaults
    }

    public var anyMetricEnabled: Bool {
        tps || ttft || tokens || cache || cost
    }
}

public enum OrbitFooterDensityTier: String, Equatable, Hashable, Sendable {
    case full
    case medium
    case compact
}

public enum OrbitDurationParts: Equatable, Hashable, Sendable {
    case ms(Int)
    case sec(String)
    case minSec(mins: Int, secs: Int)
    case hourMin(hours: Int, mins: Int)
}

public struct OrbitTurnTelemetryInput: Equatable, Hashable, Sendable {
    public let outputTps: Double?
    public let ttftMs: UInt64?
    public let activeGenerationMs: UInt64
    public let totalDurationMs: UInt64
    public let steps: UInt32
    public let modelDurationMs: UInt64
    public let toolDurationMs: UInt64
    public let ttftSumMs: UInt64
    public let ttftSamples: UInt32
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let lastCallCacheHitPct: UInt8?
    public let cacheResetCount: UInt32
    public let estimatedCostUsd: Double
    public let costIsOfficial: Bool
    public let isStreaming: Bool
    public let isEstimated: Bool

    public init(
        outputTps: Double? = nil,
        ttftMs: UInt64? = nil,
        activeGenerationMs: UInt64 = 0,
        totalDurationMs: UInt64 = 0,
        steps: UInt32 = 0,
        modelDurationMs: UInt64 = 0,
        toolDurationMs: UInt64 = 0,
        ttftSumMs: UInt64 = 0,
        ttftSamples: UInt32 = 0,
        inputTokens: UInt64 = 0,
        outputTokens: UInt64 = 0,
        cacheReadTokens: UInt64 = 0,
        cacheWriteTokens: UInt64 = 0,
        lastCallCacheHitPct: UInt8? = nil,
        cacheResetCount: UInt32 = 0,
        estimatedCostUsd: Double = 0,
        costIsOfficial: Bool = false,
        isStreaming: Bool = false,
        isEstimated: Bool = false
    ) {
        self.outputTps = outputTps
        self.ttftMs = ttftMs
        self.activeGenerationMs = activeGenerationMs
        self.totalDurationMs = totalDurationMs
        self.steps = steps
        self.modelDurationMs = modelDurationMs
        self.toolDurationMs = toolDurationMs
        self.ttftSumMs = ttftSumMs
        self.ttftSamples = ttftSamples
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.lastCallCacheHitPct = lastCallCacheHitPct
        self.cacheResetCount = cacheResetCount
        self.estimatedCostUsd = estimatedCostUsd
        self.costIsOfficial = costIsOfficial
        self.isStreaming = isStreaming
        self.isEstimated = isEstimated
    }
}

public struct OrbitSessionUsageInput: Equatable, Hashable, Sendable {
    public let turns: UInt64
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let estimatedCostUsd: Double
    public let cacheSavingsUsd: Double

    public init(
        turns: UInt64 = 0,
        inputTokens: UInt64 = 0,
        outputTokens: UInt64 = 0,
        cacheReadTokens: UInt64 = 0,
        cacheWriteTokens: UInt64 = 0,
        estimatedCostUsd: Double = 0,
        cacheSavingsUsd: Double = 0
    ) {
        self.turns = turns
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.estimatedCostUsd = estimatedCostUsd
        self.cacheSavingsUsd = cacheSavingsUsd
    }
}

public struct OrbitSessionStatsInput: Equatable, Hashable, Sendable {
    public let turns: UInt64
    public let steps: UInt64
    public let modelDurationMs: UInt64
    public let toolDurationMs: UInt64
    public let activeGenerationMs: UInt64
    public let ttftSumMs: UInt64
    public let ttftSamples: UInt64
    public let outputTps: Double?
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let cacheHitPct: UInt8?
    public let latestCacheHitPct: UInt8?
    public let cacheResetCount: UInt64
    public let costUsd: Double
    public let cacheSavingsUsd: Double
    public let costIsOfficial: Bool

    public init(
        turns: UInt64 = 0,
        steps: UInt64 = 0,
        modelDurationMs: UInt64 = 0,
        toolDurationMs: UInt64 = 0,
        activeGenerationMs: UInt64 = 0,
        ttftSumMs: UInt64 = 0,
        ttftSamples: UInt64 = 0,
        outputTps: Double? = nil,
        inputTokens: UInt64 = 0,
        outputTokens: UInt64 = 0,
        cacheReadTokens: UInt64 = 0,
        cacheWriteTokens: UInt64 = 0,
        cacheHitPct: UInt8? = nil,
        latestCacheHitPct: UInt8? = nil,
        cacheResetCount: UInt64 = 0,
        costUsd: Double = 0,
        cacheSavingsUsd: Double = 0,
        costIsOfficial: Bool = false
    ) {
        self.turns = turns
        self.steps = steps
        self.modelDurationMs = modelDurationMs
        self.toolDurationMs = toolDurationMs
        self.activeGenerationMs = activeGenerationMs
        self.ttftSumMs = ttftSumMs
        self.ttftSamples = ttftSamples
        self.outputTps = outputTps
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.cacheHitPct = cacheHitPct
        self.latestCacheHitPct = latestCacheHitPct
        self.cacheResetCount = cacheResetCount
        self.costUsd = costUsd
        self.cacheSavingsUsd = cacheSavingsUsd
        self.costIsOfficial = costIsOfficial
    }
}

public struct OrbitSessionTelemetryInput: Equatable, Hashable, Sendable {
    public let lastTurn: OrbitTurnTelemetryInput?
    public let sessionUsage: OrbitSessionUsageInput
    public let sessionStats: OrbitSessionStatsInput?

    public init(
        lastTurn: OrbitTurnTelemetryInput?,
        sessionUsage: OrbitSessionUsageInput,
        sessionStats: OrbitSessionStatsInput?
    ) {
        self.lastTurn = lastTurn
        self.sessionUsage = sessionUsage
        self.sessionStats = sessionStats
    }
}

public struct OrbitNormalizedSessionStats: Equatable, Hashable, Sendable {
    public let turns: UInt64
    public let steps: UInt64
    public let modelDurationMs: UInt64
    public let toolDurationMs: UInt64
    public let activeGenerationMs: UInt64
    public let ttftSumMs: UInt64
    public let ttftSamples: UInt64
    public let outputTps: Double?
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let cacheReadTokens: UInt64
    public let cacheWriteTokens: UInt64
    public let cacheHitPct: Int?
    public let latestCacheHitPct: Int?
    public let cacheResetCount: UInt64
    public let costUsd: Double
    public let cacheSavingsUsd: Double
    public let costIsOfficial: Bool
}

public enum OrbitComposerTelemetryLogic {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let integerFormatterLock = NSLock()
    private static let integerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    public static func resolveDensityTier(forWidth width: Double) -> OrbitFooterDensityTier {
        if !width.isFinite || width <= 0 || width >= 560 {
            return .full
        }
        if width >= 440 {
            return .medium
        }
        return .compact
    }

    public static func formatTpsLabel(_ tps: Double?, isEstimated: Bool = false) -> String? {
        guard let tps, tps.isFinite, tps > 0 else { return nil }
        let formatted: String = tps < 10
            ? String(format: "%.1f", locale: posixLocale, tps)
            : "\(Int(tps.rounded()))"
        return "\(isEstimated ? "~" : "")\(formatted) tok/s"
    }

    public static func formatTtftLabel(_ ttftMs: Double?) -> String? {
        guard let ttftMs, ttftMs.isFinite, ttftMs > 0 else { return nil }
        if ttftMs < 1000 {
            return "\(Int(ttftMs.rounded()))ms"
        }
        if ttftMs < 10_000 {
            return String(format: "%.1fs", locale: posixLocale, ttftMs / 1000.0)
        }
        return "\(Int((ttftMs / 1000.0).rounded()))s"
    }

    public static func formatCompactTokens(_ tokens: UInt64) -> String {
        if tokens == 0 { return "0" }
        if tokens >= 10_000_000 {
            return "\(Int((Double(tokens) / 1_000_000.0).rounded()))M"
        }
        if tokens >= 1_000_000 {
            return String(format: "%.1fM", locale: posixLocale, Double(tokens) / 1_000_000.0)
        }
        if tokens >= 100_000 {
            return "\(Int((Double(tokens) / 1_000.0).rounded()))k"
        }
        if tokens >= 1_000 {
            return String(format: "%.1fk", locale: posixLocale, Double(tokens) / 1_000.0)
        }
        return "\(tokens)"
    }

    public static func formatExactTokens(_ tokens: UInt64) -> String {
        if tokens == 0 { return "0" }
        integerFormatterLock.lock()
        let formatted = integerFormatter.string(from: NSNumber(value: tokens))
        integerFormatterLock.unlock()
        return formatted ?? "\(tokens)"
    }

    public static func computeTotalTokens(
        input: UInt64,
        output: UInt64,
        cacheRead: UInt64,
        cacheWrite: UInt64 = 0
    ) -> UInt64 {
        let s1 = input.addingReportingOverflow(output)
        let r1 = s1.overflow ? UInt64.max : s1.partialValue
        let s2 = r1.addingReportingOverflow(cacheRead)
        let r2 = s2.overflow ? UInt64.max : s2.partialValue
        let s3 = r2.addingReportingOverflow(cacheWrite)
        return s3.overflow ? UInt64.max : s3.partialValue
    }

    public static func computeCacheHitPercent(
        input: UInt64,
        cacheRead: UInt64,
        cacheWrite: UInt64 = 0
    ) -> Int? {
        guard cacheRead > 0 else { return nil }
        let denom = Double(input) + Double(cacheWrite) + Double(cacheRead)
        guard denom > 0 else { return nil }
        let pct = Int(((Double(cacheRead) / denom) * 100.0).rounded())
        return min(100, max(0, pct))
    }

    public static func computeAverageTtftMs(
        ttftSumMs: UInt64,
        ttftSamples: UInt64,
        fallbackTtftMs: UInt64? = nil
    ) -> Double? {
        if ttftSumMs > 0 && ttftSamples > 0 {
            return Double(ttftSumMs) / Double(ttftSamples)
        }
        if let fallback = fallbackTtftMs, fallback > 0 {
            return Double(fallback)
        }
        return nil
    }

    public static func formatCostUsd(_ usd: Double?) -> String? {
        guard let usd, usd.isFinite, usd > 0 else { return nil }
        if usd < 0.01 {
            return String(format: "$%.3f", locale: posixLocale, usd)
        }
        if usd < 10 {
            return String(format: "$%.2f", locale: posixLocale, usd)
        }
        return String(format: "$%.1f", locale: posixLocale, usd)
    }

    public static func splitDurationParts(_ ms: Double?) -> OrbitDurationParts? {
        guard let ms, ms.isFinite, ms > 0 else { return nil }
        if ms < 100 {
            return .ms(Int(ms.rounded()))
        }
        let totalSec = ms / 1000.0
        if totalSec < 60 {
            let sec: String = totalSec < 10
                ? String(format: "%.1f", locale: posixLocale, totalSec)
                : "\(Int(totalSec.rounded()))"
            if sec == "60" {
                return .minSec(mins: 1, secs: 0)
            }
            return .sec(sec)
        }
        let roundedSec = Int(totalSec.rounded())
        if roundedSec < 3600 {
            return .minSec(mins: roundedSec / 60, secs: roundedSec % 60)
        }
        let roundedMins = Int((totalSec / 60.0).rounded())
        return .hourMin(hours: roundedMins / 60, mins: roundedMins % 60)
    }

    public static func resolveEffectiveSessionStats(
        _ snapshot: OrbitSessionTelemetryInput?
    ) -> OrbitNormalizedSessionStats? {
        guard let snapshot else { return nil }
        let turn = snapshot.lastTurn
        let usage = snapshot.sessionUsage
        let raw = snapshot.sessionStats

        func cleanDouble(_ v: Double) -> Double {
            (v.isFinite && v >= 0) ? v : 0
        }
        func clampPct(_ v: UInt8?) -> Int? {
            guard let v else { return nil }
            return min(100, max(0, Int(v)))
        }
        func fallbackLatestPct() -> Int? {
            guard let turn, !turn.isEstimated else { return nil }
            if let explicit = clampPct(turn.lastCallCacheHitPct) {
                return explicit
            }
            return computeCacheHitPercent(
                input: turn.inputTokens,
                cacheRead: turn.cacheReadTokens,
                cacheWrite: turn.cacheWriteTokens
            )
        }

        if let raw {
            let costUsd = cleanDouble(raw.costUsd)
            let hasData = raw.turns > 0
                || raw.steps > 0
                || raw.inputTokens > 0
                || raw.outputTokens > 0
                || raw.cacheReadTokens > 0
                || raw.cacheWriteTokens > 0
                || costUsd > 0
                || raw.modelDurationMs > 0
                || raw.toolDurationMs > 0
            if hasData {
                let effectiveTps: Double? = {
                    if let t = raw.outputTps, t.isFinite, t > 0 { return t }
                    if let t = turn?.outputTps, t.isFinite, t > 0 { return t }
                    return nil
                }()
                let cacheHit = clampPct(raw.cacheHitPct)
                    ?? computeCacheHitPercent(
                        input: raw.inputTokens,
                        cacheRead: raw.cacheReadTokens,
                        cacheWrite: raw.cacheWriteTokens
                    )
                let latestCacheHit = clampPct(raw.latestCacheHitPct) ?? fallbackLatestPct()
                return OrbitNormalizedSessionStats(
                    turns: raw.turns,
                    steps: raw.steps,
                    modelDurationMs: raw.modelDurationMs,
                    toolDurationMs: raw.toolDurationMs,
                    activeGenerationMs: raw.activeGenerationMs,
                    ttftSumMs: raw.ttftSumMs,
                    ttftSamples: raw.ttftSamples,
                    outputTps: effectiveTps,
                    inputTokens: raw.inputTokens,
                    outputTokens: raw.outputTokens,
                    cacheReadTokens: raw.cacheReadTokens,
                    cacheWriteTokens: raw.cacheWriteTokens,
                    cacheHitPct: cacheHit,
                    latestCacheHitPct: latestCacheHit,
                    cacheResetCount: raw.cacheResetCount,
                    costUsd: costUsd,
                    cacheSavingsUsd: cleanDouble(raw.cacheSavingsUsd),
                    costIsOfficial: raw.costIsOfficial
                )
            }
        }

        let turns: UInt64 = usage.turns > 0 ? usage.turns : (turn != nil ? 1 : 0)
        let inputTokens = usage.inputTokens > 0 ? usage.inputTokens : (turn?.inputTokens ?? 0)
        let outputTokens = usage.outputTokens > 0 ? usage.outputTokens : (turn?.outputTokens ?? 0)
        let cacheReadTokens = usage.cacheReadTokens > 0 ? usage.cacheReadTokens : (turn?.cacheReadTokens ?? 0)
        let cacheWriteTokens = usage.cacheWriteTokens > 0 ? usage.cacheWriteTokens : (turn?.cacheWriteTokens ?? 0)
        let usageCost = cleanDouble(usage.estimatedCostUsd)
        let turnCost = cleanDouble(turn?.estimatedCostUsd ?? 0)
        let costUsd = usageCost > 0 ? usageCost : turnCost

        if turns == 0 && inputTokens == 0 && outputTokens == 0 && costUsd == 0 && turn == nil {
            return nil
        }

        let modelDur = (turn?.modelDurationMs ?? 0) > 0 ? (turn?.modelDurationMs ?? 0) : (turn?.activeGenerationMs ?? 0)
        let ttftSum = (turn?.ttftSumMs ?? 0) > 0 ? (turn?.ttftSumMs ?? 0) : (turn?.ttftMs ?? 0)
        let ttftSamples: UInt64 = {
            if let samples = turn?.ttftSamples, samples > 0 { return UInt64(samples) }
            if let single = turn?.ttftMs, single > 0 { return 1 }
            return 0
        }()
        let tps: Double? = {
            if let t = turn?.outputTps, t.isFinite, t > 0 { return t }
            return nil
        }()

        return OrbitNormalizedSessionStats(
            turns: turns,
            steps: UInt64(turn?.steps ?? 0),
            modelDurationMs: modelDur,
            toolDurationMs: turn?.toolDurationMs ?? 0,
            activeGenerationMs: turn?.activeGenerationMs ?? 0,
            ttftSumMs: ttftSum,
            ttftSamples: ttftSamples,
            outputTps: tps,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            cacheHitPct: computeCacheHitPercent(
                input: inputTokens,
                cacheRead: cacheReadTokens,
                cacheWrite: cacheWriteTokens
            ),
            latestCacheHitPct: fallbackLatestPct(),
            cacheResetCount: UInt64(turn?.cacheResetCount ?? 0),
            costUsd: costUsd,
            cacheSavingsUsd: cleanDouble(usage.cacheSavingsUsd),
            costIsOfficial: turn?.costIsOfficial ?? false
        )
    }
}
