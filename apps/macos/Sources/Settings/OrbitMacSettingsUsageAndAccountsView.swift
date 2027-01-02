import AppKit
import Foundation
import SwiftUI

// MARK: - 1. OrbitMacSettingsUsageAndAccountsView

public struct OrbitMacSettingsUsageAndAccountsView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0
    var requestedSubTab: OrbitSettingsSubTabTarget? = nil

    private enum SubTab: String, CaseIterable, Identifiable {
        case quotasAndSpend
        case providerAccounts
        case hermesCredentials

        var id: String { rawValue }
        var title: String {
            switch self {
            case .quotasAndSpend: return OrbitL10n.tr("Quotas & Spend")
            case .providerAccounts: return OrbitL10n.tr("Provider Accounts")
            case .hermesCredentials: return OrbitL10n.tr("Hermes Credentials")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var activeTab: SubTab = .quotasAndSpend
    @State private var selectedDays: Int = 7
    @State private var breakdownDimension: OrbitSettingsUsageBreakdownDimension.Kind = .provider
    @State private var showAllBreakdownRows: Bool = false

    @State private var usageInsights: FfiUsageInsightsSnapshot?
    @State private var accountsSnapshot: OrbitWireAccountSlotsSnapshotView?
    @State private var isLoading: Bool = false
    @State private var isRefreshingQuotas: Bool = false
    @State private var isMutatingSlots: Bool = false
    @State private var errorMessage: String?

    @State private var renameTargetSlot: OrbitWireProviderAccountSlot?
    @State private var deleteTargetSlot: OrbitWireProviderAccountSlot?
    @State private var manualSlotProvider: String?
    @State private var hermesPoolFilter: String = "all"
    @State private var isAddHermesSheetPresented: Bool = false
    @State private var hermesSearchQuery: String = ""
    @State private var hermesCustomSlugDraft: String = ""
    @State private var hermesBridgeBundle: OrbitWireHermesBridgeBundle?
    @State private var isExportingBridge: Bool = false

    public init(
        store: OrbitMacAppStore,
        hostId: String?,
        highlightedSettingId: String? = nil,
        jumpNonce: UInt64 = 0,
        requestedSubTab: OrbitSettingsSubTabTarget? = nil
    ) {
        self.store = store
        self.hostId = hostId
        self.highlightedSettingId = highlightedSettingId
        self.jumpNonce = jumpNonce
        self.requestedSubTab = requestedSubTab
    }

    private var resolvedHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: resolvedHostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    private var visibleLiveQuotas: (items: [OrbitKeyedProviderQuota], inactiveCount: Int) {
        OrbitKeyedProviderQuota.buildVisibleLiveQuotas(from: hostDetail?.quotas ?? [])
    }

    private var domainQuotas: [OrbitQuotaSnapshotRecord] {
        OrbitKeyedProviderQuota.buildDomainQuotas(from: hostDetail?.quotas ?? [])
    }

    private var dynamicHermesLoginMethods: [OrbitHermesLoginMethod] {
        OrbitKeyedProviderQuota.resolveHermesLoginMethods(from: accountsSnapshot)
    }

    private var hermesGroups: [OrbitHermesCredentialGroup] {
        OrbitKeyedProviderQuota.buildHermesGroups(
            from: accountsSnapshot,
            dynamicMethods: dynamicHermesLoginMethods
        )
    }

    public var body: some View {
        let _ = l10n.revision

        Group {
            if let hid = resolvedHostId {
                VStack(spacing: 0) {
                    subTabBar(hostId: hid)
                    if let errorMessage {
                        OrbitSettingsFeedbackBanner(
                            message: errorMessage,
                            tone: .danger,
                            onRetry: { Task { @MainActor in await loadUsageAndSlots(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }
                    OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                        Form {
                            switch activeTab {
                            case .quotasAndSpend:
                                let liveQuotas = visibleLiveQuotas
                                OrbitQuotasAndSpendSectionContent(
                                    items: liveQuotas.items,
                                    inactiveCount: liveQuotas.inactiveCount,
                                    usageInsights: usageInsights,
                                    selectedDays: $selectedDays,
                                    breakdownDimension: $breakdownDimension,
                                    showAllBreakdownRows: $showAllBreakdownRows,
                                    highlightedSettingId: highlightedSettingId,
                                    onRefreshQuotas: {
                                        Task { @MainActor in await refreshQuotasNow(hostId: hid) }
                                    },
                                    onOpenAccountsTab: {
                                        activeTab = .providerAccounts
                                    }
                                )
                            case .providerAccounts:
                                providerAccountsSections(hostId: hid)
                            case .hermesCredentials:
                                OrbitHermesCredentialsSectionContent(
                                    groups: hermesGroups,
                                    accountsSnapshot: accountsSnapshot,
                                    hermesPoolFilter: $hermesPoolFilter,
                                    isMutatingSlots: isMutatingSlots,
                                    isExportingBridge: isExportingBridge,
                                    highlightedSettingId: highlightedSettingId,
                                    onOpenAddHermes: { isAddHermesSheetPresented = true },
                                    onLaunchHermesLogin: { method in launchHermesLogin(hostId: hid, method: method) },
                                    onSetActiveSlot: { slotId in
                                        Task { @MainActor in
                                            await setDefaultSlot(hostId: hid, provider: "acp", slotId: slotId, scope: nil)
                                        }
                                    },
                                    onDeleteSlot: { wireSlot in deleteTargetSlot = wireSlot },
                                    onExportBridge: {
                                        Task { @MainActor in await exportHermesBridge(hostId: hid) }
                                    }
                                )
                            }
                        }
                        .formStyle(.grouped)
                    }
                }
                .onAppear {
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: requestedSubTab) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: jumpNonce) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: store.ui.accountLoginRequest == nil) { _, isNil in
                    if isNil, isSettingsVisible {
                        Task { @MainActor in await loadUsageAndSlots(hostId: hid) }
                    }
                }
                .onChange(of: store.fleet.accountSlotsSnapshotByHostId[hid]) { _, _ in
                    if isSettingsVisible {
                        Task { @MainActor in await loadUsageAndSlots(hostId: hid) }
                    }
                }
                .task(id: "\(isSettingsVisible)::\(hid)::\(selectedDays)") {
                    guard isSettingsVisible else { return }
                    await loadUsageAndSlots(hostId: hid)
                }
            } else {
                OrbitSettingsEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Pair or connect a host to view live quotas, usage spend, and multi-account credentials.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $renameTargetSlot) { slot in
            if let hid = resolvedHostId {
                RenameAccountSlotSheet(slot: slot) { newLabel in
                    try await renameSlot(hostId: hid, slot: slot, newLabel: newLabel)
                    renameTargetSlot = nil
                } onCancel: {
                    renameTargetSlot = nil
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { manualSlotProvider != nil },
            set: { if !$0 { manualSlotProvider = nil } }
        )) {
            if let provider = manualSlotProvider, let hid = resolvedHostId {
                ManualAccountSlotCreationSheet(provider: provider) { label, isolationKind in
                    try await createManualSlot(hostId: hid, provider: provider, label: label, isolationKind: isolationKind)
                    manualSlotProvider = nil
                } onCancel: {
                    manualSlotProvider = nil
                }
            }
        }
        .sheet(isPresented: $isAddHermesSheetPresented) {
            if let hid = resolvedHostId {
                OrbitAddHermesLoginSheet(
                    methods: dynamicHermesLoginMethods,
                    searchQuery: $hermesSearchQuery,
                    customSlugDraft: $hermesCustomSlugDraft,
                    onSelectMethod: { method in
                        isAddHermesSheetPresented = false
                        launchHermesLogin(hostId: hid, method: method)
                    },
                    onClose: {
                        isAddHermesSheetPresented = false
                    }
                )
            }
        }
        .sheet(isPresented: Binding(
            get: { hermesBridgeBundle != nil },
            set: { if !$0 { hermesBridgeBundle = nil } }
        )) {
            if let bundle = hermesBridgeBundle {
                OrbitHermesBridgeExportSheet(bundle: bundle) {
                    hermesBridgeBundle = nil
                }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Account Slot?"),
            isPresented: Binding(
                get: { deleteTargetSlot != nil },
                set: { if !$0 { deleteTargetSlot = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let slot = deleteTargetSlot, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Delete Account"), role: .destructive) {
                    Task { @MainActor in await deleteSlot(hostId: hid, slot: slot) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                deleteTargetSlot = nil
            }
        } message: {
            if let slot = deleteTargetSlot {
                let affected = affectedSessionCount(for: slot)
                if affected > 0 {
                    Text(
                        OrbitL10n.fmt(
                            "Removing \"%@\" affects %d active conversation(s) currently using this provider.",
                            slot.label,
                            affected
                        )
                    )
                } else {
                    Text(OrbitL10n.fmt("Remove saved credentials for \"%@\" from this host?", slot.label))
                }
            }
        }
    }

    private func applyRequestedSubTabIfNeeded() {
        guard let requestedSubTab else { return }
        switch requestedSubTab {
        case .quotasAndSpend: activeTab = .quotasAndSpend
        case .providerAccounts: activeTab = .providerAccounts
        case .hermesCredentials: activeTab = .hermesCredentials
        default: break
        }
    }

    private func subTabBar(hostId: String) -> some View {
        OrbitSettingsSubTabBar {
            Picker("", selection: $activeTab) {
                ForEach(SubTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 440)
        } trailing: {
            if isLoading || isRefreshingQuotas || isMutatingSlots {
                OrbitMacActivitySpinner(.compact)
            }

            if activeTab != .hermesCredentials {
                Button {
                    Task { @MainActor in await refreshQuotasNow(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Refresh Quotas"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(isRefreshingQuotas)
            }
        }
    }

    // MARK: Tab 2 — Multi-Account Slots CRUD & Failover

    @ViewBuilder
    private func providerAccountsSections(hostId: String) -> some View {
        let policy = accountsSnapshot?.policy ?? OrbitWireAccountFailoverPolicy()

        Section {
            Toggle(
                OrbitL10n.tr("Auto-Failover on Quota Exhaustion"),
                isOn: Binding(
                    get: { policy.mode == "auto_after_opt_in" },
                    set: { enabled in
                        var next = policy
                        next.mode = enabled ? "auto_after_opt_in" : "manual"
                        if enabled { next.opt_in_confirmed = true }
                        Task { @MainActor in await saveFailoverPolicy(hostId: hostId, policy: next) }
                    }
                )
            )

            Picker(
                OrbitL10n.tr("New Session Account Strategy"),
                selection: Binding(
                    get: { policy.new_session_strategy },
                    set: { strategy in
                        var next = policy
                        next.new_session_strategy = strategy
                        Task { @MainActor in await saveFailoverPolicy(hostId: hostId, policy: next) }
                    }
                )
            ) {
                Text(OrbitL10n.tr("Soonest Reset (Save Quota)")).tag("soonest_reset")
                Text(OrbitL10n.tr("Least-Used Weekly Quota")).tag("least_used_weekly")
                Text(OrbitL10n.tr("Default Account (Skip Exhausted)")).tag("default_slot")
            }

            Text(strategyExplanation(for: policy.new_session_strategy))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        } header: {
            Text(OrbitL10n.tr("Failover & Selection Policy"))
        }

        ForEach(orderedMultiAccountProviders, id: \.self) { providerSlug in
            let cap = accountsSnapshot?.capabilities.first(where: { $0.provider == providerSlug })
            let rawSlots = (accountsSnapshot?.slots ?? []).filter { $0.provider == providerSlug }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            let sortedDomain = OrbitAccountsQuotaLogic.sortAccountSlots(
                rawSlots.map(\.toDomainSlotRecord),
                quotas: domainQuotas,
                nowMs: nowMs
            )
            let slotById = Dictionary(uniqueKeysWithValues: rawSlots.map { ($0.slot_id, $0) })
            let maxExtraSlots = max(1, cap?.max_slots ?? 3)
            let extraManagedCount = OrbitAccountsQuotaLogic.countExtraManagedSlots(
                sortedDomain,
                provider: providerSlug
            )
            let availability = OrbitAccountsQuotaLogic.summarizeProviderAvailability(
                slots: sortedDomain,
                quotas: domainQuotas,
                slotRoles: policy.slot_roles,
                model: nil,
                nowMs: nowMs
            )
            let predictedNext = availability.totalSignedIn >= 2
                ? OrbitAccountsQuotaLogic.predictAutoSelectedSlot(
                    slots: sortedDomain,
                    quotas: domainQuotas,
                    strategy: policy.new_session_strategy,
                    slotRoles: policy.slot_roles,
                    model: nil,
                    nowMs: nowMs
                )
                : nil
            let canAddMore = (cap?.supported ?? true) && extraManagedCount < maxExtraSlots
            let ffiProvider = OrbitMacAppStore.parseProviderKind(providerSlug) ?? .codex

            Section {
                if let reason = cap?.reason, !(cap?.supported ?? true) {
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                if sortedDomain.isEmpty {
                    HStack {
                        Text(OrbitL10n.tr("No accounts signed in for this provider."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if cap?.supported ?? true {
                            Button(OrbitL10n.tr("Sign In…")) {
                                presentAccountLogin(
                                    hostId: hostId,
                                    provider: ffiProvider,
                                    slotId: nil,
                                    methodId: nil,
                                    label: nil
                                )
                            }
                            .controlSize(.small)
                        }
                    }
                } else {
                    if let predictedNext {
                        nextSessionPredictionRow(slot: predictedNext, nowMs: nowMs)
                    }
                    ForEach(sortedDomain) { domainSlot in
                        if let wireSlot = slotById[domainSlot.slotId] {
                            accountSlotRow(
                                hostId: hostId,
                                wireSlot: wireSlot,
                                domainSlot: domainSlot,
                                policy: policy,
                                showRoleControl: availability.totalSignedIn >= 2
                                    || OrbitAccountsQuotaLogic.schedulingRole(for: domainSlot, in: policy.slot_roles) != .auto,
                                ffiProvider: ffiProvider,
                                nowMs: nowMs
                            )
                        }
                    }
                }
            } header: {
                HStack(spacing: 8) {
                    OrbitProviderIcon(provider: ffiProvider, size: 15)
                    Text(OrbitSettingsProviderCatalog.providerLabel(providerSlug))
                    if availability.totalSignedIn >= 2 {
                        let availTone: OrbitSettingsBadgeTone = availability.readyCount == 0
                            ? .warning
                            : (availability.readyCount < availability.totalSignedIn ? .info : .success)
                        let resetSuffix: String = {
                            if let ms = availability.earliestExhaustedResetAtMs,
                               let dur = OrbitSettingsFormatters.formatCompactResetDurationMs(ms, nowMs: nowMs) {
                                return " · " + OrbitL10n.fmt("resets in %@", dur)
                            }
                            return ""
                        }()
                        OrbitSettingsStatusBadge(
                            text: OrbitL10n.fmt("%d/%d ready", availability.readyCount, availability.totalSignedIn) + resetSuffix,
                            tone: availTone
                        )
                    } else {
                        OrbitSettingsStatusBadge(
                            text: OrbitL10n.fmt("%d signed in", availability.totalSignedIn)
                        )
                    }
                    Spacer()
                    if let supportedKinds = cap?.supported_isolation_kinds,
                       supportedKinds.contains("api_key") || supportedKinds.contains("gcp_adc") {
                        Button(OrbitL10n.tr("Manual Slot…")) {
                            manualSlotProvider = providerSlug
                        }
                        .controlSize(.small)
                        .disabled(!canAddMore || isMutatingSlots)
                    }
                    Button {
                        presentAccountLogin(
                            hostId: hostId,
                            provider: ffiProvider,
                            slotId: nil,
                            methodId: nil,
                            label: nil
                        )
                    } label: {
                        Label(OrbitL10n.tr("Add Account"), systemImage: "plus")
                    }
                    .controlSize(.small)
                    .disabled(!canAddMore || isMutatingSlots)
                }
            }
        }
    }

    private var orderedMultiAccountProviders: [String] {
        var result: [String] = []
        for slug in OrbitAccountsQuotaLogic.multiAccountProviders where !result.contains(slug) {
            result.append(slug)
        }
        for cap in (accountsSnapshot?.capabilities ?? []) where cap.provider != "acp" && !result.contains(cap.provider) {
            result.append(cap.provider)
        }
        return result
    }

    private func strategyExplanation(for strategy: String) -> String {
        switch strategy {
        case "soonest_reset":
            return OrbitL10n.tr("Uses healthy accounts whose quota window resets soonest (≥15% headroom) so expiring quota isn't wasted, preserving untouched backups.")
        case "least_used_weekly":
            return OrbitL10n.tr("Automatically picks the available account with the highest remaining weekly quota and spreads parallel subagents across accounts.")
        default:
            return OrbitL10n.tr("Prefers the provider's default account and automatically skips to a healthy spare whenever the default is exhausted or cooling down.")
        }
    }

    private func roleDisplayLabel(_ role: OrbitAccountSlotSchedulingRole) -> String {
        switch role {
        case .auto: return OrbitL10n.tr("Auto")
        case .standby: return OrbitL10n.tr("Standby")
        case .paused: return OrbitL10n.tr("Manual Only")
        }
    }

    private func nextSessionPredictionRow(slot: OrbitAccountSlotRecord, nowMs: Int64) -> some View {
        let name = OrbitAccountsQuotaLogic.formatAccountDisplayName(slot, defaultLabel: OrbitL10n.tr("Default"))
        let rem = OrbitAccountsQuotaLogic.getSlotRemainingPercent(slot: slot, quotas: domainQuotas, preferWeekly: true)
        let resetMs = OrbitAccountsQuotaLogic.getSlotPrimaryResetAtMs(slot: slot, quotas: domainQuotas, nowMs: nowMs)
        let resetText = OrbitSettingsFormatters.formatResetCountdownMs(resetMs, nowMs: nowMs)

        return HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(OrbitL10n.tr("Next new conversation:"))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Text(name)
                .font(.system(size: 11.5, weight: .medium))
            if let rem {
                Text("· \(rem)%")
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if let resetText {
                Text("· \(resetText)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
        }
        .padding(.vertical, 1)
    }

    private func accountSlotRow(
        hostId: String,
        wireSlot: OrbitWireProviderAccountSlot,
        domainSlot: OrbitAccountSlotRecord,
        policy: OrbitWireAccountFailoverPolicy,
        showRoleControl: Bool,
        ffiProvider: FfiProviderKind,
        nowMs: Int64
    ) -> some View {
        let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(domainSlot)
        let remaining = OrbitAccountsQuotaLogic.getSlotRemainingPercent(slot: domainSlot, quotas: domainQuotas)
        let exhausted = OrbitAccountsQuotaLogic.isSlotExhausted(slot: domainSlot, quotas: domainQuotas, nowMs: nowMs)
        let resetMs = OrbitAccountsQuotaLogic.getSlotPrimaryResetAtMs(slot: domainSlot, quotas: domainQuotas, nowMs: nowMs)
        let resetCountdown = OrbitSettingsFormatters.formatCompactResetDurationMs(resetMs, nowMs: nowMs)
        let isSystemDefault = domainSlot.isSystemDefault || domainSlot.slotId == OrbitAccountsQuotaLogic.defaultSlotId
        let role = OrbitAccountsQuotaLogic.schedulingRole(for: domainSlot, in: policy.slot_roles)
        let roleKey = OrbitAccountsQuotaLogic.accountSlotRoleKey(provider: domainSlot.provider, slotId: domainSlot.slotId)

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if domainSlot.isDefault {
                        OrbitSettingsStatusBadge(text: OrbitL10n.tr("Default"), tone: .info)
                    }
                    if isSystemDefault {
                        OrbitSettingsStatusBadge(text: OrbitL10n.tr("System"), tone: .neutral)
                    }
                    OrbitSettingsStatusBadge(
                        text: OrbitAccountSlotAuthFormatting.label(domainSlot.authState, exhausted: exhausted),
                        tone: OrbitAccountSlotAuthFormatting.tone(domainSlot.authState, exhausted: exhausted)
                    )
                    if let remaining {
                        let remSuffix = resetCountdown.map { " · \($0)" } ?? ""
                        OrbitSettingsStatusBadge(
                            text: OrbitL10n.fmt("%d%% left", remaining) + remSuffix,
                            tone: remaining <= 10 ? .danger : (remaining <= 25 ? .warning : .success)
                        )
                    } else if exhausted, let resetCountdown {
                        OrbitSettingsStatusBadge(
                            text: OrbitL10n.fmt("resets in %@", resetCountdown),
                            tone: .warning
                        )
                    }
                }
                if let email = domainSlot.accountEmail, !email.isEmpty, email != displayName {
                    Text(email)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            if showRoleControl {
                Menu {
                    ForEach(OrbitAccountSlotSchedulingRole.allCases, id: \.self) { candidateRole in
                        Button {
                            var next = policy
                            if candidateRole == .auto {
                                next.slot_roles.removeValue(forKey: roleKey)
                            } else {
                                next.slot_roles[roleKey] = candidateRole.rawValue
                            }
                            Task { @MainActor in await saveFailoverPolicy(hostId: hostId, policy: next) }
                        } label: {
                            if candidateRole == role {
                                Label(roleDisplayLabel(candidateRole), systemImage: "checkmark")
                            } else {
                                Text(roleDisplayLabel(candidateRole))
                            }
                        }
                    }
                } label: {
                    Text(roleDisplayLabel(role))
                }
                .controlSize(.small)
                .disabled(isMutatingSlots)
                .help(OrbitL10n.tr("Control whether Orbit auto-selects this account, reserves it as Standby overflow, or keeps it Manual Only"))
            }

            if !domainSlot.isDefault {
                Menu(OrbitL10n.tr("Set Default")) {
                    Button(OrbitL10n.tr("New sessions only")) {
                        Task { @MainActor in
                            await setDefaultSlot(hostId: hostId, provider: wireSlot.provider, slotId: wireSlot.slot_id, scope: "new_only")
                        }
                    }
                    Button(OrbitL10n.tr("Blocked & idle sessions")) {
                        Task { @MainActor in
                            await setDefaultSlot(hostId: hostId, provider: wireSlot.provider, slotId: wireSlot.slot_id, scope: "blocked_and_idle")
                        }
                    }
                    Button(OrbitL10n.tr("All sessions")) {
                        Task { @MainActor in
                            await setDefaultSlot(hostId: hostId, provider: wireSlot.provider, slotId: wireSlot.slot_id, scope: "all")
                        }
                    }
                }
                .controlSize(.small)
                .disabled(isMutatingSlots)
            }

            Button(OrbitL10n.tr("Rename")) {
                renameTargetSlot = wireSlot
            }
            .controlSize(.small)
            .disabled(isMutatingSlots)

            Button(OrbitL10n.tr("Refresh Auth")) {
                presentAccountLogin(
                    hostId: hostId,
                    provider: ffiProvider,
                    slotId: wireSlot.slot_id,
                    methodId: nil,
                    label: wireSlot.label
                )
            }
            .controlSize(.small)
            .disabled(isMutatingSlots)

            if !isSystemDefault {
                Button(role: .destructive) {
                    deleteTargetSlot = wireSlot
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .disabled(isMutatingSlots)
                .help(OrbitL10n.tr("Delete Account Slot"))
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Helpers

    private func presentAccountLogin(
        hostId: String,
        provider: FfiProviderKind,
        slotId: String?,
        methodId: String?,
        label: String?
    ) {
        store.ui.accountLoginRequest = OrbitMacAccountLoginRequest(
            hostId: hostId,
            provider: provider,
            slotId: slotId,
            methodId: methodId,
            label: label,
            switchAgentId: nil
        )
    }

    private func launchHermesLogin(hostId: String, method: OrbitHermesLoginMethod) {
        presentAccountLogin(
            hostId: hostId,
            provider: .acp,
            slotId: "hermes:\(method.id)",
            methodId: method.isApiKey ? "api_key:\(method.id)" : method.id,
            label: method.name
        )
    }

    private func affectedSessionCount(for slot: OrbitWireProviderAccountSlot) -> Int {
        guard let agents = hostDetail?.agents else { return 0 }
        let isDefaultSlot = slot.is_default ?? false
        return agents.filter { agent in
            guard agent.archivedAtRfc3339 == nil,
                  OrbitSettingsProviderCatalog.providerSlug(agent.provider) == slot.provider else {
                return false
            }
            let pinnedSlotId = agent.labels["orbit.account_slot_id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let pinnedSlotId, !pinnedSlotId.isEmpty {
                return pinnedSlotId == slot.slot_id
            }
            return isDefaultSlot
        }.count
    }

    // MARK: Async RPCs (Deduplicated — Root Hydrates HostDetail)

    private func loadUsageAndSlots(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isLoading = true
        errorMessage = nil
        let days = UInt32(selectedDays)
        defer {
            if isCurrentHost(capturedHostId) {
                isLoading = false
            }
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                do {
                    let insights = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.getUsageInsights(hostId: capturedHostId, days: days)
                    }
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.usageInsights = insights
                } catch {
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.errorMessage = error.localizedDescription
                }
            }
            group.addTask { @MainActor in
                do {
                    let ffiSnap = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.listAccountSlots(hostId: capturedHostId)
                    }
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.accountsSnapshot = OrbitWireAccountSlotsSnapshotView(ffi: ffiSnap)
                } catch {
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func refreshQuotasNow(hostId: String) async {
        let capturedHostId = hostId
        isRefreshingQuotas = true
        defer {
            if isCurrentHost(capturedHostId) {
                isRefreshingQuotas = false
            }
        }
        await store.refreshActiveHostQuotas(hostId: capturedHostId)
        guard isCurrentHost(capturedHostId) else { return }
        await loadUsageAndSlots(hostId: capturedHostId)
        guard isCurrentHost(capturedHostId) else { return }
        store.showToast(OrbitL10n.tr("Quotas refreshed"), style: .success)
    }

    private func saveFailoverPolicy(hostId: String, policy: OrbitWireAccountFailoverPolicy) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer {
            if isCurrentHost(capturedHostId) {
                isMutatingSlots = false
            }
        }
        do {
            let encoded = try JSONEncoder().encode(policy)
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setAccountFailoverPolicyJson(hostId: capturedHostId, policyJson: json)
            }
            guard isCurrentHost(capturedHostId) else { return }
            if let data = raw.data(using: .utf8) {
                accountsSnapshot = try JSONDecoder().decode(OrbitWireAccountSlotsSnapshotView.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Updated failover policy"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func setDefaultSlot(hostId: String, provider: String, slotId: String, scope: String?) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer {
            if isCurrentHost(capturedHostId) {
                isMutatingSlots = false
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                if let scope {
                    return try core.setDefaultAccountSlotWithScopeJson(
                        hostId: capturedHostId,
                        provider: provider,
                        slotId: slotId,
                        migrationScope: scope
                    )
                }
                return try core.setDefaultAccountSlotJson(hostId: capturedHostId, provider: provider, slotId: slotId)
            }
            guard isCurrentHost(capturedHostId) else { return }
            if let data = raw.data(using: .utf8) {
                accountsSnapshot = try JSONDecoder().decode(OrbitWireAccountSlotsSnapshotView.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Updated default account"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func renameSlot(hostId: String, slot: OrbitWireProviderAccountSlot, newLabel: String) async throws {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer {
            if isCurrentHost(capturedHostId) {
                isMutatingSlots = false
            }
        }
        let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try core.renameAccountSlotJson(
                hostId: capturedHostId,
                provider: slot.provider,
                slotId: slot.slot_id,
                label: newLabel
            )
        }
        guard isCurrentHost(capturedHostId) else { return }
        if let data = raw.data(using: .utf8) {
            accountsSnapshot = try JSONDecoder().decode(OrbitWireAccountSlotsSnapshotView.self, from: data)
        }
        store.showToast(OrbitL10n.tr("Renamed account slot"), style: .success)
    }

    private func deleteSlot(hostId: String, slot: OrbitWireProviderAccountSlot) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer {
            if isCurrentHost(capturedHostId) {
                isMutatingSlots = false
                deleteTargetSlot = nil
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteAccountSlotJson(hostId: capturedHostId, provider: slot.provider, slotId: slot.slot_id)
            }
            guard isCurrentHost(capturedHostId) else { return }
            if let data = raw.data(using: .utf8) {
                accountsSnapshot = try JSONDecoder().decode(OrbitWireAccountSlotsSnapshotView.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Deleted account slot"), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func createManualSlot(hostId: String, provider: String, label: String, isolationKind: String) async throws {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer {
            if isCurrentHost(capturedHostId) {
                isMutatingSlots = false
            }
        }
        _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try core.createAccountSlotJson(
                hostId: capturedHostId,
                provider: provider,
                label: label,
                isolationKind: isolationKind
            )
        }
        guard isCurrentHost(capturedHostId) else { return }
        await loadUsageAndSlots(hostId: capturedHostId)
        guard isCurrentHost(capturedHostId) else { return }
        store.showToast(OrbitL10n.tr("Created account slot"), style: .success)
    }

    private func exportHermesBridge(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        isExportingBridge = true
        defer {
            if isCurrentHost(capturedHostId) {
                isExportingBridge = false
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.exportHermesBridgeConfigJson(hostId: capturedHostId)
            }
            guard isCurrentHost(capturedHostId), let data = raw.data(using: .utf8) else { return }
            hermesBridgeBundle = try JSONDecoder().decode(OrbitWireHermesBridgeBundle.self, from: data)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
