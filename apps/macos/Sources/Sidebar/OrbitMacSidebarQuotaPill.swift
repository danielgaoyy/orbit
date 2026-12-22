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
            if isPopoverPresented, let hid = activeHostId {
                Task { @MainActor in
                    await store.refreshHostQuotasAndAccountSlots(hostId: hid)
                }
            }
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
                store: store,
                hostId: activeHostId,
                activeAgentCard: activeAgentCard,
                items: items,
                palette: palette,
                onDismiss: { isPopoverPresented = false },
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

    var store: OrbitMacAppStore? = nil
    var hostId: String? = nil
    var activeAgentCard: FfiAgentCard? = nil
    let items: [OrbitKeyedProviderQuota]
    let palette: OrbitPalette
    var onDismiss: () -> Void = {}
    let onOpenSettings: () -> Void

    @State private var busySlotKey: String? = nil

    private struct ProviderGroup: Identifiable {
        var id: String { providerSlug }
        let provider: FfiProviderKind
        let providerSlug: String
        let providerName: String
        let entries: [OrbitKeyedProviderQuota]
    }

    private var activeItems: [OrbitKeyedProviderQuota] {
        // Strictly show signed-in accounts that expose queryable quota windows; omit
        // unauthenticated / credential-missing providers to keep the popover calm and scannable.
        items.filter { !$0.quota.windows.isEmpty }
    }

    private var groupedItems: [ProviderGroup] {
        var order: [FfiProviderKind] = []
        var byProvider: [FfiProviderKind: [OrbitKeyedProviderQuota]] = [:]
        for entry in activeItems {
            let p = entry.quota.provider
            if byProvider[p] == nil { order.append(p) }
            byProvider[p, default: []].append(entry)
        }
        return order.compactMap { provider in
            guard let entries = byProvider[provider], !entries.isEmpty else { return nil }
            let rawName = entries.first?.quota.providerLabel ?? ""
            let name = rawName.isEmpty ? OrbitMacComposerLogic.providerDisplayName(provider) : rawName
            return ProviderGroup(
                provider: provider,
                providerSlug: OrbitStageFailoverLogic.wireProviderSlug(for: provider),
                providerName: name,
                entries: entries
            )
        }
    }

    var body: some View {
        let groups = groupedItems
        let slotsSnapshot = (store != nil && hostId != nil) ? store?.accountSlotsSnapshot(forHostId: hostId!) : nil
        let activeResolvedSlotId: String? = {
            guard let store, let hostId, let activeAgentCard else { return nil }
            return store.resolvedSessionAccountSlot(hostId: hostId, agent: activeAgentCard)?.slotId
        }()

        VStack(alignment: .leading, spacing: 0) {
            if groups.isEmpty {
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
                        ForEach(groups) { group in
                            providerGroupSection(
                                group: group,
                                slotsSnapshot: slotsSnapshot,
                                activeResolvedSlotId: activeResolvedSlotId
                            )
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
                    Text(OrbitL10n.tr("Quotas & Accounts"))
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
    private func providerGroupSection(
        group: ProviderGroup,
        slotsSnapshot: OrbitAccountSlotsSnapshot?,
        activeResolvedSlotId: String?
    ) -> some View {
        let providerSlots = (slotsSnapshot?.slots ?? []).filter {
            OrbitAgentLogic.normalizedProviderId($0.provider) == group.providerSlug
        }
        let isMultiAccountGroup = group.entries.count >= 2 || providerSlots.count >= 2
        let canAddAccount: Bool = {
            guard let store,
                  let hostId,
                  OrbitMacAppStore.oneClickMultiAccountProviders.contains(group.provider),
                  store.supportsMultiAccount(hostId: hostId, provider: group.provider) else {
                return false
            }
            let cap = store.providerAccountCapability(hostId: hostId, provider: group.provider)
            let maxExtra = max(1, cap?.maxSlots ?? 3)
            let extra = OrbitAccountsQuotaLogic.countExtraManagedSlots(providerSlots, provider: group.providerSlug)
            return extra < maxExtra
        }()

        VStack(alignment: .leading, spacing: isMultiAccountGroup ? 10 : 8) {
            if isMultiAccountGroup {
                HStack(spacing: 6) {
                    OrbitProviderIcon(provider: group.provider, size: 14)
                    Text(group.providerName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text("\(group.entries.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgFaint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.subtleFill, in: Capsule())
                    Spacer(minLength: 4)
                    if canAddAccount, let store, let hostId {
                        Button {
                            onDismiss()
                            store.requestAccountSlotLogin(hostId: hostId, provider: group.provider)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "plus")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text(OrbitL10n.tr("Add"))
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .orbitPointingHandCursor()
                        .help(OrbitL10n.fmt("Add another %@ account", group.providerName))
                    }
                }
            }

            ForEach(group.entries) { entry in
                let matchedSlot = matchSlot(for: entry.quota, in: providerSlots)
                let isCurrentSession = (activeAgentCard?.provider == group.provider)
                    && (matchedSlot?.slotId == activeResolvedSlotId && activeResolvedSlotId != nil)
                quotaCard(
                    entry.quota,
                    providerName: group.providerName,
                    matchedSlot: matchedSlot,
                    isGroupedUnderHeader: isMultiAccountGroup,
                    isCurrentSession: isCurrentSession
                )
            }
        }
    }

    private func matchSlot(
        for quota: FfiProviderQuota,
        in providerSlots: [OrbitAccountSlotRecord]
    ) -> OrbitAccountSlotRecord? {
        let rawSlotId = quota.accountSlotId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDefaultQuota = (rawSlotId == nil || rawSlotId?.isEmpty == true || rawSlotId == OrbitAccountsQuotaLogic.defaultSlotId)
        if isDefaultQuota {
            return providerSlots.first(where: { $0.isSystemDefault || $0.slotId == OrbitAccountsQuotaLogic.defaultSlotId })
        }
        return providerSlots.first(where: { $0.slotId == rawSlotId })
    }

    @ViewBuilder
    private func quotaCard(
        _ quota: FfiProviderQuota,
        providerName: String,
        matchedSlot: OrbitAccountSlotRecord?,
        isGroupedUnderHeader: Bool,
        isCurrentSession: Bool
    ) -> some View {
        let accountName: String? = {
            if let matchedSlot {
                return OrbitAccountsQuotaLogic.formatAccountDisplayName(
                    matchedSlot,
                    defaultLabel: OrbitL10n.tr("Default")
                )
            }
            guard let acct = quota.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !acct.isEmpty,
                  acct.caseInsensitiveCompare(providerName) != .orderedSame else {
                return nil
            }
            return acct
        }()
        let slotKey = "\(OrbitStageFailoverLogic.wireProviderSlug(for: quota.provider))::\(matchedSlot?.slotId ?? quota.accountSlotId ?? "default")"
        let isRowBusy = busySlotKey == slotKey
        let canSetDefault = isGroupedUnderHeader
            && hostId != nil
            && matchedSlot != nil
            && matchedSlot?.isDefault == false
            && matchedSlot?.authState != .unauthenticated
            && matchedSlot?.authState != .authRequired

        VStack(alignment: .leading, spacing: 7) {
            if isGroupedUnderHeader {
                HStack(spacing: 5) {
                    Text(accountName ?? OrbitL10n.tr("Default"))
                        .font(.system(size: 12, weight: (matchedSlot?.isDefault == true || isCurrentSession) ? .semibold : .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if isCurrentSession {
                        Text(OrbitL10n.tr("In Use"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(palette.subtleFill, in: Capsule())
                    } else if matchedSlot?.isDefault == true {
                        Text(OrbitL10n.tr("Default"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(palette.recessed, in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if isRowBusy {
                        OrbitMacActivitySpinner(.compact)
                    } else if canSetDefault, let store, let hostId, let slot = matchedSlot {
                        Button {
                            guard busySlotKey == nil else { return }
                            busySlotKey = slotKey
                            Task { @MainActor in
                                _ = await store.setDefaultAccountSlotQuick(
                                    hostId: hostId,
                                    provider: quota.provider,
                                    slot: slot,
                                    scope: "new_only"
                                )
                                busySlotKey = nil
                            }
                        } label: {
                            Text(OrbitL10n.tr("Set Default"))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .orbitPointingHandCursor()
                        .help(OrbitL10n.tr("Set as default for new conversations"))
                    } else if let credits = quota.creditsRemaining, credits.isFinite {
                        Text(String(format: "$%.2f", credits))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                    }
                }
            } else {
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
            }

            VStack(spacing: 7) {
                ForEach(Array(quota.windows.enumerated()), id: \.offset) { _, window in
                    windowBar(window, providerName: providerName)
                }
            }
        }
        .padding(isGroupedUnderHeader ? 8 : 0)
        .background(
            isGroupedUnderHeader
                ? AnyShapeStyle(palette.subtleFill.opacity(isCurrentSession ? 0.65 : 0.35))
                : AnyShapeStyle(Color.clear),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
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
