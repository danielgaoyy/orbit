import OrbitAppleDesign
import OrbitAppleLogic
import OrbitCoreFFI
import SwiftUI

// MARK: - Native macOS Composer Telemetry Footer Bar (TTFT, Speed tok/s, Tokens, Cache Hit, Cost)

/// Frameless, canvas-integrated telemetry strip positioned directly below the floating Liquid Glass
/// Composer pill. Mirrors Desktop's `ComposerTelemetryPill` with native macOS popovers and inline
/// display toggles (plus master toggle in Settings -> Appearance -> Composer Stats Bar).
/// Collapses cleanly to `0pt` when disabled, on draft sessions, or before telemetry arrives.
struct OrbitMacComposerTelemetryFooterView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String
    let agentId: String
    let model: String?
    let latestSeq: UInt64
    let isForegroundRunning: Bool
    let isAwaitingPermission: Bool
    let densityTier: OrbitFooterDensityTier

    private enum ActivePanel: Equatable {
        case stats
        case tokens
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activePanel: ActivePanel? = nil
    @State private var hoveredPanel: ActivePanel? = nil

    private var scopeKey: String {
        "\(hostId)::\(agentId)"
    }

    private var isValidScope: Bool {
        !hostId.isEmpty && !agentId.isEmpty && !agentId.hasPrefix("opt_")
    }

    private var isHostOnline: Bool {
        guard let host = store.fleet.hosts.first(where: { $0.hostId == hostId }) else { return false }
        return host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
    }

    private var refreshKey: String {
        // Skip `latestSeq` during active streaming so bursty token updates never cancel `.task(id:)`;
        // live streaming snapshots arrive via `drainPendingTimelineInvalidationsLoop` cached reads.
        let effectiveSeq = isForegroundRunning ? 0 : latestSeq
        let phase = isForegroundRunning ? "run" : (isAwaitingPermission ? "wait" : "idle")
        return "\(scopeKey)::\(phase)::\(model ?? "")::\(effectiveSeq)::\(isHostOnline)"
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let prefs = preferences.composerFooterMetrics

        if !prefs.enabled || !isValidScope {
            EmptyView()
        } else {
            let snapshot = store.sessionTelemetryByScopeKey[scopeKey]
            let mapped = snapshot.map(Self.mapSnapshot)
            let stats = OrbitComposerTelemetryLogic.resolveEffectiveSessionStats(mapped)
            let turn = snapshot?.lastTurn
            let isStreaming = turn?.isStreaming ?? false

            let effectiveTps = stats?.outputTps ?? turn?.outputTps
            let isEstimatedTps = isStreaming && (turn?.isEstimated ?? false)
            let tpsInlineStr = OrbitComposerTelemetryLogic.formatTpsLabel(effectiveTps, isEstimated: isEstimatedTps)
            let tpsPopoverStr = OrbitComposerTelemetryLogic.formatTpsLabel(effectiveTps, isEstimated: false)

            let avgTtftMs = stats.flatMap {
                OrbitComposerTelemetryLogic.computeAverageTtftMs(
                    ttftSumMs: $0.ttftSumMs,
                    ttftSamples: $0.ttftSamples,
                    fallbackTtftMs: turn?.ttftMs
                )
            }
            let avgTtftShortStr = OrbitComposerTelemetryLogic.formatTtftLabel(avgTtftMs)
            let roundsStepsHeader = stats.flatMap { Self.formatRoundsSteps(turns: $0.turns, steps: $0.steps) }

            let statsSummary = Self.buildStatsSummary(
                stats: stats,
                densityTier: densityTier,
                roundsStepsHeader: roundsStepsHeader,
                prefs: prefs,
                tpsInlineStr: tpsInlineStr,
                avgTtftShortStr: avgTtftShortStr
            )

            let totalTokens: UInt64 = stats.map {
                OrbitComposerTelemetryLogic.computeTotalTokens(
                    input: $0.inputTokens,
                    output: $0.outputTokens,
                    cacheRead: $0.cacheReadTokens,
                    cacheWrite: $0.cacheWriteTokens
                )
            } ?? 0
            let cacheHitPct: Int? = stats.flatMap {
                $0.cacheHitPct ?? OrbitComposerTelemetryLogic.computeCacheHitPercent(
                    input: $0.inputTokens,
                    cacheRead: $0.cacheReadTokens,
                    cacheWrite: $0.cacheWriteTokens
                )
            }
            let latestCacheHitPct = stats?.latestCacheHitPct
            let showLatestCacheHit: Bool = {
                guard let stats, let latest = latestCacheHitPct else { return false }
                return stats.steps > 1 || stats.turns > 1 || latest != cacheHitPct
            }()
            let costStr = stats.flatMap { OrbitComposerTelemetryLogic.formatCostUsd($0.costUsd) }
            let savingsStr = stats.flatMap { OrbitComposerTelemetryLogic.formatCostUsd($0.cacheSavingsUsd) }

            let tokensSummary = Self.buildTokensSummary(
                stats: stats,
                totalTokens: totalTokens,
                costStr: costStr,
                cacheHitPct: cacheHitPct,
                prefs: prefs,
                densityTier: densityTier
            )

            let showTokensPill = stats != nil && !tokensSummary.isEmpty
            let showStatsPill = stats != nil && (!statsSummary.isEmpty || (!prefs.anyMetricEnabled && !showTokensPill))

            Group {
                if let stats, showStatsPill || showTokensPill {
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)

                        if showStatsPill {
                            statsPillButton(
                                stats: stats,
                                summary: statsSummary,
                                roundsStepsHeader: roundsStepsHeader,
                                avgTtftMs: avgTtftMs,
                                tpsPopoverStr: tpsPopoverStr,
                                isStreaming: isStreaming,
                                isEstimatedTps: isEstimatedTps
                            )
                        }

                        if showTokensPill {
                            tokensPillButton(
                                stats: stats,
                                summary: tokensSummary,
                                totalTokens: totalTokens,
                                cacheHitPct: cacheHitPct,
                                latestCacheHitPct: latestCacheHitPct,
                                showLatestCacheHit: showLatestCacheHit,
                                costStr: costStr,
                                savingsStr: savingsStr
                            )
                        }
                    }
                    .padding(.top, 5)
                    .padding(.horizontal, 8)
                } else {
                    // Concrete zero-size anchor so `.task(id:)` always mounts and hydrates telemetry
                    // even before the first snapshot arrives.
                    Color.clear
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                }
            }
            .task(id: refreshKey) {
                let isFirstForScope = store.sessionTelemetryByScopeKey[scopeKey] == nil
                if !isFirstForScope && !isForegroundRunning {
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    guard !Task.isCancelled else { return }
                }
                await store.refreshSessionTelemetry(hostId: hostId, agentId: agentId)
            }
            .onChange(of: scopeKey) { _, _ in
                activePanel = nil
                hoveredPanel = nil
            }
            .onChange(of: showStatsPill) { _, visible in
                if !visible && activePanel == .stats {
                    activePanel = nil
                }
            }
            .onChange(of: showTokensPill) { _, visible in
                if !visible && activePanel == .tokens {
                    activePanel = nil
                }
            }
        }
    }

    // MARK: - Session Stats Pill & Popover

    private func statsPillButton(
        stats: OrbitNormalizedSessionStats,
        summary: String,
        roundsStepsHeader: String?,
        avgTtftMs: Double?,
        tpsPopoverStr: String?,
        isStreaming: Bool,
        isEstimatedTps: Bool
    ) -> some View {
        let isOpen = activePanel == .stats
        let isHovered = hoveredPanel == .stats
        let modelDurationStr = Self.formatLocalizedDuration(Double(stats.modelDurationMs)) ?? "—"
        let toolDurationStr = Self.formatLocalizedDuration(Double(stats.toolDurationMs)) ?? "—"
        let avgTtftDurationStr = Self.formatLocalizedDuration(avgTtftMs) ?? "—"
        let speedValueStr: String = {
            guard let tpsPopoverStr else { return "—" }
            return isEstimatedTps
                ? OrbitL10n.fmt("%@ (est.)", tpsPopoverStr)
                : tpsPopoverStr
        }()

        return Button {
            activePanel = isOpen ? nil : .stats
            if activePanel == .stats {
                Task { @MainActor in
                    await store.refreshSessionTelemetry(hostId: hostId, agentId: agentId)
                }
            }
        } label: {
            HStack(spacing: 5) {
                if isStreaming {
                    Circle()
                        .fill(palette.direct.opacity(0.85))
                        .frame(width: 5, height: 5)
                }
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 11, weight: .medium))
                if !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            .foregroundStyle((isOpen || isHovered) ? palette.fgPrimary : palette.fgMuted)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isOpen ? palette.recessed : (isHovered ? palette.recessed.opacity(0.7) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredPanel = hovering ? .stats : (hoveredPanel == .stats ? nil : hoveredPanel)
        }
        .help(OrbitL10n.tr("Session Stats"))
        .accessibilityLabel(
            summary.isEmpty
                ? OrbitL10n.tr("Session Stats")
                : "\(OrbitL10n.tr("Session Stats")): \(summary)"
        )
        .popover(
            isPresented: Binding(
                get: { activePanel == .stats },
                set: { next in
                    if !next && activePanel == .stats {
                        activePanel = nil
                    }
                }
            ),
            arrowEdge: .top
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Session Stats"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if isStreaming {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(palette.direct)
                                .frame(width: 5, height: 5)
                            Text(OrbitL10n.tr("Live"))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.recessed, in: Capsule())
                    }
                    Spacer(minLength: 6)
                    if let roundsStepsHeader {
                        Text(roundsStepsHeader)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgPrimary)
                    }
                }

                OrbitMacHairline()

                VStack(spacing: 4) {
                    telemetryKvRow(label: OrbitL10n.tr("Model Time"), value: modelDurationStr)
                    telemetryKvRow(label: OrbitL10n.tr("Tool Time"), value: toolDurationStr)
                    telemetryKvRow(label: OrbitL10n.tr("Avg TTFT"), value: avgTtftDurationStr)
                    telemetryKvRow(label: OrbitL10n.tr("Output Speed"), value: speedValueStr)
                }

                customizerSection
            }
            .padding(12)
            .frame(width: 280)
            .environment(\.orbitPalette, palette)
        }
    }

    // MARK: - Token Usage & Cost Pill & Popover

    private func tokensPillButton(
        stats: OrbitNormalizedSessionStats,
        summary: String,
        totalTokens: UInt64,
        cacheHitPct: Int?,
        latestCacheHitPct: Int?,
        showLatestCacheHit: Bool,
        costStr: String?,
        savingsStr: String?
    ) -> some View {
        let isOpen = activePanel == .tokens
        let isHovered = hoveredPanel == .tokens

        return Button {
            activePanel = isOpen ? nil : .tokens
            if activePanel == .tokens {
                Task { @MainActor in
                    await store.refreshSessionTelemetry(hostId: hostId, agentId: agentId)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "cylinder.split.1x2")
                    .font(.system(size: 10.5, weight: .medium))
                Text(summary)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle((isOpen || isHovered) ? palette.fgPrimary : palette.fgMuted)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isOpen ? palette.recessed : (isHovered ? palette.recessed.opacity(0.7) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredPanel = hovering ? .tokens : (hoveredPanel == .tokens ? nil : hoveredPanel)
        }
        .help(OrbitL10n.tr("Token Usage"))
        .accessibilityLabel("\(OrbitL10n.tr("Token Usage")): \(summary)")
        .popover(
            isPresented: Binding(
                get: { activePanel == .tokens },
                set: { next in
                    if !next && activePanel == .tokens {
                        activePanel = nil
                    }
                }
            ),
            arrowEdge: .top
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "cylinder.split.1x2")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Token Usage"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text("\(OrbitComposerTelemetryLogic.formatExactTokens(totalTokens)) tok")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgPrimary)
                }

                OrbitMacHairline()

                VStack(spacing: 4) {
                    if let cacheHitPct {
                        telemetryKvRow(label: OrbitL10n.tr("Cache Hit Rate"), value: "\(cacheHitPct)%")
                    }
                    if showLatestCacheHit, let latestCacheHitPct {
                        telemetryKvRow(label: OrbitL10n.tr("Latest Call Cache Hit"), value: "\(latestCacheHitPct)%")
                    }
                    if stats.cacheResetCount > 0 {
                        telemetryKvRow(
                            label: OrbitL10n.tr("Cache Resets"),
                            value: "\(stats.cacheResetCount)",
                            valueColor: palette.warning
                        )
                    }
                    telemetryKvRow(
                        label: OrbitL10n.tr("Uncached Input"),
                        value: "\(OrbitComposerTelemetryLogic.formatExactTokens(stats.inputTokens)) tok"
                    )
                    if stats.cacheReadTokens > 0 || stats.cacheWriteTokens > 0 {
                        telemetryKvRow(
                            label: OrbitL10n.tr("Cache Read"),
                            value: "\(OrbitComposerTelemetryLogic.formatExactTokens(stats.cacheReadTokens)) tok"
                        )
                    }
                    if stats.cacheWriteTokens > 0 {
                        telemetryKvRow(
                            label: OrbitL10n.tr("Cache Write"),
                            value: "\(OrbitComposerTelemetryLogic.formatExactTokens(stats.cacheWriteTokens)) tok"
                        )
                    }
                    telemetryKvRow(
                        label: OrbitL10n.tr("Output Tokens"),
                        value: "\(OrbitComposerTelemetryLogic.formatExactTokens(stats.outputTokens)) tok"
                    )
                }

                if costStr != nil || savingsStr != nil {
                    OrbitMacHairline()
                    VStack(spacing: 4) {
                        if let costStr {
                            telemetryKvRow(
                                label: stats.costIsOfficial
                                    ? OrbitL10n.tr("Official Cost")
                                    : OrbitL10n.tr("Est. Cost"),
                                value: "\(stats.costIsOfficial ? "" : "≈ ")\(costStr)"
                            )
                        }
                        if let savingsStr {
                            telemetryKvRow(
                                label: OrbitL10n.tr("Cache Savings"),
                                value: savingsStr
                            )
                        }
                    }
                }

                customizerSection
            }
            .padding(12)
            .frame(width: 280)
            .environment(\.orbitPalette, palette)
        }
    }

    // MARK: - Inline Metric Toggles & Quick Hide

    private var customizerSection: some View {
        let prefs = preferences.composerFooterMetrics
        return VStack(alignment: .leading, spacing: 7) {
            OrbitMacHairline()
            HStack(spacing: 6) {
                Text(OrbitL10n.tr("Footer Display"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
                    .textCase(.uppercase)
                Spacer(minLength: 4)
                if prefs.isCustomized {
                    Button(OrbitL10n.tr("Reset")) {
                        preferences.resetComposerFooterMetrics()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                }
                Button(OrbitL10n.tr("Hide Bar")) {
                    activePanel = nil
                    var next = preferences.composerFooterMetrics
                    next.enabled = false
                    preferences.composerFooterMetrics = next
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
            }

            HStack(spacing: 5) {
                metricToggleChip(
                    label: "tok/s",
                    isOn: Binding(
                        get: { preferences.composerFooterMetrics.tps },
                        set: { preferences.composerFooterMetrics.tps = $0 }
                    )
                )
                metricToggleChip(
                    label: "TTFT",
                    isOn: Binding(
                        get: { preferences.composerFooterMetrics.ttft },
                        set: { preferences.composerFooterMetrics.ttft = $0 }
                    )
                )
                metricToggleChip(
                    label: OrbitL10n.tr("Tokens"),
                    isOn: Binding(
                        get: { preferences.composerFooterMetrics.tokens },
                        set: { preferences.composerFooterMetrics.tokens = $0 }
                    )
                )
                metricToggleChip(
                    label: OrbitL10n.tr("Cache"),
                    isOn: Binding(
                        get: { preferences.composerFooterMetrics.cache },
                        set: { preferences.composerFooterMetrics.cache = $0 }
                    )
                )
                metricToggleChip(
                    label: OrbitL10n.tr("Cost"),
                    isOn: Binding(
                        get: { preferences.composerFooterMetrics.cost },
                        set: { preferences.composerFooterMetrics.cost = $0 }
                    )
                )
            }
        }
    }

    private func metricToggleChip(label: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(label)
                .font(.system(size: 10.5, weight: isOn.wrappedValue ? .semibold : .regular))
                .foregroundStyle(isOn.wrappedValue ? palette.fgPrimary : palette.fgFaint)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isOn.wrappedValue ? palette.recessed : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            isOn.wrappedValue ? palette.borderDefault : palette.hairline,
                            lineWidth: 0.5
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func telemetryKvRow(
        label: String,
        value: String,
        valueColor: Color? = nil
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(value)
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(valueColor ?? palette.fgPrimary)
                .lineLimit(1)
        }
    }

    // MARK: - Mapping & Formatting Helpers

    private static func mapSnapshot(_ ffi: FfiSessionTelemetrySnapshot) -> OrbitSessionTelemetryInput {
        let lastTurn = ffi.lastTurn.map { t in
            OrbitTurnTelemetryInput(
                outputTps: t.outputTps,
                ttftMs: t.ttftMs,
                activeGenerationMs: t.activeGenerationMs,
                totalDurationMs: t.totalDurationMs,
                steps: t.steps,
                modelDurationMs: t.modelDurationMs,
                toolDurationMs: t.toolDurationMs,
                ttftSumMs: t.ttftSumMs,
                ttftSamples: t.ttftSamples,
                inputTokens: t.inputTokens,
                outputTokens: t.outputTokens,
                cacheReadTokens: t.cacheReadTokens,
                cacheWriteTokens: t.cacheWriteTokens,
                lastCallCacheHitPct: t.lastCallCacheHitPct,
                cacheResetCount: t.cacheResetCount,
                estimatedCostUsd: t.estimatedCostUsd,
                costIsOfficial: t.costIsOfficial,
                isStreaming: t.isStreaming,
                isEstimated: t.isEstimated
            )
        }
        let usage = OrbitSessionUsageInput(
            turns: ffi.sessionUsage.turns,
            inputTokens: ffi.sessionUsage.inputTokens,
            outputTokens: ffi.sessionUsage.outputTokens,
            cacheReadTokens: ffi.sessionUsage.cacheReadTokens,
            cacheWriteTokens: ffi.sessionUsage.cacheWriteTokens,
            estimatedCostUsd: ffi.sessionUsage.estimatedCostUsd,
            cacheSavingsUsd: ffi.sessionUsage.cacheSavingsUsd
        )
        let s = ffi.sessionStats
        let stats = OrbitSessionStatsInput(
            turns: s.turns,
            steps: s.steps,
            modelDurationMs: s.modelDurationMs,
            toolDurationMs: s.toolDurationMs,
            activeGenerationMs: s.activeGenerationMs,
            ttftSumMs: s.ttftSumMs,
            ttftSamples: s.ttftSamples,
            outputTps: s.outputTps,
            inputTokens: s.inputTokens,
            outputTokens: s.outputTokens,
            cacheReadTokens: s.cacheReadTokens,
            cacheWriteTokens: s.cacheWriteTokens,
            cacheHitPct: s.cacheHitPct,
            latestCacheHitPct: s.latestCacheHitPct,
            cacheResetCount: s.cacheResetCount,
            costUsd: s.costUsd,
            cacheSavingsUsd: s.cacheSavingsUsd,
            costIsOfficial: s.costIsOfficial
        )
        return OrbitSessionTelemetryInput(
            lastTurn: lastTurn,
            sessionUsage: usage,
            sessionStats: stats
        )
    }

    private static func formatLocalizedDuration(_ ms: Double?) -> String? {
        guard let parts = OrbitComposerTelemetryLogic.splitDurationParts(ms) else { return nil }
        switch parts {
        case let .ms(val):
            return "\(val)ms"
        case let .sec(sec):
            return "\(sec)s"
        case let .minSec(mins, secs):
            return "\(mins)m \(secs)s"
        case let .hourMin(hours, mins):
            return "\(hours)h \(mins)m"
        }
    }

    private static func formatRoundsSteps(turns: UInt64, steps: UInt64) -> String? {
        guard turns > 0 || steps > 0 else { return nil }
        let effectiveTurns = turns > 0 ? turns : 1
        let turnsLabel = effectiveTurns == 1
            ? OrbitL10n.tr("1 turn")
            : OrbitL10n.fmt("%lld turns", Int64(effectiveTurns))
        guard steps > 0 else { return turnsLabel }
        let stepsLabel = steps == 1
            ? OrbitL10n.tr("1 step")
            : OrbitL10n.fmt("%lld steps", Int64(steps))
        return "\(turnsLabel) · \(stepsLabel)"
    }

    private static func buildStatsSummary(
        stats: OrbitNormalizedSessionStats?,
        densityTier: OrbitFooterDensityTier,
        roundsStepsHeader: String?,
        prefs: OrbitComposerFooterMetricsPrefs,
        tpsInlineStr: String?,
        avgTtftShortStr: String?
    ) -> String {
        guard stats != nil else { return "" }
        var parts: [String] = []
        if densityTier == .full, let roundsStepsHeader, (prefs.tps || prefs.ttft) {
            parts.append(roundsStepsHeader)
        }
        if prefs.tps, let tpsInlineStr {
            parts.append(tpsInlineStr)
        }
        if prefs.ttft, let avgTtftShortStr, (densityTier == .full || parts.isEmpty) {
            parts.append("TTFT \(avgTtftShortStr)")
        }
        if densityTier == .medium || densityTier == .compact {
            return parts.prefix(1).joined(separator: " · ")
        }
        return parts.joined(separator: " · ")
    }

    private static func buildTokensSummary(
        stats: OrbitNormalizedSessionStats?,
        totalTokens: UInt64,
        costStr: String?,
        cacheHitPct: Int?,
        prefs: OrbitComposerFooterMetricsPrefs,
        densityTier: OrbitFooterDensityTier
    ) -> String {
        guard let stats, totalTokens > 0 || costStr != nil else { return "" }
        var parts: [String] = []
        if prefs.tokens && totalTokens > 0 {
            let compact = OrbitComposerTelemetryLogic.formatCompactTokens(totalTokens)
            parts.append(densityTier == .full ? "\(compact) tok" : compact)
        }
        if prefs.cache, let cacheHitPct, densityTier != .compact {
            parts.append(
                densityTier == .full
                    ? OrbitL10n.fmt("%d%% cache", cacheHitPct)
                    : "\(cacheHitPct)%"
            )
        }
        if prefs.cost, let costStr, densityTier != .compact {
            parts.append("\(stats.costIsOfficial ? "" : "≈ ")\(costStr)")
        }
        if densityTier == .compact {
            return parts.prefix(1).joined(separator: " · ")
        }
        if densityTier == .medium {
            return parts.prefix(2).joined(separator: " · ")
        }
        return parts.joined(separator: " · ")
    }
}
