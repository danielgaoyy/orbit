import Charts
import Foundation
import SwiftUI

// MARK: - Usage KPI Tile, Quota Provider Card & Swift Charts Spend Analytics

struct OrbitSettingsUsageBreakdownDimension: Identifiable, Equatable, Hashable {
    enum Kind: String, CaseIterable {
        case provider
        case model
        case project
    }

    let kind: Kind
    var id: String { kind.rawValue }
    var title: String {
        switch kind {
        case .provider: return OrbitL10n.tr("Provider")
        case .model: return OrbitL10n.tr("Model")
        case .project: return OrbitL10n.tr("Project")
        }
    }
}

struct OrbitSettingsSpendChartRow: Identifiable, Equatable {
    let id: String
    let label: String
    let subtitle: String?
    let costUsd: Double
    let tokens: UInt64
    let turns: UInt32
    let sharePct: Double
}

struct OrbitSettingsUsageKpiTile: View {
    let title: String
    let value: String
    let tone: OrbitSettingsBadgeTone

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        OrbitMacSurfaceCard(cornerRadius: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Text(value)
                    .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private var valueColor: Color {
        switch tone {
        case .success: return palette.direct
        case .warning: return palette.warning
        case .danger: return palette.danger
        case .info, .relay, .neutral: return palette.fgPrimary
        }
    }
}

struct OrbitSettingsQuotaProviderCard: View {
    let quota: FfiProviderQuota
    let forecasts: [FfiQuotaDepletionForecast]
    var showSlotBadge: Bool = false
    var slotBadgeText: String? = nil
    let onRetry: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    private var providerSlug: String {
        OrbitSettingsProviderCatalog.providerSlug(quota.provider)
    }

    private var windowGroups: [OrbitQuotaWindowGroup] {
        let records = quota.windows.map { w in
            let resetMs = OrbitSettingsFormatters.parseIso8601Date(w.resetsAtRfc3339).map {
                Int64($0.timeIntervalSince1970 * 1000.0)
            }
            return OrbitQuotaWindowRecord(
                label: w.label,
                usedPercent: Double(w.usedPercent),
                unknown: w.unknown,
                resetsAtMs: resetMs
            )
        }
        return OrbitAccountsQuotaLogic.groupQuotaWindows(provider: providerSlug, windows: records)
    }

    var body: some View {
        let _ = l10n.revision

        OrbitMacSurfaceCard(cornerRadius: 11) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    OrbitProviderIcon(provider: quota.provider, size: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(quota.providerLabel)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            if showSlotBadge, let badge = slotBadgeText, !badge.isEmpty {
                                OrbitSettingsStatusBadge(text: badge, tone: .neutral)
                            }
                        }
                        if let label = quota.accountLabel, !label.isEmpty {
                            Text(label)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    OrbitSettingsStatusBadge(text: statusLabel, tone: statusTone)
                }

                if let err = quota.error, !err.isEmpty {
                    HStack(spacing: 8) {
                        Text(localizedErrorSummary(for: err))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.danger)
                            .lineLimit(2)
                            .help(err)
                        Spacer()
                        Button(OrbitL10n.tr("Retry"), action: onRetry)
                            .controlSize(.mini)
                    }
                } else {
                    ForEach(Array(windowGroups.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 7) {
                            if let groupName = group.group {
                                Text(groupName)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            ForEach(Array(group.windows.enumerated()), id: \.offset) { _, parsed in
                                quotaWindowBar(parsed: parsed)
                            }
                        }
                    }
                }

                if let credits = quota.creditsRemaining {
                    OrbitMacHairline()
                    HStack {
                        Text(OrbitL10n.tr("Credits Remaining"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                        Text(OrbitSettingsFormatters.formatUsd(credits))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                    }
                }
            }
            .padding(12)
        }
    }

    private func quotaWindowBar(parsed: OrbitParsedQuotaWindow) -> some View {
        let used = max(0.0, min(100.0, parsed.window.usedPercent))
        let remaining = max(0.0, min(100.0, 100.0 - used))
        let matchingFfi = quota.windows.first(where: { $0.label == parsed.rawLabel })
        let resetCountdown = OrbitSettingsFormatters.formatResetCountdown(matchingFfi?.resetsAtRfc3339)
        let forecast = resolveForecast(parsed: parsed, resetRfc3339: matchingFfi?.resetsAtRfc3339)
        let barColor: Color = {
            if parsed.window.unknown { return palette.fgMuted }
            if remaining <= 10 { return palette.danger }
            if remaining <= 25 { return palette.warning }
            return palette.direct
        }()

        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(parsed.fallbackLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Spacer()
                Text(parsed.window.unknown ? "—" : OrbitL10n.fmt("%d%% left", Int(remaining.rounded())))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(barColor)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.subtleFill)
                    if !parsed.window.unknown && Int(remaining.rounded()) > 0 {
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(4, geo.size.width * CGFloat(remaining / 100.0)))
                    }
                }
            }
            .frame(height: 5)

            HStack(spacing: 6) {
                if let resetCountdown {
                    Text(resetCountdown)
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                if let forecast, forecast.willDepleteBeforeReset {
                    Text(
                        OrbitL10n.fmt(
                            "Depletes ~%@",
                            OrbitSettingsFormatters.formatHours(forecast.estimatedHoursUntilDepletion)
                        )
                    )
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.warning)
                }
            }
        }
    }

    private func resolveForecast(
        parsed: OrbitParsedQuotaWindow,
        resetRfc3339: String?
    ) -> OrbitDepletionForecast? {
        if let server = forecasts.first(where: {
            $0.provider == providerSlug
                && $0.windowLabel.lowercased() == parsed.rawLabel.lowercased()
                && ($0.accountSlotId == quota.accountSlotId || $0.accountSlotId == nil)
        }) {
            return OrbitDepletionForecast(
                remainingPercent: server.remainingPercent,
                burnRatePercentPerHour: server.burnRatePctPerHour,
                estimatedHoursUntilDepletion: Double(server.estimatedDepletionSecs ?? 0) / 3600.0,
                willDepleteBeforeReset: server.likelyToExhaustBeforeReset
            )
        }
        guard !parsed.window.unknown,
              parsed.window.usedPercent > 0,
              let resetDate = OrbitSettingsFormatters.parseIso8601Date(resetRfc3339) else {
            return nil
        }
        let resetsInHours = resetDate.timeIntervalSinceNow / 3600.0
        let totalWindowHours: Double = OrbitAccountsQuotaLogic.isWeeklyQuotaWindow(parsed.window) ? 168.0 : 5.0
        let elapsedHours = max(0.25, totalWindowHours - max(0, resetsInHours))
        return OrbitAccountsQuotaLogic.estimateDepletionForecast(
            usedPercent: parsed.window.usedPercent,
            elapsedHours: elapsedHours,
            resetsInHours: resetsInHours > 0 ? resetsInHours : nil
        )
    }

    private var statusLabel: String {
        switch quota.status {
        case .ready: return OrbitL10n.tr("Live")
        case .unauthenticated: return OrbitL10n.tr("Signed Out")
        case .unsupportedAuth: return OrbitL10n.tr("API Key")
        case .error: return OrbitL10n.tr("Error")
        }
    }

    private var statusTone: OrbitSettingsBadgeTone {
        switch quota.status {
        case .ready: return .success
        case .unauthenticated, .unsupportedAuth: return .neutral
        case .error: return .danger
        }
    }

    private func localizedErrorSummary(for rawError: String) -> String {
        switch OrbitUsageQuotasLogic.resolveErrorCategory(rawError) {
        case .authExpired:
            return OrbitL10n.tr("Authentication expired — sign in again on this host.")
        case .rateLimited:
            return OrbitL10n.tr("Rate limited while checking quota.")
        case .timeout:
            return OrbitL10n.tr("Timed out checking quota.")
        case .busy:
            return OrbitL10n.tr("Another quota check is already running.")
        case .unavailable:
            return OrbitL10n.tr("Quota service temporarily unavailable.")
        case .generic:
            return OrbitL10n.tr("Unable to check quota right now.")
        }
    }
}

struct OrbitSettingsSpendAnalyticsSectionContent: View {
    let insights: FfiUsageInsightsSnapshot?
    @Binding var selectedDays: Int
    @Binding var breakdownDimension: OrbitSettingsUsageBreakdownDimension.Kind
    @Binding var showAllBreakdownRows: Bool

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision

        HStack(spacing: 12) {
            Picker(OrbitL10n.tr("Range"), selection: $selectedDays) {
                Text(OrbitL10n.tr("7 Days")).tag(7)
                Text(OrbitL10n.tr("30 Days")).tag(30)
                Text(OrbitL10n.tr("90 Days")).tag(90)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)

            Spacer()

            if let insights {
                let activeDays = max(1, insights.daily.filter { $0.costUsd > 0 || $0.turns > 0 }.count)
                let avgPerActiveDay = insights.totalCostUsd / Double(activeDays)
                Text(OrbitL10n.fmt("Avg %@/active day", OrbitSettingsFormatters.formatUsd(avgPerActiveDay)))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }

        if let insights {
            let totalTokens = insights.totalInputTokens
                + insights.totalOutputTokens
                + insights.totalCacheReadTokens
                + insights.totalCacheWriteTokens
            OrbitMacAdaptiveGridLayout(
                minItemWidth: 110,
                maxColumns: 4,
                horizontalSpacing: 10,
                verticalSpacing: 10
            ) {
                OrbitSettingsUsageKpiTile(
                    title: OrbitL10n.tr("Total Spend"),
                    value: OrbitSettingsFormatters.formatUsd(insights.totalCostUsd),
                    tone: .neutral
                )
                OrbitSettingsUsageKpiTile(
                    title: OrbitL10n.tr("Cache Savings"),
                    value: OrbitSettingsFormatters.formatUsd(insights.totalCacheSavingsUsd),
                    tone: .success
                )
                OrbitSettingsUsageKpiTile(
                    title: OrbitL10n.tr("Total Tokens"),
                    value: OrbitSettingsFormatters.formatTokens(totalTokens),
                    tone: .neutral
                )
                OrbitSettingsUsageKpiTile(
                    title: OrbitL10n.tr("Turns"),
                    value: "\(insights.totalTurns)",
                    tone: .neutral
                )
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 8) {
                Text(OrbitL10n.tr("Daily Spend"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                let dailyPoints = parseDailyChartPoints(insights.daily)
                if dailyPoints.isEmpty {
                    Text(OrbitL10n.tr("No daily usage recorded in this window."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    Chart(dailyPoints) { point in
                        AreaMark(
                            x: .value(OrbitL10n.tr("Date"), point.date, unit: .day),
                            y: .value(OrbitL10n.tr("Spend (USD)"), point.costUsd)
                        )
                        .interpolationMethod(.monotone)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [palette.fgSecondary.opacity(0.22), palette.fgSecondary.opacity(0.02)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        LineMark(
                            x: .value(OrbitL10n.tr("Date"), point.date, unit: .day),
                            y: .value(OrbitL10n.tr("Spend (USD)"), point.costUsd)
                        )
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                        .foregroundStyle(palette.fgPrimary)
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(palette.hairline)
                            AxisValueLabel {
                                if let d = value.as(Double.self) {
                                    Text(OrbitSettingsFormatters.formatUsd(d))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                }
                            }
                        }
                    }
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: min(7, max(2, dailyPoints.count)))) { _ in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(palette.hairline)
                            AxisTick(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(palette.hairline)
                            AxisValueLabel(format: .dateTime.month(.twoDigits).day(.twoDigits))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    .frame(height: 168)
                }
            }
            .padding(.vertical, 6)

            let dimObj = OrbitSettingsUsageBreakdownDimension(kind: breakdownDimension)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(OrbitL10n.tr("Spend Breakdown"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer()
                    Picker("", selection: $breakdownDimension) {
                        ForEach(OrbitSettingsUsageBreakdownDimension.Kind.allCases, id: \.self) { kind in
                            Text(OrbitSettingsUsageBreakdownDimension(kind: kind).title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 250)
                }

                let rows = computeBreakdownRows(from: insights, dimension: breakdownDimension)
                if rows.isEmpty {
                    Text(OrbitL10n.tr("No spend breakdown data available."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    let chartRows = Array(rows.prefix(6))
                    let labelById = Dictionary(uniqueKeysWithValues: chartRows.map { ($0.id, $0.label) })
                    Chart(chartRows) { row in
                        BarMark(
                            x: .value(OrbitL10n.tr("Spend"), row.costUsd),
                            y: .value(dimObj.title, row.id)
                        )
                        .cornerRadius(4)
                        .foregroundStyle(palette.fgSecondary.opacity(0.72))
                        .annotation(position: .trailing, alignment: .leading, spacing: 6) {
                            Text(OrbitSettingsFormatters.formatUsd(row.costUsd))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                        }
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis {
                        AxisMarks { value in
                            AxisValueLabel {
                                if let rowId = value.as(String.self) {
                                    Text(labelById[rowId] ?? rowId)
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    .frame(height: CGFloat(max(84, chartRows.count * 28)))

                    let visibleRows = showAllBreakdownRows ? rows : Array(rows.prefix(6))
                    VStack(spacing: 6) {
                        ForEach(visibleRows) { row in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(row.label)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    if let sub = row.subtitle, !sub.isEmpty {
                                        Text(sub)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Text("\(OrbitSettingsFormatters.formatTokens(row.tokens)) tok · \(row.turns)t")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(String(format: "%.0f%%", row.sharePct))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 34, alignment: .trailing)
                                Text(OrbitSettingsFormatters.formatUsd(row.costUsd))
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .frame(width: 66, alignment: .trailing)
                            }
                        }
                    }
                    if rows.count > 6 {
                        Button(showAllBreakdownRows ? OrbitL10n.tr("Show Less") : OrbitL10n.fmt("Show All (%d)", rows.count)) {
                            withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                                showAllBreakdownRows.toggle()
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(.vertical, 4)
        } else {
            Text(OrbitL10n.tr("Loading usage analytics…"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private struct DailySpendChartPoint: Identifiable {
        let id: String
        let date: Date
        let costUsd: Double
    }

    private static let gregorianCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return cal
    }()

    private func parseDailyChartPoints(_ points: [FfiUsageDailyPoint]) -> [DailySpendChartPoint] {
        points.compactMap { point in
            let parts = point.date.split(separator: "-")
            guard parts.count >= 3,
                  let year = Int(parts[0]),
                  let month = Int(parts[1]),
                  let day = Int(parts[2].prefix(2)) else {
                return nil
            }
            var comps = DateComponents()
            comps.year = year
            comps.month = month
            comps.day = day
            comps.hour = 12
            guard let parsedDate = Self.gregorianCalendar.date(from: comps) else {
                return nil
            }
            return DailySpendChartPoint(id: point.date, date: parsedDate, costUsd: point.costUsd)
        }
        .sorted { $0.date < $1.date }
    }

    private func computeBreakdownRows(
        from insights: FfiUsageInsightsSnapshot,
        dimension: OrbitSettingsUsageBreakdownDimension.Kind
    ) -> [OrbitSettingsSpendChartRow] {
        let total = max(insights.totalCostUsd, 0.000001)
        switch dimension {
        case .provider:
            var agg: [String: (cost: Double, tokens: UInt64, turns: UInt32)] = [:]
            for item in insights.byModel {
                let key = item.provider.isEmpty ? "unknown" : item.provider
                let tok = item.inputTokens + item.outputTokens + item.cacheReadTokens + item.cacheWriteTokens
                let prev = agg[key] ?? (0, 0, 0)
                agg[key] = (prev.cost + item.costUsd, prev.tokens + tok, prev.turns + item.turns)
            }
            return agg.map { key, val in
                OrbitSettingsSpendChartRow(
                    id: "prov:\(key)",
                    label: OrbitSettingsProviderCatalog.providerLabel(key),
                    subtitle: nil,
                    costUsd: val.cost,
                    tokens: val.tokens,
                    turns: val.turns,
                    sharePct: (val.cost / total) * 100.0
                )
            }
            .sorted { $0.costUsd > $1.costUsd }

        case .model:
            return insights.byModel.map { item in
                let tok = item.inputTokens + item.outputTokens + item.cacheReadTokens + item.cacheWriteTokens
                return OrbitSettingsSpendChartRow(
                    id: "model:\(item.provider)::\(item.model)",
                    label: item.model.isEmpty ? OrbitL10n.tr("Default Model") : item.model,
                    subtitle: OrbitSettingsProviderCatalog.providerLabel(item.provider),
                    costUsd: item.costUsd,
                    tokens: tok,
                    turns: item.turns,
                    sharePct: (item.costUsd / total) * 100.0
                )
            }
            .sorted { $0.costUsd > $1.costUsd }

        case .project:
            return insights.byProject.map { item in
                let base = OrbitPathLogic.basename(item.workspaceCwd)
                return OrbitSettingsSpendChartRow(
                    id: "proj:\(item.workspaceCwd)",
                    label: base.isEmpty ? item.workspaceCwd : base,
                    subtitle: OrbitPathLogic.compactPath(item.workspaceCwd),
                    costUsd: item.costUsd,
                    tokens: item.totalTokens,
                    turns: item.turns,
                    sharePct: (item.costUsd / total) * 100.0
                )
            }
            .sorted { $0.costUsd > $1.costUsd }
        }
    }
}
