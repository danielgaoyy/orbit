import OrbitAppleDesign
import OrbitAppleLogic
import OrbitCoreFFI
import SwiftUI

// MARK: - Scheme A: Sidebar Footer Circular Liquid Glass Quota Pill & Header-Free Breakdown Popover

struct OrbitMacSidebarQuotaSummary: Equatable {
    let minRemainingPercent: Double
    let tier: OrbitOccupancyTier
    let hasKnownWindow: Bool

    static func resolve(
        from quotas: [FfiProviderQuota],
        activeProvider: FfiProviderKind? = nil,
        activeModel: String? = nil
    ) -> OrbitMacSidebarQuotaSummary {
        // Multi-account & model-pool aware:
        // 1. Evaluate each ready account slot via `OrbitAccountsQuotaLogic.resolvePoolAwareQuotaSelection`
        //    so exhausting one model pool (e.g., Antigravity Claude/GPT or Claude Code Opus) never
        //    marks an account 0% while its active/other pool (e.g., Gemini or general 5h/7d) is healthy.
        // 2. For each provider, take the BEST (highest) remaining % across all signed-in accounts so
        //    one exhausted account never triggers a red alarm while another account still has quota.
        // 3. When the active conversation's provider has live quota snapshots, reflect that active
        //    provider's multi-account availability directly (only turning red when ALL accounts for
        //    that provider/model pool are <= 10%). Otherwise fall back across all signed-in providers
        //    and only raise `.critical` (red) when EVERY signed-in provider is <= 10%.
        var bestRemainingByProvider: [FfiProviderKind: Double] = [:]
        for quota in quotas {
            guard quota.status == .ready else { continue }
            let windowRecords = quota.windows.map { w in
                OrbitQuotaWindowRecord(
                    label: w.label,
                    usedPercent: Double(w.usedPercent),
                    unknown: w.unknown,
                    resetsAtMs: nil
                )
            }
            let modelForQuota: String? = (quota.provider == activeProvider) ? activeModel : nil
            let selection = OrbitAccountsQuotaLogic.resolvePoolAwareQuotaSelection(
                windows: windowRecords,
                provider: OrbitSettingsProviderCatalog.providerSlug(quota.provider),
                model: modelForQuota,
                preferWeekly: false
            )
            guard let remainingInt = selection.remainingPercent else { continue }
            let slotRemaining = Double(remainingInt)
            if let prev = bestRemainingByProvider[quota.provider] {
                bestRemainingByProvider[quota.provider] = max(prev, slotRemaining)
            } else {
                bestRemainingByProvider[quota.provider] = slotRemaining
            }
        }
        guard !bestRemainingByProvider.isEmpty else {
            return OrbitMacSidebarQuotaSummary(
                minRemainingPercent: 100,
                tier: .normal,
                hasKnownWindow: false
            )
        }

        if let activeProvider, let activeBest = bestRemainingByProvider[activeProvider] {
            let tier: OrbitOccupancyTier = {
                if activeBest <= 10 { return .critical }
                if activeBest <= 25 { return .warning }
                return .normal
            }()
            return OrbitMacSidebarQuotaSummary(
                minRemainingPercent: activeBest,
                tier: tier,
                hasKnownWindow: true
            )
        }

        let minProviderBest = bestRemainingByProvider.values.min() ?? 100
        let maxProviderBest = bestRemainingByProvider.values.max() ?? 100
        let tier: OrbitOccupancyTier = {
            if maxProviderBest <= 10 { return .critical }
            if minProviderBest <= 25 { return .warning }
            return .normal
        }()
        return OrbitMacSidebarQuotaSummary(
            minRemainingPercent: minProviderBest,
            tier: tier,
            hasKnownWindow: true
        )
    }
}

struct OrbitMacSidebarQuotaPill: View {
    @Bindable var store: OrbitMacAppStore
    let pillHeight: CGFloat
    let onOpenQuotasSettings: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isPopoverPresented: Bool = false

    private var activeHostId: String? {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
    }

    private var keyedQuotas: [OrbitKeyedProviderQuota] {
        guard let hostId = activeHostId,
              let quotas = store.fleet.quotasByHostId[hostId] else {
            return []
        }
        return OrbitKeyedProviderQuota.build(from: quotas)
    }

    var body: some View {
        let items = keyedQuotas
        let activeAgentCard: FfiAgentCard? = {
            guard store.workspacePanel == .conversation, !store.isDraftNewSession else { return nil }
            if let stageCard = store.activeStageStore?.agentCard,
               stageCard.agentId == store.activeScope?.agentId {
                return stageCard
            }
            return nil
        }()
        let activeProvider: FfiProviderKind? = {
            guard store.workspacePanel == .conversation else { return nil }
            if store.isDraftNewSession {
                return store.draftProvider
            }
            return activeAgentCard?.provider
        }()
        let activeModel: String? = {
            guard store.workspacePanel == .conversation else { return nil }
            if store.isDraftNewSession {
                return store.draftModel
            }
            return activeAgentCard?.model
        }()
        let summary = OrbitMacSidebarQuotaSummary.resolve(
            from: items.map(\.quota),
            activeProvider: activeProvider,
            activeModel: activeModel
        )
        let iconColor: Color = {
            switch summary.tier {
            case .critical: return palette.danger
            case .warning: return palette.warning
            case .normal: return Color(nsColor: .secondaryLabelColor)
            }
        }()

        Button {
            isPopoverPresented.toggle()
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "chart.bar")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(iconColor)

                if summary.tier != .normal {
                    Circle()
                        .fill(summary.tier == .critical ? palette.danger : palette.warning)
                        .frame(width: 5.5, height: 5.5)
                        .offset(x: 3.5, y: -2.5)
                }
            }
            .frame(width: pillHeight, height: pillHeight)
            .orbitLiquidGlassCapsule(interactive: true)
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .fixedSize()
        .orbitPointingHandCursor()
        .help(
            summary.hasKnownWindow
                ? "\(OrbitL10n.tr("Quotas")) · \(OrbitL10n.fmt("%d%% left", OrbitContextOccupancyLogic.clampedPercent(summary.minRemainingPercent)))"
                : OrbitL10n.tr("Quotas")
        )
        .accessibilityLabel(OrbitL10n.tr("Quotas"))
        .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
            OrbitMacSidebarQuotaPopoverView(
                items: items,
                palette: palette,
                onOpenSettings: {
                    isPopoverPresented = false
                    onOpenQuotasSettings()
                }
            )
        }
    }
}

struct OrbitMacSidebarQuotaPopoverView: View {
    static let popoverWidth: CGFloat = 332
    static let maxScrollHeight: CGFloat = 460

    let items: [OrbitKeyedProviderQuota]
    let palette: OrbitPalette
    let onOpenSettings: () -> Void

    private var activeItems: [OrbitKeyedProviderQuota] {
        // Strictly show signed-in accounts that expose queryable quota windows; omit
        // unauthenticated / credential-missing providers to keep the popover calm and scannable.
        items.filter { !$0.quota.windows.isEmpty }
    }

    var body: some View {
        let visibleItems = activeItems

        VStack(alignment: .leading, spacing: 0) {
            if visibleItems.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "chart.bar")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgFaint)
                    Text(OrbitL10n.tr("No live subscription quotas detected"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(visibleItems) { entry in
                            quotaCard(entry.quota)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 12)
                }
                .frame(maxHeight: Self.maxScrollHeight)
                .fixedSize(horizontal: false, vertical: true)
            }

            OrbitMacHairline()

            Button(action: onOpenSettings) {
                HStack(spacing: 6) {
                    Text(OrbitL10n.tr("Quotas & Spend"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgFaint)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
        }
        .frame(width: Self.popoverWidth)
        .environment(\.orbitPalette, palette)
    }

    @ViewBuilder
    private func quotaCard(_ quota: FfiProviderQuota) -> some View {
        let providerName = quota.providerLabel.isEmpty
            ? OrbitMacComposerLogic.providerDisplayName(quota.provider)
            : quota.providerLabel
        let accountName: String? = {
            guard let acct = quota.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !acct.isEmpty,
                  acct.caseInsensitiveCompare(providerName) != .orderedSame else {
                return nil
            }
            return acct
        }()

        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    OrbitProviderIcon(provider: quota.provider, size: 14)
                    Text(providerName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let credits = quota.creditsRemaining, credits.isFinite {
                        Text(String(format: "$%.2f", credits))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                if let accountName {
                    Text(accountName)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, 21)
                }
            }

            VStack(spacing: 8) {
                ForEach(Array(quota.windows.enumerated()), id: \.offset) { _, window in
                    windowBar(window, providerName: providerName)
                }
            }
        }
    }

    private func windowBar(_ window: FfiQuotaWindow, providerName: String) -> some View {
        let used = window.unknown || !window.usedPercent.isFinite
            ? 0.0
            : min(100.0, max(0.0, Double(window.usedPercent)))
        let remaining = min(100.0, max(0.0, 100.0 - used))
        let roundedRemaining = OrbitContextOccupancyLogic.clampedPercent(remaining)
        let tier: OrbitOccupancyTier = {
            if window.unknown { return .normal }
            if remaining <= 10 { return .critical }
            if remaining <= 25 { return .warning }
            return .normal
        }()
        let barColor: Color = {
            switch tier {
            case .critical: return palette.danger
            case .warning: return palette.warning
            case .normal: return palette.direct
            }
        }()
        let reset = OrbitSettingsFormatters.formatResetCountdown(window.resetsAtRfc3339)
        let displayLabel = Self.conciseWindowLabel(window.label, providerName: providerName)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(displayLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(window.unknown ? "—" : OrbitL10n.fmt("%d%% left", roundedRemaining))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(window.unknown ? palette.fgMuted : barColor)
                    .layoutPriority(2)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.recessed)
                    if !window.unknown && roundedRemaining > 0 {
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(4, geo.size.width * CGFloat(remaining / 100.0)))
                    }
                }
            }
            .frame(height: 4.5)

            if let reset, !reset.isEmpty {
                Text(reset)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
            }
        }
    }

    /// Removes redundant leading provider prefixes (e.g. `Codex · Rate Window` -> `Rate Window`)
    /// and tightens verbose window names so labels read clearly at a glance with zero ellipsis.
    static func conciseWindowLabel(_ raw: String, providerName: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "\(providerName) · "
        if text.lowercased().hasPrefix(prefix.lowercased()) {
            text = String(text.dropFirst(prefix.count))
        }
        text = text.replacingOccurrences(of: "Claude and GPT models", with: "Claude / GPT")
        text = text.replacingOccurrences(of: "Gemini Models", with: "Gemini")
        text = text.replacingOccurrences(of: "Five Hour", with: "5h")
        text = text.replacingOccurrences(of: "Five-Hour", with: "5h")
        text = text.replacingOccurrences(of: " Limit Remaining", with: "")
        text = text.replacingOccurrences(of: " Remaining", with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
