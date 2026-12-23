import SwiftUI

struct OrbitSettingsUsageQuotasPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette

    private struct Scope: Equatable {
        let hostId: String
        let rootEpoch: UInt64
        let hostEpoch: UInt64
        let days: UInt32
    }

    private struct MemoizedProjections {
        let partitionedQuotas: OrbitPartitionedQuotasProjection
        let spendOverview: OrbitSpendOverviewProjection?
        let breakdownRows: [OrbitUsageBreakdownRowProjection]
    }

    @State private var selectedDays: UInt32 = 7
    @State private var breakdownKind: OrbitUsageBreakdownKind = .provider
    @State private var breakdownExpanded: Bool = false
    @State private var snapshot: FfiUsageInsightsSnapshot? = nil
    @State private var cachedProjections: MemoizedProjections = MemoizedProjections(
        partitionedQuotas: OrbitUsageQuotasLogic.projectQuotas([], forecasts: []),
        spendOverview: nil,
        breakdownRows: []
    )
    @State private var loading: Bool = false
    @State private var errorText: String? = nil
    @State private var scopeNonce: UInt64 = 0

    private static let defaultVisibleBreakdownRows = 5
    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)
    private static let quotaInsets = EdgeInsets(top: OrbitSpacing.md, leading: OrbitSpacing.lg, bottom: OrbitSpacing.md, trailing: OrbitSpacing.lg)

    private var currentScope: Scope {
        Scope(hostId: hostId, rootEpoch: rootEpoch, hostEpoch: store.hostSelectionEpoch, days: selectedDays)
    }

    private var quotas: [FfiProviderQuota] {
        guard !hostId.isEmpty else { return store.currentHostDetail?.quotas ?? [] }
        return store.hostDetailsByHostId[hostId]?.quotas
            ?? (hostId == store.selectedHostId ? store.currentHostDetail?.quotas : nil)
            ?? []
    }

    private var quotasFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(quotas.count)
        for q in quotas {
            hasher.combine(q.provider)
            hasher.combine(q.status)
            hasher.combine(q.accountSlotId)
            hasher.combine(q.accountLabel)
            hasher.combine(q.creditsRemaining)
            hasher.combine(q.error)
            hasher.combine(q.windows.count)
            for w in q.windows {
                hasher.combine(w.label)
                hasher.combine(w.usedPercent)
                hasher.combine(w.resetsAtRfc3339)
                hasher.combine(w.unknown)
            }
        }
        return hasher.finalize()
    }

    private func computeProjections() -> MemoizedProjections {
        let quotaInputs: [OrbitQuotaSnapshotInput] = quotas.map { q in
            OrbitQuotaSnapshotInput(
                providerSlug: Self.providerSlug(q.provider),
                providerLabel: q.providerLabel,
                status: Self.mapQuotaStatus(q.status),
                accountSlotId: q.accountSlotId,
                accountLabel: q.accountLabel,
                windows: q.windows.map { w in
                    OrbitQuotaWindowInput(
                        label: w.label,
                        usedPercent: Double(w.usedPercent),
                        resetsAtRfc3339: w.resetsAtRfc3339,
                        unknown: w.unknown
                    )
                },
                creditsRemaining: q.creditsRemaining,
                error: q.error
            )
        }
        let forecastInputs: [OrbitQuotaForecastInput] = (snapshot?.forecasts ?? []).map { fc in
            OrbitQuotaForecastInput(
                providerSlug: fc.provider,
                accountSlotId: fc.accountSlotId,
                windowLabel: fc.windowLabel,
                burnRatePctPerHour: fc.burnRatePctPerHour,
                estimatedDepletionSecs: fc.estimatedDepletionSecs,
                likelyToExhaustBeforeReset: fc.likelyToExhaustBeforeReset
            )
        }
        let projectedQuotas = OrbitUsageQuotasLogic.projectQuotas(quotaInputs, forecasts: forecastInputs)

        let overview: OrbitSpendOverviewProjection?
        let breakdown: [OrbitUsageBreakdownRowProjection]
        if let snap = snapshot {
            let totalTokens = snap.totalInputTokens &+ snap.totalOutputTokens &+ snap.totalCacheReadTokens &+ snap.totalCacheWriteTokens
            let dailyInputs = snap.daily.map { OrbitUsageDailyInput(costUsd: $0.costUsd, turns: $0.turns) }
            overview = OrbitUsageQuotasLogic.buildSpendOverview(
                totalCostUsd: snap.totalCostUsd,
                totalCacheSavingsUsd: snap.totalCacheSavingsUsd,
                totalTokens: totalTokens,
                totalTurns: snap.totalTurns,
                daily: dailyInputs,
                selectedDays: selectedDays,
                hasBreakdownItems: !snap.byModel.isEmpty || !snap.byProject.isEmpty
            )
            let models = snap.byModel.map { m in
                OrbitUsageModelInput(
                    providerSlug: m.provider,
                    model: m.model,
                    totalTokens: m.inputTokens &+ m.outputTokens &+ m.cacheReadTokens &+ m.cacheWriteTokens,
                    costUsd: m.costUsd,
                    turns: m.turns
                )
            }
            let projects = snap.byProject.map { p in
                OrbitUsageProjectInput(
                    workspaceCwd: p.workspaceCwd,
                    totalTokens: p.totalTokens,
                    costUsd: p.costUsd,
                    turns: p.turns
                )
            }
            breakdown = OrbitUsageQuotasLogic.buildBreakdownRows(models: models, projects: projects, view: breakdownKind)
        } else {
            overview = nil
            breakdown = []
        }

        return MemoizedProjections(
            partitionedQuotas: projectedQuotas,
            spendOverview: overview,
            breakdownRows: breakdown
        )
    }

    private func rebuildCachedProjections() {
        cachedProjections = computeProjections()
    }

    var body: some View {
        let scope = currentScope
        let projectedQuotas = cachedProjections.partitionedQuotas
        let hasQuotas = !projectedQuotas.active.isEmpty || !projectedQuotas.errors.isEmpty
        let overview = cachedProjections.spendOverview
        let allBreakdown = cachedProjections.breakdownRows
        let visibleBreakdown = breakdownExpanded
            ? allBreakdown
            : Array(allBreakdown.prefix(Self.defaultVisibleBreakdownRows))
        let hiddenBreakdownCount = max(0, allBreakdown.count - Self.defaultVisibleBreakdownRows)
        let hasAnyBreakdownData = snapshot.map { !$0.byModel.isEmpty || !$0.byProject.isEmpty } ?? false

        List {
            if hostId.isEmpty {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "chart.bar",
                        title: OrbitL10n.tr("No Host Selected"),
                        subtitle: OrbitL10n.tr("Pair or select a host to inspect usage insights and quotas.")
                    )
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else {
                // Section 1: Subscription Quotas (top priority, deterministic multi-account order)
                if hasQuotas {
                    quotasSection(projectedQuotas)
                }

                // Section 2: Spend + 7D/30D period selector + Unified Breakdown
                Section {
                    Picker(OrbitL10n.tr("Usage Period"), selection: $selectedDays) {
                        Text(OrbitL10n.tr("7 Days")).tag(UInt32(7))
                        Text(OrbitL10n.tr("30 Days")).tag(UInt32(30))
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .onChange(of: selectedDays) {
                        breakdownExpanded = false
                        OrbitHaptics.trigger(.selection)
                    }
                    .orbitSettingsFocusHighlight("usage_quotas", activeFocusKey: focusKey)
                    .orbitSubpageClearRow()

                    if loading && overview == nil {
                        OrbitSubpageLoadingRow()
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    } else if let err = errorText, !err.isEmpty {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    } else if let overview {
                        spendOverviewRow(overview)
                            .orbitSubpageRowSurface(palette, insets: Self.quotaInsets)

                        if hasAnyBreakdownData {
                            Picker(OrbitL10n.tr("Breakdown"), selection: $breakdownKind) {
                                Text(OrbitL10n.tr("Provider")).tag(OrbitUsageBreakdownKind.provider)
                                Text(OrbitL10n.tr("Model")).tag(OrbitUsageBreakdownKind.model)
                                Text(OrbitL10n.tr("Project")).tag(OrbitUsageBreakdownKind.project)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .onChange(of: breakdownKind) {
                                breakdownExpanded = false
                                rebuildCachedProjections()
                                OrbitHaptics.trigger(.selection)
                            }
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                            ForEach(visibleBreakdown) { row in
                                breakdownRowView(row)
                                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                            }

                            if hiddenBreakdownCount > 0 {
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    breakdownExpanded.toggle()
                                } label: {
                                    HStack {
                                        Spacer()
                                        Text(
                                            breakdownExpanded
                                                ? OrbitL10n.tr("Show fewer")
                                                : OrbitL10n.fmt("Show %d more", hiddenBreakdownCount)
                                        )
                                        .font(OrbitTypography.meta(.medium))
                                        .foregroundStyle(palette.fgSecondary)
                                        Spacer()
                                    }
                                    .frame(minHeight: 32)
                                }
                                .buttonStyle(.plain)
                                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                            }
                        }
                    }
                } header: {
                    OrbitSubpageSectionHeader(title: OrbitL10n.tr("Spend"))
                } footer: {
                    if !hasQuotas && !loading {
                        Text(OrbitL10n.tr("No active subscription quotas on this host."))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await loadUsage()
            }
        }
        .navigationTitle(OrbitL10n.tr("Usage & Quotas"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scope) {
            scopeNonce &+= 1
            snapshot = nil
            breakdownExpanded = false
            errorText = nil
            loading = false
            rebuildCachedProjections()
            await loadUsage()
        }
        .onChange(of: quotasFingerprint) {
            rebuildCachedProjections()
        }
        .onDisappear {
            scopeNonce &+= 1
            loading = false
        }
    }

    private func quotasSection(_ projected: OrbitPartitionedQuotasProjection) -> some View {
        Section {
            ForEach(projected.active) { quota in
                quotaBlock(quota)
                    .orbitSubpageRowSurface(palette, insets: Self.quotaInsets)
            }
            ForEach(projected.errors) { errQuota in
                quotaErrorBlock(errQuota)
                    .orbitSubpageRowSurface(palette, insets: Self.quotaInsets)
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Subscription Quotas"))
        }
    }

    private func slotBadge(_ isDefault: Bool, _ slotId: String) -> some View {
        Text(isDefault ? OrbitL10n.tr("Default") : slotId)
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .fixedSize()
    }

    private func quotaBlock(_ quota: OrbitProviderQuotaProjection) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitProviderIcon(provider: Self.providerKind(from: quota.providerSlug), size: 16)
                    .accessibilityHidden(true)
                Text(quota.providerLabel)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .fixedSize()
                if quota.showSlotBadge {
                    slotBadge(quota.isDefaultSlot, quota.slotBadgeText)
                }
                if let account = quota.accountLabel, !account.isEmpty {
                    Text(account)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: OrbitSpacing.xs)
                if let credits = quota.creditsText {
                    Text(credits)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .monospacedDigit()
                        .fixedSize()
                }
            }

            ForEach(quota.windowGroups) { group in
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    if let heading = group.groupHeading, !heading.isEmpty {
                        Text(heading)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                    ForEach(group.windows) { win in
                        quotaWindowBar(win)
                    }
                }
            }
        }
    }

    private func quotaErrorBlock(_ errQuota: OrbitQuotaErrorProjection) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitProviderIcon(provider: Self.providerKind(from: errQuota.providerSlug), size: 16)
                    .accessibilityHidden(true)
                Text(errQuota.providerLabel)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .fixedSize()
                if errQuota.showSlotBadge {
                    slotBadge(errQuota.isDefaultSlot, errQuota.slotBadgeText)
                }
                if let account = errQuota.accountLabel, !account.isEmpty {
                    Text(account)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: OrbitSpacing.xs)
            }
            Text(Self.localizedErrorSummary(errQuota.errorCategory))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.warning)
        }
        .accessibilityElement(children: .combine)
    }

    private func quotaWindowBar(_ window: OrbitQuotaWindowProjection) -> some View {
        let displayLabel = Self.localizedWindowLabel(window.kind, fallback: window.fallbackLabel)
        let textColor: Color = {
            if window.isUnknown { return palette.fgMuted }
            if window.remainingPercent <= 10 { return palette.danger }
            if window.remainingPercent <= 25 { return palette.warning }
            return palette.fgPrimary
        }()
        let barColor: Color = {
            if window.isUnknown { return palette.fgMuted }
            if window.remainingPercent <= 10 { return palette.danger }
            if window.remainingPercent <= 25 { return palette.warning }
            return palette.fgSecondary
        }()
        let percentText = window.isUnknown
            ? "—"
            : OrbitL10n.fmt("%d%% left", window.remainingPercentRounded)
        let resetText = OrbitFormatters.resetCountdown(rfc3339: window.resetsAtRfc3339)
        let paceText = window.paceDurationText.map { OrbitL10n.fmt("~%@ at current pace", $0) }
        let accessibilitySummary = [percentText, resetText, paceText]
            .compactMap { $0 }
            .joined(separator: ", ")

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: OrbitSpacing.sm) {
                Text(displayLabel)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2)
                Spacer(minLength: OrbitSpacing.xs)
                Text(percentText)
                    .font(OrbitTypography.code(.medium))
                    .foregroundStyle(textColor)
                    .monospacedDigit()
                    .fixedSize()
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.subtleFill)
                        .frame(height: 4)
                    if !window.isUnknown && window.remainingPercent > 0 {
                        Capsule()
                            .fill(barColor)
                            .frame(
                                width: max(4, geo.size.width * CGFloat(window.remainingPercent / 100.0)),
                                height: 4
                            )
                    }
                }
            }
            .frame(height: 4)
            .accessibilityHidden(true)

            if resetText != nil || paceText != nil {
                HStack(spacing: OrbitSpacing.xs) {
                    if let reset = resetText {
                        Text(reset)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    if resetText != nil && paceText != nil {
                        Text("·")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    if let pace = paceText {
                        if window.paceLikelyExhaust {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 6, height: 6)
                        }
                        Text(pace)
                            .font(OrbitTypography.meta(window.paceLikelyExhaust ? .medium : .regular))
                            .foregroundStyle(window.paceLikelyExhaust ? palette.warning : palette.fgMuted)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(displayLabel)
        .accessibilityValue(accessibilitySummary)
    }

    private func spendOverviewRow(_ overview: OrbitSpendOverviewProjection) -> some View {
        Group {
            if !overview.hasActivity {
                Text(OrbitL10n.tr("No recorded usage in this period."))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgMuted)
            } else {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.sm) {
                        Text(overview.totalCostText)
                            .font(.system(size: 22, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .monospacedDigit()
                        if let perDay = overview.perActiveDayText {
                            Text(OrbitL10n.fmt("%@/day", perDay))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()
                        }
                    }
                    HStack(spacing: OrbitSpacing.xs) {
                        Text("\(overview.totalTokensCompact) · \(turnsLabel(overview.totalTurns))")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                        if let saved = overview.cacheSavingsText {
                            Text("·")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                            Text(OrbitL10n.fmt("Saved %@", saved))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.direct)
                                .monospacedDigit()
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func breakdownRowView(_ row: OrbitUsageBreakdownRowProjection) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            if let slug = row.providerSlug {
                OrbitProviderIcon(provider: Self.providerKind(from: slug), size: 15)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "folder")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 15, height: 15)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(row.label)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: OrbitSpacing.xs)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.subtleFill)
                            .frame(width: 48, height: 3.5)
                        Capsule()
                            .fill(palette.fgSecondary)
                            .frame(width: max(row.barFraction > 0 ? 3.5 : 0, 48 * CGFloat(row.barFraction)), height: 3.5)
                    }
                    .accessibilityHidden(true)
                    Text(row.valueText)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .monospacedDigit()
                        .fixedSize()
                }
                HStack(spacing: OrbitSpacing.sm) {
                    Text("\(row.compactTokens) · \(turnsLabel(row.turns))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer(minLength: OrbitSpacing.xs)
                    Text(row.shareText)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .fixedSize()
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func turnsLabel(_ count: UInt32) -> String {
        count == 1
            ? OrbitL10n.fmt("%llu turn", UInt64(count))
            : OrbitL10n.fmt("%llu turns", UInt64(count))
    }

    private static func mapQuotaStatus(_ status: FfiQuotaProbeStatus) -> OrbitQuotaProbeStatusKind {
        switch status {
        case .ready: return .ready
        case .unauthenticated: return .unauthenticated
        case .unsupportedAuth: return .unsupportedAuth
        case .error: return .error
        }
    }

    private static func providerSlug(_ kind: FfiProviderKind) -> String {
        switch kind {
        case .claudeCode: return "claude_code"
        case .codex: return "codex"
        case .antigravity: return "antigravity"
        case .geminiCli: return "gemini_cli"
        case .openCode: return "open_code"
        case .cursorAgent: return "cursor_agent"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral_vibe"
        case .augment: return "augment"
        case .dsh: return "dsh"
        case .acp: return "acp"
        }
    }

    private static func providerKind(from slug: String) -> FfiProviderKind {
        switch slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude_code", "claude": return .claudeCode
        case "codex": return .codex
        case "antigravity", "agy": return .antigravity
        case "gemini_cli", "gemini": return .geminiCli
        case "open_code", "opencode": return .openCode
        case "cursor_agent", "cursor": return .cursorAgent
        case "copilot": return .copilot
        case "goose": return .goose
        case "pi": return .pi
        case "kimi": return .kimi
        case "cline": return .cline
        case "mistral_vibe": return .mistralVibe
        case "augment": return .augment
        case "dsh": return .dsh
        default: return .acp
        }
    }

    private static func localizedWindowLabel(_ kind: OrbitQuotaWindowKind, fallback: String) -> String {
        switch kind {
        case .fiveHour: return OrbitL10n.tr("5-hour limit")
        case .weekly: return OrbitL10n.tr("Weekly limit")
        case .weeklyOpus: return OrbitL10n.tr("Opus weekly limit")
        case .rateLimit: return OrbitL10n.tr("Rate limit")
        case .custom: return fallback
        }
    }

    private static func localizedErrorSummary(_ category: OrbitQuotaErrorCategory) -> String {
        switch category {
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

    @MainActor
    private func loadUsage() async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        let days = selectedDays
        loading = true
        defer {
            if scopeNonce == capturedNonce {
                loading = false
            }
        }
        errorText = nil

        _ = await store.runScopedCoreRpc(hostId: target) { core, hid in
            core.refreshQuotas(hostId: hid)
        }
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        let outcome = await store.fetchUsageInsights(hostId: target, days: days)
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        store.reloadHostDetail(target)

        switch outcome {
        case let .success(snap):
            snapshot = snap
            rebuildCachedProjections()
        case .stale:
            break
        case let .failure(msg):
            errorText = msg
            rebuildCachedProjections()
        }
    }
}
