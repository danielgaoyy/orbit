import Foundation
import OrbitAppleLogic
import XCTest

final class OrbitComposerTelemetryLogicTests: XCTestCase {
    func testComposerFooterMetricsPrefsDefaultsAndPartialDecoding() throws {
        let defaults = OrbitComposerFooterMetricsPrefs.defaults
        XCTAssertTrue(defaults.enabled)
        XCTAssertTrue(defaults.tps)
        XCTAssertTrue(defaults.ttft)
        XCTAssertTrue(defaults.tokens)
        XCTAssertTrue(defaults.cache)
        XCTAssertTrue(defaults.cost)
        XCTAssertFalse(defaults.isCustomized)
        XCTAssertTrue(defaults.anyMetricEnabled)

        // Legacy or partial JSON cleanly inherits defaults for missing fields
        let partialJson = Data(#"{"enabled":true,"ttft":false}"#.utf8)
        let decoded = try JSONDecoder().decode(OrbitComposerFooterMetricsPrefs.self, from: partialJson)
        XCTAssertTrue(decoded.enabled)
        XCTAssertFalse(decoded.ttft)
        XCTAssertTrue(decoded.tps)
        XCTAssertTrue(decoded.tokens)
        XCTAssertTrue(decoded.cache)
        XCTAssertTrue(decoded.cost)
        XCTAssertTrue(decoded.isCustomized)
    }

    func testFormattingHelpersAndDensityTiers() {
        XCTAssertEqual(OrbitComposerTelemetryLogic.resolveDensityTier(forWidth: 0), .full)
        XCTAssertEqual(OrbitComposerTelemetryLogic.resolveDensityTier(forWidth: 600), .full)
        XCTAssertEqual(OrbitComposerTelemetryLogic.resolveDensityTier(forWidth: 500), .medium)
        XCTAssertEqual(OrbitComposerTelemetryLogic.resolveDensityTier(forWidth: 400), .compact)

        XCTAssertEqual(OrbitComposerTelemetryLogic.formatTpsLabel(74.4, isEstimated: true), "~74 tok/s")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatTpsLabel(8.26, isEstimated: false), "8.3 tok/s")
        XCTAssertNil(OrbitComposerTelemetryLogic.formatTpsLabel(0))

        XCTAssertEqual(OrbitComposerTelemetryLogic.formatTtftLabel(820), "820ms")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatTtftLabel(1240), "1.2s")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatTtftLabel(12_400), "12s")
        XCTAssertNil(OrbitComposerTelemetryLogic.formatTtftLabel(0))

        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCompactTokens(0), "0")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCompactTokens(842), "842")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCompactTokens(1_240), "1.2k")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCompactTokens(148_200), "148k")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCompactTokens(2_840_000), "2.8M")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCompactTokens(12_400_000), "12M")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatExactTokens(2_796_541), "2,796,541")

        XCTAssertEqual(OrbitComposerTelemetryLogic.computeCacheHitPercent(input: 200, cacheRead: 800), 80)
        XCTAssertNil(OrbitComposerTelemetryLogic.computeCacheHitPercent(input: 200, cacheRead: 0))

        XCTAssertEqual(
            OrbitComposerTelemetryLogic.computeAverageTtftMs(ttftSumMs: 3600, ttftSamples: 3, fallbackTtftMs: 500),
            1200
        )
        XCTAssertEqual(
            OrbitComposerTelemetryLogic.computeAverageTtftMs(ttftSumMs: 0, ttftSamples: 0, fallbackTtftMs: 850),
            850
        )

        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCostUsd(0.0042), "$0.004")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCostUsd(0.144), "$0.14")
        XCTAssertEqual(OrbitComposerTelemetryLogic.formatCostUsd(12.44), "$12.4")
        XCTAssertNil(OrbitComposerTelemetryLogic.formatCostUsd(0))

        XCTAssertEqual(OrbitComposerTelemetryLogic.splitDurationParts(85), .ms(85))
        XCTAssertEqual(OrbitComposerTelemetryLogic.splitDurationParts(4200), .sec("4.2"))
        XCTAssertEqual(OrbitComposerTelemetryLogic.splitDurationParts(59_990), .minSec(mins: 1, secs: 0))
        XCTAssertEqual(OrbitComposerTelemetryLogic.splitDurationParts(74_000), .minSec(mins: 1, secs: 14))
        XCTAssertEqual(OrbitComposerTelemetryLogic.splitDurationParts(4_200_000), .hourMin(hours: 1, mins: 10))
    }

    func testResolveEffectiveSessionStatsModernAndLegacyFallback() {
        let modern = OrbitSessionTelemetryInput(
            lastTurn: OrbitTurnTelemetryInput(outputTps: 62.0, ttftMs: 900, isStreaming: false),
            sessionUsage: OrbitSessionUsageInput(turns: 2, inputTokens: 1000, outputTokens: 500),
            sessionStats: OrbitSessionStatsInput(
                turns: 3,
                steps: 7,
                modelDurationMs: 12_400,
                toolDurationMs: 3_200,
                ttftSumMs: 4_500,
                ttftSamples: 3,
                outputTps: 71.2,
                inputTokens: 4_000,
                outputTokens: 1_200,
                cacheReadTokens: 16_000,
                cacheWriteTokens: 0,
                cacheHitPct: 80,
                latestCacheHitPct: 92,
                cacheResetCount: 1,
                costUsd: 0.24,
                cacheSavingsUsd: 0.12,
                costIsOfficial: true
            )
        )
        let resolvedModern = OrbitComposerTelemetryLogic.resolveEffectiveSessionStats(modern)
        XCTAssertEqual(resolvedModern?.turns, 3)
        XCTAssertEqual(resolvedModern?.steps, 7)
        XCTAssertEqual(resolvedModern?.outputTps, 71.2)
        XCTAssertEqual(resolvedModern?.cacheHitPct, 80)
        XCTAssertEqual(resolvedModern?.latestCacheHitPct, 92)
        XCTAssertEqual(resolvedModern?.cacheResetCount, 1)
        XCTAssertEqual(resolvedModern?.costIsOfficial, true)

        let legacy = OrbitSessionTelemetryInput(
            lastTurn: OrbitTurnTelemetryInput(
                outputTps: 55.0,
                ttftMs: 740,
                activeGenerationMs: 2500,
                steps: 2,
                inputTokens: 200,
                outputTokens: 400,
                cacheReadTokens: 800,
                estimatedCostUsd: 0.05
            ),
            sessionUsage: OrbitSessionUsageInput(
                turns: 2,
                inputTokens: 500,
                outputTokens: 900,
                cacheReadTokens: 1500,
                estimatedCostUsd: 0.11,
                cacheSavingsUsd: 0.04
            ),
            sessionStats: OrbitSessionStatsInput()
        )
        let resolvedLegacy = OrbitComposerTelemetryLogic.resolveEffectiveSessionStats(legacy)
        XCTAssertEqual(resolvedLegacy?.turns, 2)
        XCTAssertEqual(resolvedLegacy?.steps, 2)
        XCTAssertEqual(resolvedLegacy?.ttftSumMs, 740)
        XCTAssertEqual(resolvedLegacy?.ttftSamples, 1)
        XCTAssertEqual(resolvedLegacy?.outputTps, 55.0)
        XCTAssertEqual(resolvedLegacy?.cacheHitPct, 75)
        XCTAssertEqual(resolvedLegacy?.latestCacheHitPct, 80)
        XCTAssertEqual(resolvedLegacy?.costUsd, 0.11)
    }
}
