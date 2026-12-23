import AppKit
import OrbitAppleCore
import OrbitAppleDesign
import OrbitAppleLogic
import OrbitCoreFFI
import SwiftUI

// MARK: - Scheme 2: Inline Account Switcher Section Inside Model Picker (Zero Extra Composer Chrome)

/// Quiet, progressive-disclosure account switcher embedded at the bottom of
/// `OrbitMacModelEffortPopoverView`.
///
/// - **Single account (healthy)**: completely hidden (`0pt`).
/// - **Multi-account (>= 2 accounts) or explicit pin / exhausted**: shows one sleek summary row
///   (`[person] <account> <pool %> ⌄`) that expands smoothly in-place to switch accounts, set a
///   default (`new_only`), add another account, or jump to Settings.
struct OrbitMacModelPickerAccountSection: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let agentId: String?
    let agentLabels: [String: String]
    let cwd: String
    let provider: FfiProviderKind
    let model: String?
    let palette: OrbitPalette
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var isHeaderHovered: Bool = false
    @State private var busySlotId: String? = nil
    @State private var confirmBusySlot: OrbitAccountSlotRecord? = nil

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        let supportsMulti = !hostId.isEmpty && store.supportsMultiAccount(hostId: hostId, provider: provider)
        let snap = supportsMulti ? store.accountSlotsSnapshot(forHostId: hostId) : OrbitAccountSlotsSnapshot()
        let pSlots = snap.slots.filter { OrbitAgentLogic.normalizedProviderId($0.provider) == slug }
        let signedInCount = OrbitAccountsQuotaLogic.countSignedInAccounts(pSlots, provider: slug)
        let extraCount = OrbitAccountsQuotaLogic.countExtraManagedSlots(pSlots, provider: slug)
        let cap = store.providerAccountCapability(hostId: hostId, provider: provider)
        let maxExtraSlots = max(1, cap?.maxSlots ?? 3)
        let atAccountCap = extraCount >= maxExtraSlots
        let canOneClickLogin = OrbitMacAppStore.oneClickMultiAccountProviders.contains(provider) && supportsMulti

        let rawFfiQuotas = store.fleet.quotasByHostId[hostId] ?? []
        let domainQuotas = OrbitKeyedProviderQuota.buildDomainQuotas(from: rawFfiQuotas)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)

        let failover = agentId.flatMap { aid in snap.activeFailovers.first(where: { $0.agentId == aid }) }
        let draftOverride = (agentId == nil) ? store.draftAccountSlotId(hostId: hostId, provider: provider) : nil
        let projectPin = (agentId == nil) ? store.projectAccountSlotId(hostId: hostId, cwd: cwd, provider: provider) : nil

        let resolvedDraft: OrbitResolvedDraftAccount? = (agentId == nil)
            ? OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
                draftOverrideSlotId: draftOverride,
                projectPinnedSlotId: projectPin,
                slotsForProvider: pSlots,
                quotas: domainQuotas,
                newSessionStrategy: snap.newSessionStrategy,
                slotRoles: snap.slotRoles,
                model: model,
                nowMs: nowMs
            )
            : nil

        let activeSlot: OrbitAccountSlotRecord? = {
            if agentId != nil {
                return OrbitAccountsQuotaLogic.resolveActiveSlotForAgent(
                    pinnedSlotId: agentLabels["orbit.account_slot_id"],
                    failoverStatus: failover?.status.rawValue,
                    failoverCurrentSlotId: failover?.currentSlotId,
                    slotsForProvider: pSlots
                )
            }
            return resolvedDraft?.slot
        }()

        let activeRemaining: Int? = activeSlot.flatMap { slot in
            OrbitAccountsQuotaLogic.getSlotRemainingPercent(
                slot: slot,
                quotas: domainQuotas,
                model: model,
                preferWeekly: true
            )
        }
        let activePoolExhausted = activeSlot.map { slot in
            OrbitAccountsQuotaLogic.isSlotExhausted(
                slot: slot,
                quotas: domainQuotas,
                nowMs: nowMs,
                model: model
            )
        } ?? false
        let activeNeedsAuth = activeSlot?.authState == .authRequired || activeSlot?.authState == .unauthenticated
        let pendingSwitchSlot = failover?.pendingSwitchSlotId.flatMap { pid in
            pSlots.first(where: { $0.slotId == pid })
        }
        let sessionActivity = store.sessionActivityForAccountSwitch(hostId: hostId, agentId: agentId)

        let hasExplicitPin = (resolvedDraft?.source == .draftOverride || resolvedDraft?.source == .projectPin)
        let availability = OrbitAccountsQuotaLogic.summarizeProviderAvailability(
            slots: pSlots,
            quotas: domainQuotas,
            slotRoles: snap.slotRoles,
            model: model,
            nowMs: nowMs
        )
        let hasHealthySpare = availability.readyCount > (activePoolExhausted ? 0 : 1)
        let isLowWithSpare = !activePoolExhausted && (activeRemaining.map { $0 <= 10 } ?? false) && hasHealthySpare
        let isVisible = supportsMulti && (signedInCount >= 2 || hasExplicitPin || activePoolExhausted || activeNeedsAuth)

        let defaultLabel = OrbitL10n.tr("Default")
        let activeShortName = activeSlot.map {
            OrbitAccountsQuotaLogic.formatAccountShortLabel($0, defaultLabel: defaultLabel)
        } ?? defaultLabel
        let sortedSlots = OrbitAccountsQuotaLogic.sortAccountSlots(pSlots, quotas: domainQuotas, nowMs: nowMs)
        let isAutoDraftPolicy = (
            agentId == nil
            && (snap.newSessionStrategy == "least_used_weekly" || snap.newSessionStrategy == "soonest_reset")
            && signedInCount >= 2
        )
        let autoPredictedSlot: OrbitAccountSlotRecord? = isAutoDraftPolicy
            ? OrbitAccountsQuotaLogic.predictAutoSelectedSlot(
                slots: pSlots,
                quotas: domainQuotas,
                strategy: snap.newSessionStrategy,
                slotRoles: snap.slotRoles,
                model: model,
                nowMs: nowMs
            )
            : nil

        Group {
            if isVisible {
                VStack(alignment: .leading, spacing: 3) {
                    OrbitHeroPopoverDivider()

                    // Single quiet summary / disclosure trigger row
                    Button {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                            isExpanded.toggle()
                        }
                        if isExpanded {
                            Task { @MainActor in
                                await store.refreshHostQuotasAndAccountSlots(hostId: hostId)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: activeNeedsAuth ? "exclamationmark.triangle.fill" : "person.crop.circle")
                                .font(.system(size: 11.5, weight: .regular))
                                .foregroundStyle(
                                    activeNeedsAuth || activePoolExhausted ? palette.warning : palette.fgMuted
                                )

                            Text(isExpanded ? OrbitL10n.tr("Account") : activeShortName)
                                .font(.system(size: 12, weight: isExpanded ? .medium : .regular))
                                .foregroundStyle(isExpanded ? palette.fgSecondary : palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            if !isExpanded, let source = resolvedDraft?.source, source == .projectPin || source == .draftOverride {
                                Text(source == .projectPin ? OrbitL10n.tr("Project") : OrbitL10n.tr("This Chat"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.recessed, in: Capsule())
                            } else if !isExpanded, resolvedDraft?.skippedExhaustedPreferred == true {
                                Text(OrbitL10n.tr("Auto-skipped"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.warning)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.warning.opacity(0.12), in: Capsule())
                            } else if !isExpanded, pendingSwitchSlot != nil {
                                Text(OrbitL10n.tr("After turn"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.accentSky)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.accentSky.opacity(0.12), in: Capsule())
                            } else if !isExpanded, isLowWithSpare {
                                Text(OrbitL10n.tr("Low · Spare Ready"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.warning)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.warning.opacity(0.12), in: Capsule())
                            }

                            Spacer(minLength: 4)

                            if !isExpanded {
                                if activeNeedsAuth {
                                    Text(OrbitL10n.tr("Sign in"))
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(palette.warning)
                                } else if let pct = activeRemaining {
                                    let pctColor: Color = {
                                        if pct <= 10 || (activePoolExhausted && pct <= 0) { return palette.danger }
                                        if activePoolExhausted || pct <= 25 { return palette.warning }
                                        return palette.fgMuted
                                    }()
                                    Text("\(pct)%")
                                        .font(.system(size: 11, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(pctColor)
                                } else if activePoolExhausted {
                                    Text("0%")
                                        .font(.system(size: 11, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.warning)
                                }
                            }

                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .background(
                            isHeaderHovered ? palette.subtleFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { isHeaderHovered = $0 }

                    if isExpanded {
                        VStack(spacing: 2) {
                            if let pendingSlot = pendingSwitchSlot, let agentId, !agentId.isEmpty {
                                OrbitMacPendingSwitchBanner(
                                    targetName: OrbitAccountsQuotaLogic.formatAccountShortLabel(pendingSlot, defaultLabel: defaultLabel),
                                    isBusy: busySlotId != nil,
                                    palette: palette,
                                    onSwitchNow: {
                                        executeSwitch(
                                            agentId: agentId,
                                            slot: pendingSlot,
                                            resumePartialTurn: failover?.status == .pausedPartialTurn,
                                            timing: "interrupt_now"
                                        )
                                    },
                                    onCancel: {
                                        guard busySlotId == nil else { return }
                                        busySlotId = pendingSlot.slotId
                                        Task { @MainActor in
                                            _ = await store.cancelPendingAccountSwitch(hostId: hostId, agentId: agentId)
                                            busySlotId = nil
                                        }
                                    }
                                )
                            }

                            if let pendingConfirm = confirmBusySlot, let agentId, !agentId.isEmpty {
                                OrbitMacBusySwitchConfirmCard(
                                    targetName: OrbitAccountsQuotaLogic.formatAccountShortLabel(pendingConfirm, defaultLabel: defaultLabel),
                                    activity: sessionActivity,
                                    isBusy: busySlotId != nil,
                                    palette: palette,
                                    onDefer: {
                                        confirmBusySlot = nil
                                        executeSwitch(
                                            agentId: agentId,
                                            slot: pendingConfirm,
                                            resumePartialTurn: failover?.status == .pausedPartialTurn,
                                            timing: "defer_if_busy"
                                        )
                                    },
                                    onInterruptNow: {
                                        confirmBusySlot = nil
                                        executeSwitch(
                                            agentId: agentId,
                                            slot: pendingConfirm,
                                            resumePartialTurn: failover?.status == .pausedPartialTurn,
                                            timing: "interrupt_now"
                                        )
                                    },
                                    onCancel: {
                                        confirmBusySlot = nil
                                    }
                                )
                            }

                            if resolvedDraft?.skippedExhaustedPreferred == true {
                                Text(OrbitL10n.tr("Skipped exhausted default account"))
                                    .font(.system(size: 10))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 9)
                                    .padding(.bottom, 2)
                            } else if isLowWithSpare {
                                Text(OrbitL10n.tr("Low quota · healthy spare available"))
                                    .font(.system(size: 10))
                                    .foregroundStyle(palette.warning)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 9)
                                    .padding(.bottom, 2)
                            }

                            if isAutoDraftPolicy, projectPin == nil, let predicted = autoPredictedSlot {
                                let isAutoActive = (draftOverride == nil)
                                let predictedName = OrbitAccountsQuotaLogic.formatAccountShortLabel(
                                    predicted,
                                    defaultLabel: defaultLabel
                                )
                                OrbitMacAccountAutoRow(
                                    strategy: snap.newSessionStrategy,
                                    isSelected: isAutoActive,
                                    predictedLabel: predictedName,
                                    palette: palette
                                ) {
                                    store.setDraftAccountSlot(hostId: hostId, provider: provider, slotId: nil)
                                    withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                                        isExpanded = false
                                    }
                                }
                            }

                            ForEach(sortedSlots) { slot in
                                let isActive = (activeSlot?.slotId == slot.slotId)
                                    && !(isAutoDraftPolicy && projectPin == nil && draftOverride == nil)
                                let isProjectPinned = (agentId == nil && projectPin == slot.slotId)
                                let slotRole = OrbitAccountsQuotaLogic.schedulingRole(for: slot, in: snap.slotRoles)
                                let weeklyRem = OrbitAccountsQuotaLogic.getSlotRemainingPercent(
                                    slot: slot,
                                    quotas: domainQuotas,
                                    model: model,
                                    preferWeekly: true
                                )
                                let poolExhausted = OrbitAccountsQuotaLogic.isSlotExhausted(
                                    slot: slot,
                                    quotas: domainQuotas,
                                    nowMs: nowMs,
                                    model: model
                                )
                                let primaryResetMs = OrbitAccountsQuotaLogic.getSlotPrimaryResetAtMs(
                                    slot: slot,
                                    quotas: domainQuotas,
                                    model: model,
                                    nowMs: nowMs
                                )
                                let compactReset = OrbitSettingsFormatters.formatCompactResetDurationMs(
                                    primaryResetMs,
                                    nowMs: nowMs
                                )
                                let resetHint = OrbitSettingsFormatters.formatResetCountdownMs(
                                    primaryResetMs,
                                    nowMs: nowMs
                                ) ?? OrbitMacAccountSwitcherPopoverView.resolveResetTooltip(
                                    for: slot,
                                    provider: provider,
                                    slug: slug,
                                    model: model,
                                    domainQuotas: domainQuotas,
                                    ffiQuotas: rawFfiQuotas
                                )
                                OrbitMacAccountSlotSwitcherRow(
                                    slot: slot,
                                    role: slotRole,
                                    isActive: isActive,
                                    isProjectPinned: isProjectPinned,
                                    isBusy: busySlotId == slot.slotId,
                                    isAnyBusy: busySlotId != nil,
                                    remainingPercent: weeklyRem,
                                    isPoolExhausted: poolExhausted,
                                    compactReset: compactReset,
                                    resetHint: resetHint,
                                    palette: palette,
                                    onSelect: {
                                        handleSelect(
                                            slot: slot,
                                            activeSlotId: activeSlot?.slotId,
                                            projectPinSlotId: projectPin,
                                            failover: failover
                                        )
                                    },
                                    onSetDefault: { handleSetDefault(slot: slot) }
                                )
                            }

                            HStack(spacing: 4) {
                                if canOneClickLogin {
                                    OrbitMacAccountFooterButton(
                                        symbol: "plus",
                                        title: atAccountCap ? OrbitL10n.tr("Account limit reached") : OrbitL10n.tr("Add Account"),
                                        isMuted: atAccountCap,
                                        isDisabled: atAccountCap || busySlotId != nil,
                                        palette: palette
                                    ) {
                                        onDismiss()
                                        store.requestAccountSlotLogin(
                                            hostId: hostId,
                                            provider: provider,
                                            slotId: nil,
                                            label: nil,
                                            switchAgentId: activePoolExhausted ? agentId : nil
                                        )
                                    }
                                }

                                Spacer(minLength: 4)

                                OrbitMacAccountFooterButton(
                                    symbol: nil,
                                    trailingSymbol: "arrow.up.right",
                                    title: OrbitL10n.tr("Manage"),
                                    isMuted: true,
                                    isDisabled: false,
                                    palette: palette
                                ) {
                                    onDismiss()
                                    store.onOpenSettingsRequested?(.quotas)
                                }
                            }
                            .padding(.top, 2)
                        }
                        .transition(.opacity)
                    }
                }
            } else {
                Color.clear
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            }
        }
        .task(id: "\(hostId)::\(slug)") {
            store.ensureAccountSlotsLoaded(hostId: hostId)
        }
        .onChange(of: slug) { _, _ in
            isExpanded = false
        }
    }

    private func handleSelect(
        slot: OrbitAccountSlotRecord,
        activeSlotId: String?,
        projectPinSlotId: String?,
        failover: OrbitStageFailoverState?
    ) {
        guard busySlotId == nil else { return }
        let needsAuth = slot.authState == .unauthenticated || slot.authState == .authRequired
        if needsAuth {
            onDismiss()
            store.requestAccountSlotLogin(
                hostId: hostId,
                provider: provider,
                slotId: slot.slotId,
                label: slot.label,
                switchAgentId: agentId
            )
            return
        }

        let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(
            slot,
            defaultLabel: OrbitL10n.tr("Default")
        )
        guard let agentId, !agentId.isEmpty else {
            let domainQuotas = OrbitKeyedProviderQuota.buildDomainQuotas(from: store.fleet.quotasByHostId[hostId] ?? [])
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            let isTargetExhausted = OrbitAccountsQuotaLogic.isSlotExhausted(
                slot: slot,
                quotas: domainQuotas,
                nowMs: nowMs,
                model: model
            )
            if let projectPinSlotId, projectPinSlotId == slot.slotId, !isTargetExhausted {
                store.setDraftAccountSlot(hostId: hostId, provider: provider, slotId: nil)
            } else {
                store.setDraftAccountSlot(hostId: hostId, provider: provider, slotId: slot.slotId)
            }
            store.showToast(OrbitL10n.fmt("Next conversation will use %@", displayName), style: .info)
            withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                isExpanded = false
            }
            return
        }

        if let activeSlotId, activeSlotId == slot.slotId {
            withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                isExpanded = false
            }
            return
        }

        let activity = store.sessionActivityForAccountSwitch(hostId: hostId, agentId: agentId)
        if activity.isBusy && !(failover?.status.isQuotaBlocked ?? false) {
            confirmBusySlot = slot
            return
        }

        executeSwitch(
            agentId: agentId,
            slot: slot,
            resumePartialTurn: failover?.status == .pausedPartialTurn,
            timing: "defer_if_busy"
        )
    }

    private func executeSwitch(
        agentId: String,
        slot: OrbitAccountSlotRecord,
        resumePartialTurn: Bool,
        timing: String
    ) {
        guard busySlotId == nil else { return }
        busySlotId = slot.slotId
        Task { @MainActor in
            let ok = await store.switchConversationAccountSlot(
                hostId: hostId,
                agentId: agentId,
                targetSlot: slot,
                resumePartialTurn: resumePartialTurn,
                timing: timing
            )
            busySlotId = nil
            if ok {
                onDismiss()
            }
        }
    }

    private func handleSetDefault(slot: OrbitAccountSlotRecord) {
        guard busySlotId == nil else { return }
        busySlotId = slot.slotId
        Task { @MainActor in
            _ = await store.setDefaultAccountSlotQuick(
                hostId: hostId,
                provider: provider,
                slot: slot,
                scope: "new_only"
            )
            busySlotId = nil
        }
    }
}

// MARK: - Minimal Standalone Account Switcher Popover (Used by Overview Quick-Bar Row)

struct OrbitMacAccountSwitcherPopoverView: View {
    static let popoverWidth: CGFloat = 268

    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let agentId: String?
    let agentLabels: [String: String]
    let cwd: String
    let provider: FfiProviderKind
    let model: String?
    let palette: OrbitPalette
    let onDismiss: () -> Void

    @State private var busySlotId: String? = nil
    @State private var confirmBusySlot: OrbitAccountSlotRecord? = nil

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let snap = store.accountSlotsSnapshot(forHostId: hostId)
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        let pSlots = snap.slots.filter { OrbitAgentLogic.normalizedProviderId($0.provider) == slug }
        let signedInCount = OrbitAccountsQuotaLogic.countSignedInAccounts(pSlots, provider: slug)
        let extraCount = OrbitAccountsQuotaLogic.countExtraManagedSlots(pSlots, provider: slug)
        let cap = store.providerAccountCapability(hostId: hostId, provider: provider)
        let maxExtraSlots = max(1, cap?.maxSlots ?? 3)
        let atAccountCap = extraCount >= maxExtraSlots
        let canOneClickLogin = OrbitMacAppStore.oneClickMultiAccountProviders.contains(provider)
            && store.supportsMultiAccount(hostId: hostId, provider: provider)

        let rawFfiQuotas = store.fleet.quotasByHostId[hostId] ?? []
        let domainQuotas = OrbitKeyedProviderQuota.buildDomainQuotas(from: rawFfiQuotas)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)

        let failover = agentId.flatMap { aid in snap.activeFailovers.first(where: { $0.agentId == aid }) }
        let draftOverride = (agentId == nil) ? store.draftAccountSlotId(hostId: hostId, provider: provider) : nil
        let projectPin = (agentId == nil) ? store.projectAccountSlotId(hostId: hostId, cwd: cwd, provider: provider) : nil

        let resolvedDraft: OrbitResolvedDraftAccount? = (agentId == nil)
            ? OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
                draftOverrideSlotId: draftOverride,
                projectPinnedSlotId: projectPin,
                slotsForProvider: pSlots,
                quotas: domainQuotas,
                newSessionStrategy: snap.newSessionStrategy,
                slotRoles: snap.slotRoles,
                model: model,
                nowMs: nowMs
            )
            : nil

        let activeSlot: OrbitAccountSlotRecord? = {
            if agentId != nil {
                return OrbitAccountsQuotaLogic.resolveActiveSlotForAgent(
                    pinnedSlotId: agentLabels["orbit.account_slot_id"],
                    failoverStatus: failover?.status.rawValue,
                    failoverCurrentSlotId: failover?.currentSlotId,
                    slotsForProvider: pSlots
                )
            }
            return resolvedDraft?.slot
        }()

        let defaultLabel = OrbitL10n.tr("Default")
        let providerName = OrbitMacComposerLogic.providerDisplayName(provider)
        let pendingSwitchSlot = failover?.pendingSwitchSlotId.flatMap { pid in
            pSlots.first(where: { $0.slotId == pid })
        }
        let sessionActivity = store.sessionActivityForAccountSwitch(hostId: hostId, agentId: agentId)
        let sortedSlots = OrbitAccountsQuotaLogic.sortAccountSlots(pSlots, quotas: domainQuotas, nowMs: nowMs)
        let isAutoDraftPolicy = (
            agentId == nil
            && (snap.newSessionStrategy == "least_used_weekly" || snap.newSessionStrategy == "soonest_reset")
            && signedInCount >= 2
        )
        let autoPredictedSlot: OrbitAccountSlotRecord? = isAutoDraftPolicy
            ? OrbitAccountsQuotaLogic.predictAutoSelectedSlot(
                slots: pSlots,
                quotas: domainQuotas,
                strategy: snap.newSessionStrategy,
                slotRoles: snap.slotRoles,
                model: model,
                nowMs: nowMs
            )
            : nil

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                OrbitProviderIcon(provider: provider, size: 12.5)
                Text(providerName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(agentId != nil ? OrbitL10n.tr("This Conversation") : OrbitL10n.tr("New Conversation"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgFaint)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.top, 3)
            .padding(.bottom, 2)

            VStack(spacing: 2) {
                if let pendingSlot = pendingSwitchSlot, let agentId, !agentId.isEmpty {
                    OrbitMacPendingSwitchBanner(
                        targetName: OrbitAccountsQuotaLogic.formatAccountShortLabel(pendingSlot, defaultLabel: defaultLabel),
                        isBusy: busySlotId != nil,
                        palette: palette,
                        onSwitchNow: {
                            executeSwitch(
                                agentId: agentId,
                                slot: pendingSlot,
                                resumePartialTurn: failover?.status == .pausedPartialTurn,
                                timing: "interrupt_now"
                            )
                        },
                        onCancel: {
                            guard busySlotId == nil else { return }
                            busySlotId = pendingSlot.slotId
                            Task { @MainActor in
                                _ = await store.cancelPendingAccountSwitch(hostId: hostId, agentId: agentId)
                                busySlotId = nil
                            }
                        }
                    )
                }

                if let pendingConfirm = confirmBusySlot, let agentId, !agentId.isEmpty {
                    OrbitMacBusySwitchConfirmCard(
                        targetName: OrbitAccountsQuotaLogic.formatAccountShortLabel(pendingConfirm, defaultLabel: defaultLabel),
                        activity: sessionActivity,
                        isBusy: busySlotId != nil,
                        palette: palette,
                        onDefer: {
                            confirmBusySlot = nil
                            executeSwitch(
                                agentId: agentId,
                                slot: pendingConfirm,
                                resumePartialTurn: failover?.status == .pausedPartialTurn,
                                timing: "defer_if_busy"
                            )
                        },
                        onInterruptNow: {
                            confirmBusySlot = nil
                            executeSwitch(
                                agentId: agentId,
                                slot: pendingConfirm,
                                resumePartialTurn: failover?.status == .pausedPartialTurn,
                                timing: "interrupt_now"
                            )
                        },
                        onCancel: {
                            confirmBusySlot = nil
                        }
                    )
                }

                if isAutoDraftPolicy, projectPin == nil, let predicted = autoPredictedSlot {
                    let isAutoActive = (draftOverride == nil)
                    let predictedName = OrbitAccountsQuotaLogic.formatAccountShortLabel(
                        predicted,
                        defaultLabel: defaultLabel
                    )
                    OrbitMacAccountAutoRow(
                        strategy: snap.newSessionStrategy,
                        isSelected: isAutoActive,
                        predictedLabel: predictedName,
                        palette: palette
                    ) {
                        store.setDraftAccountSlot(hostId: hostId, provider: provider, slotId: nil)
                        onDismiss()
                    }
                }

                ForEach(sortedSlots) { slot in
                    let isActive = (activeSlot?.slotId == slot.slotId)
                        && !(isAutoDraftPolicy && projectPin == nil && draftOverride == nil)
                    let isProjectPinned = (agentId == nil && projectPin == slot.slotId)
                    let slotRole = OrbitAccountsQuotaLogic.schedulingRole(for: slot, in: snap.slotRoles)
                    let weeklyRem = OrbitAccountsQuotaLogic.getSlotRemainingPercent(
                        slot: slot,
                        quotas: domainQuotas,
                        model: model,
                        preferWeekly: true
                    )
                    let poolExhausted = OrbitAccountsQuotaLogic.isSlotExhausted(
                        slot: slot,
                        quotas: domainQuotas,
                        nowMs: nowMs,
                        model: model
                    )
                    let primaryResetMs = OrbitAccountsQuotaLogic.getSlotPrimaryResetAtMs(
                        slot: slot,
                        quotas: domainQuotas,
                        model: model,
                        nowMs: nowMs
                    )
                    let compactReset = OrbitSettingsFormatters.formatCompactResetDurationMs(
                        primaryResetMs,
                        nowMs: nowMs
                    )
                    let resetHint = OrbitSettingsFormatters.formatResetCountdownMs(
                        primaryResetMs,
                        nowMs: nowMs
                    ) ?? Self.resolveResetTooltip(
                        for: slot,
                        provider: provider,
                        slug: slug,
                        model: model,
                        domainQuotas: domainQuotas,
                        ffiQuotas: rawFfiQuotas
                    )
                    OrbitMacAccountSlotSwitcherRow(
                        slot: slot,
                        role: slotRole,
                        isActive: isActive,
                        isProjectPinned: isProjectPinned,
                        isBusy: busySlotId == slot.slotId,
                        isAnyBusy: busySlotId != nil,
                        remainingPercent: weeklyRem,
                        isPoolExhausted: poolExhausted,
                        compactReset: compactReset,
                        resetHint: resetHint,
                        palette: palette,
                        onSelect: {
                            handleSelect(
                                slot: slot,
                                activeSlotId: activeSlot?.slotId,
                                projectPinSlotId: projectPin,
                                failover: failover
                            )
                        },
                        onSetDefault: { handleSetDefault(slot: slot) }
                    )
                }
            }

            OrbitHeroPopoverDivider()

            HStack(spacing: 4) {
                if canOneClickLogin {
                    OrbitMacAccountFooterButton(
                        symbol: "plus",
                        title: atAccountCap ? OrbitL10n.tr("Account limit reached") : OrbitL10n.tr("Add Account"),
                        isMuted: atAccountCap,
                        isDisabled: atAccountCap || busySlotId != nil,
                        palette: palette
                    ) {
                        onDismiss()
                        let isExhausted = activeSlot.map {
                            OrbitAccountsQuotaLogic.isSlotExhausted(slot: $0, quotas: domainQuotas, nowMs: nowMs, model: model)
                        } ?? false
                        store.requestAccountSlotLogin(
                            hostId: hostId,
                            provider: provider,
                            slotId: nil,
                            label: nil,
                            switchAgentId: isExhausted ? agentId : nil
                        )
                    }
                }

                Spacer(minLength: 4)

                OrbitMacAccountFooterButton(
                    symbol: nil,
                    trailingSymbol: "arrow.up.right",
                    title: OrbitL10n.tr("Manage"),
                    isMuted: true,
                    isDisabled: false,
                    palette: palette
                ) {
                    onDismiss()
                    store.onOpenSettingsRequested?(.quotas)
                }
            }
        }
        .padding(6)
        .frame(width: Self.popoverWidth)
        .environment(\.orbitPalette, palette)
    }

    static func resolveResetTooltip(
        for slot: OrbitAccountSlotRecord,
        provider: FfiProviderKind,
        slug: String,
        model: String?,
        domainQuotas: [OrbitQuotaSnapshotRecord],
        ffiQuotas: [FfiProviderQuota]
    ) -> String? {
        let isDefault = slot.isSystemDefault || slot.slotId == OrbitAccountsQuotaLogic.defaultSlotId
        guard let ffiQuota = ffiQuotas.first(where: { q in
            guard q.provider == provider else { return false }
            if isDefault {
                return q.accountSlotId == nil || q.accountSlotId?.isEmpty == true || q.accountSlotId == OrbitAccountsQuotaLogic.defaultSlotId
            }
            return q.accountSlotId == slot.slotId
        }) else {
            return nil
        }
        let domainSnap = OrbitAccountsQuotaLogic.findQuotaSnapshot(for: slot, in: domainQuotas)
        let activeLabels = domainSnap.map {
            OrbitAccountsQuotaLogic.activePoolWindowLabels(windows: $0.windows, provider: slug, model: model)
        } ?? []
        let targetWindow = ffiQuota.windows.first(where: { activeLabels.contains($0.label) && $0.resetsAtRfc3339 != nil })
            ?? ffiQuota.windows.first(where: { $0.resetsAtRfc3339 != nil })
        return OrbitSettingsFormatters.formatResetCountdown(targetWindow?.resetsAtRfc3339)
    }

    private func handleSelect(
        slot: OrbitAccountSlotRecord,
        activeSlotId: String?,
        projectPinSlotId: String?,
        failover: OrbitStageFailoverState?
    ) {
        guard busySlotId == nil else { return }
        let needsAuth = slot.authState == .unauthenticated || slot.authState == .authRequired
        if needsAuth {
            onDismiss()
            store.requestAccountSlotLogin(
                hostId: hostId,
                provider: provider,
                slotId: slot.slotId,
                label: slot.label,
                switchAgentId: agentId
            )
            return
        }

        let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(
            slot,
            defaultLabel: OrbitL10n.tr("Default")
        )
        guard let agentId, !agentId.isEmpty else {
            let domainQuotas = OrbitKeyedProviderQuota.buildDomainQuotas(from: store.fleet.quotasByHostId[hostId] ?? [])
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            let isTargetExhausted = OrbitAccountsQuotaLogic.isSlotExhausted(
                slot: slot,
                quotas: domainQuotas,
                nowMs: nowMs,
                model: model
            )
            if let projectPinSlotId, projectPinSlotId == slot.slotId, !isTargetExhausted {
                store.setDraftAccountSlot(hostId: hostId, provider: provider, slotId: nil)
            } else {
                store.setDraftAccountSlot(hostId: hostId, provider: provider, slotId: slot.slotId)
            }
            store.showToast(OrbitL10n.fmt("Next conversation will use %@", displayName), style: .info)
            onDismiss()
            return
        }

        if let activeSlotId, activeSlotId == slot.slotId {
            onDismiss()
            return
        }

        let activity = store.sessionActivityForAccountSwitch(hostId: hostId, agentId: agentId)
        if activity.isBusy && !(failover?.status.isQuotaBlocked ?? false) {
            confirmBusySlot = slot
            return
        }

        executeSwitch(
            agentId: agentId,
            slot: slot,
            resumePartialTurn: failover?.status == .pausedPartialTurn,
            timing: "defer_if_busy"
        )
    }

    private func executeSwitch(
        agentId: String,
        slot: OrbitAccountSlotRecord,
        resumePartialTurn: Bool,
        timing: String
    ) {
        guard busySlotId == nil else { return }
        busySlotId = slot.slotId
        Task { @MainActor in
            let ok = await store.switchConversationAccountSlot(
                hostId: hostId,
                agentId: agentId,
                targetSlot: slot,
                resumePartialTurn: resumePartialTurn,
                timing: timing
            )
            busySlotId = nil
            if ok {
                onDismiss()
            }
        }
    }

    private func handleSetDefault(slot: OrbitAccountSlotRecord) {
        guard busySlotId == nil else { return }
        busySlotId = slot.slotId
        Task { @MainActor in
            _ = await store.setDefaultAccountSlotQuick(
                hostId: hostId,
                provider: provider,
                slot: slot,
                scope: "new_only"
            )
            busySlotId = nil
        }
    }
}

// MARK: - Shared Minimal Account Switcher Rows & Footer Buttons

private struct OrbitMacPendingSwitchBanner: View {
    let targetName: String
    let isBusy: Bool
    let palette: OrbitPalette
    let onSwitchNow: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(OrbitL10n.fmt("Will switch to %@ after this turn", targetName))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button(OrbitL10n.tr("Switch now"), action: onSwitchNow)
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                    .disabled(isBusy)
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .disabled(isBusy)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(palette.accentSky.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.accentSky.opacity(0.22), lineWidth: 0.5)
        )
        .padding(.bottom, 2)
    }
}

private struct OrbitMacBusySwitchConfirmCard: View {
    let targetName: String
    let activity: OrbitMacAppStore.OrbitSessionSwitchActivity
    let isBusy: Bool
    let palette: OrbitPalette
    let onDefer: () -> Void
    let onInterruptNow: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let detail: String = {
            if activity.isAwaitingApproval {
                return OrbitL10n.tr("A permission or question is waiting. Switching now will cancel it.")
            }
            if activity.isBackgroundWaiting {
                return OrbitL10n.tr("Background work is still running. Switching now will interrupt it.")
            }
            return OrbitL10n.fmt("Switch to %@ after this turn finishes, or interrupt immediately.", targetName)
        }()
        VStack(alignment: .leading, spacing: 6) {
            Text(OrbitL10n.tr("Current turn is still active"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(palette.fgSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button(OrbitL10n.tr("Switch after turn"), action: onDefer)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isBusy)
                Button(OrbitL10n.tr("Stop & switch now"), action: onInterruptNow)
                    .buttonStyle(.bordered)
                    .tint(palette.danger)
                    .controlSize(.mini)
                    .disabled(isBusy)
                Spacer(minLength: 0)
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .disabled(isBusy)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(palette.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.warning.opacity(0.28), lineWidth: 0.5)
        )
        .padding(.bottom, 2)
    }
}

private struct OrbitMacAccountAutoRow: View {
    let strategy: String
    let isSelected: Bool
    let predictedLabel: String
    let palette: OrbitPalette
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let title = strategy == "soonest_reset"
            ? OrbitL10n.tr("Auto (Soonest Reset)")
            : OrbitL10n.tr("Auto (Most Quota)")
        Button(action: onSelect) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text("→ \(predictedLabel)")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Group {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 12, alignment: .trailing)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(
                (isSelected ? palette.activeRowFill : (isHovered ? palette.subtleFill : Color.clear)),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct OrbitMacAccountSlotSwitcherRow: View {
    let slot: OrbitAccountSlotRecord
    let role: OrbitAccountSlotSchedulingRole
    let isActive: Bool
    let isProjectPinned: Bool
    let isBusy: Bool
    let isAnyBusy: Bool
    let remainingPercent: Int?
    let isPoolExhausted: Bool
    let compactReset: String?
    let resetHint: String?
    let palette: OrbitPalette
    let onSelect: () -> Void
    let onSetDefault: () -> Void

    @State private var isHovered: Bool = false
    @State private var isDefaultBtnHovered: Bool = false

    var body: some View {
        let needsAuth = slot.authState == .unauthenticated || slot.authState == .authRequired
        let defaultLabel = OrbitL10n.tr("Default")
        let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(
            slot,
            defaultLabel: defaultLabel
        )
        let hasAlias = OrbitAccountsQuotaLogic.hasCustomAccountAlias(slot)
        let showSetDefault = isHovered && !slot.isDefault && !needsAuth && !isAnyBusy

        let rowTooltip: String = {
            var parts: [String] = [displayName]
            if role == .standby {
                parts.append(OrbitL10n.tr("Standby"))
            } else if role == .paused {
                parts.append(OrbitL10n.tr("Manual Only"))
            }
            if let rem = remainingPercent {
                parts.append(OrbitL10n.fmt("%d%% left", rem))
            } else if isPoolExhausted {
                parts.append(OrbitL10n.tr("Exhausted"))
            }
            if let resetHint, !resetHint.isEmpty {
                parts.append(resetHint)
            }
            return parts.joined(separator: " · ")
        }()

        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(displayName)
                                .font(.system(size: 12, weight: isActive ? .medium : .regular))
                                .foregroundStyle(role == .paused && !isActive ? palette.fgMuted : palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            if isProjectPinned {
                                Text(OrbitL10n.tr("Project"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.recessed, in: Capsule())
                            } else if slot.isDefault {
                                Text(OrbitL10n.tr("Default"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        isActive ? palette.recessed : palette.subtleFill,
                                        in: Capsule()
                                    )
                            }
                            if role == .standby {
                                Text(OrbitL10n.tr("Standby"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.fgFaint)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.subtleFill, in: Capsule())
                            } else if role == .paused {
                                Text(OrbitL10n.tr("Manual"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.fgFaint)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.subtleFill, in: Capsule())
                            }
                        }

                        if hasAlias, let email = slot.accountEmail, !email.isEmpty {
                            Text(email)
                                .font(.system(size: 10))
                                .foregroundStyle(palette.fgFaint)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 4)

                    if !showSetDefault {
                        trailingStatusView(needsAuth: needsAuth)
                    }
                }
                .padding(.leading, 9)
                .padding(.trailing, showSetDefault ? 2 : 9)
                .padding(.vertical, 5.5)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isAnyBusy)

            if showSetDefault {
                Button(action: onSetDefault) {
                    Text(OrbitL10n.tr("Set Default"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isDefaultBtnHovered ? palette.fgPrimary : palette.fgSecondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(
                            isDefaultBtnHovered ? palette.activeRowFill : palette.recessed,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(palette.borderDefault.opacity(0.65), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .padding(.trailing, 5)
                .onHover { isDefaultBtnHovered = $0 }
                .help(OrbitL10n.tr("Set as default for new conversations"))
            }
        }
        .background(
            (isActive ? palette.activeRowFill : (isHovered ? palette.subtleFill : Color.clear)),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .onHover { hovering in
            isHovered = hovering
            if !hovering { isDefaultBtnHovered = false }
        }
        .help(rowTooltip)
    }

    @ViewBuilder
    private func trailingStatusView(needsAuth: Bool) -> some View {
        HStack(spacing: 5) {
            if needsAuth {
                Text(OrbitL10n.tr("Sign in"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.warning)
            } else if let rem = remainingPercent {
                let remColor: Color = {
                    if rem <= 10 || (isPoolExhausted && rem <= 0) { return palette.danger }
                    if isPoolExhausted || rem <= 25 { return palette.warning }
                    return palette.fgMuted
                }()
                HStack(spacing: 3) {
                    Text("\(rem)%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(remColor)
                    if let compactReset, !compactReset.isEmpty {
                        Text("· \(compactReset)")
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgFaint)
                    }
                }
            } else if isPoolExhausted {
                HStack(spacing: 3) {
                    Text(OrbitL10n.tr("Exhausted"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.warning)
                    if let compactReset, !compactReset.isEmpty {
                        Text("· \(compactReset)")
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgFaint)
                    }
                }
            }

            Group {
                if isBusy {
                    OrbitMacActivitySpinner(.compact)
                } else if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                } else {
                    Color.clear
                }
            }
            .frame(width: 11, height: 11, alignment: .trailing)
        }
    }
}

private struct OrbitMacAccountFooterButton: View {
    let symbol: String?
    var trailingSymbol: String? = nil
    let title: String
    let isMuted: Bool
    let isDisabled: Bool
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10.5, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                if let trailingSymbol {
                    Image(systemName: trailingSymbol)
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .foregroundStyle(
                isDisabled
                    ? palette.fgFaint
                    : (isHovered ? palette.fgPrimary : (isMuted ? palette.fgMuted : palette.fgSecondary))
            )
            .padding(.horizontal, 8)
            .frame(height: 25)
            .background(
                (isHovered && !isDisabled) ? palette.subtleFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}
