import AppKit
import Observation
import OrbitAppleDesign
import SwiftUI

// MARK: - Stage Quota / Rate-Limit / Account Failover Dock (All 6 Active States)

public struct OrbitMacStageFailoverDock: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let hostId: String
    public let agentId: String
    public var bottomSpacing: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var snapshot: OrbitAccountSlotsSnapshot?
    @State private var busyActionKey: String?
    @State private var isDismissedLocally: Bool = false
    @State private var lastFailoverEpoch: UInt64 = 0
    @State private var trackedScopeKey: String = ""

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hostId: String,
        agentId: String,
        bottomSpacing: CGFloat = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.hostId = hostId
        self.agentId = agentId
        self.bottomSpacing = bottomSpacing
    }

    private struct QuotaTriggerSignature: Equatable {
        let provider: FfiProviderKind
        let accountSlotId: String?
        let status: FfiQuotaProbeStatus
        let error: String?
        let depletedWindowCount: Int
        let depletedWindowResets: [String?]
        let creditsDepleted: Bool
    }

    private struct FailoverTriggerKey: Equatable {
        let hostId: String
        let agentId: String
        let connectionState: FfiConnectionState?
        let agentProvider: FfiProviderKind?
        let agentAttentionLabel: String?
        let agentStatusLabel: String?
        let agentWaitingOn: FfiAgentWaitingSummary?
        let quotaSignatures: [QuotaTriggerSignature]
        let isAccountLoginModalOpen: Bool
    }

    private var hostDetail: FfiHostDetail? {
        store.fleet.hostDetailsById[hostId]
    }

    private var failoverTriggerKey: FailoverTriggerKey {
        // Read narrow deduplicated projections (`stageStore.agentCard`, `fleet.quotasByHostId`,
        // `fleet.connectionStateByHostId`) instead of `store.fleet.hostDetailsById[hostId]` so
        // sibling-session updates never invalidate this always-mounted dock during idle streaming.
        let stageCard: FfiAgentCard? = {
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            return store.stagePool.existingStore(for: scope)?.agentCard
        }()
        let agent = stageCard ?? hostDetail?.agents.first(where: { $0.agentId == agentId })
        let connectionState = store.fleet.connectionStateByHostId[hostId] ?? hostDetail?.host.connectionState
        let hostQuotas = store.fleet.quotasByHostId[hostId]
        let relevantQuotas: [FfiProviderQuota] = {
            guard let quotas = hostQuotas else { return [] }
            if let provider = agent?.provider {
                return quotas.filter { $0.provider == provider }
            }
            return quotas
        }()
        let quotaSignatures = relevantQuotas.map { quota -> QuotaTriggerSignature in
            let depletedWindows = quota.windows.filter { !$0.unknown && $0.usedPercent >= 95.0 }
            return QuotaTriggerSignature(
                provider: quota.provider,
                accountSlotId: quota.accountSlotId,
                status: quota.status,
                error: quota.error,
                depletedWindowCount: depletedWindows.count,
                depletedWindowResets: depletedWindows.map(\.resetsAtRfc3339),
                creditsDepleted: (quota.creditsRemaining ?? 1.0) <= 0.0
            )
        }
        return FailoverTriggerKey(
            hostId: hostId,
            agentId: agentId,
            connectionState: connectionState,
            agentProvider: agent?.provider,
            agentAttentionLabel: agent?.attentionLabel,
            agentStatusLabel: agent?.statusLabel,
            agentWaitingOn: agent?.waitingOn,
            quotaSignatures: quotaSignatures,
            isAccountLoginModalOpen: store.ui.accountLoginRequest != nil
        )
    }

    /// Gates `fetchAccountSlotsSnapshot` strictly on actual quota depletion, probe error,
    /// failover/rate-limit attention/status signals, or open account login flows (`P2-PERF-05`).
    private static func hasFailoverAttentionSignal(_ key: FailoverTriggerKey) -> Bool {
        if key.isAccountLoginModalOpen {
            return true
        }
        if key.quotaSignatures.contains(where: {
            $0.depletedWindowCount > 0
                || $0.creditsDepleted
                || ($0.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        }) {
            return true
        }
        let keywords = [
            "quota", "rate", "limit", "exhaust", "account", "slot",
            "failover", "backoff", "pause", "reconcile", "login", "auth", "credit", "429"
        ]
        if let rawLabel = key.agentAttentionLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawLabel.isEmpty {
            if rawLabel == "error" || keywords.contains(where: { rawLabel.contains($0) }) {
                return true
            }
        }
        if let rawStatus = key.agentStatusLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawStatus.isEmpty {
            if keywords.contains(where: { rawStatus.contains($0) }) {
                return true
            }
        }
        return false
    }

    private var transitionalFailoverPollKey: String {
        guard OrbitMacAppVisibilityState.shared.isVisible,
              let failover = activeFailover,
              failover.status == .switching || failover.status == .burstBackoff else {
            return ""
        }
        return "\(hostId)::\(agentId)::\(failover.status.rawValue)::\(failover.epoch)"
    }

    private var activeFailover: OrbitStageFailoverState? {
        let liveFound = store.accountSlotsSnapshot(forHostId: hostId).activeFailovers.first(where: { $0.agentId == agentId })
        let localFound = snapshot?.activeFailovers.first(where: { $0.agentId == agentId })
        guard let found = liveFound ?? localFound,
              found.status.isActive || (found.pendingSwitchSlotId?.isEmpty == false) else {
            return nil
        }
        return found
    }

    private func computeProviderSlots(
        for failover: OrbitStageFailoverState,
        quotas: [OrbitQuotaSnapshotRecord],
        nowMs: Int64
    ) -> [OrbitAccountSlotRecord] {
        let allSlots: [OrbitAccountSlotRecord] = {
            if let local = snapshot?.slots, !local.isEmpty { return local }
            return store.accountSlotsSnapshot(forHostId: hostId).slots
        }()
        let matching = allSlots.filter {
            $0.provider.lowercased() == failover.provider.lowercased()
                && $0.authState != .unauthenticated
        }
        return OrbitAccountsQuotaLogic.sortAccountSlots(
            matching,
            quotas: quotas,
            nowMs: nowMs
        )
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let triggerKey = failoverTriggerKey
        let pollKey = transitionalFailoverPollKey

        Group {
            if let failover = activeFailover, !isDismissedLocally {
                failoverCard(for: failover, palette: palette)
                    .padding(.bottom, bottomSpacing)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .move(edge: .bottom))
                    )
            }
        }
        .environment(\.orbitPalette, palette)
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: activeFailover?.id)
        .task(id: triggerKey) {
            let currentScopeKey = "\(hostId)::\(agentId)"
            let scopeChanged = trackedScopeKey != currentScopeKey
            if scopeChanged {
                trackedScopeKey = currentScopeKey
                isDismissedLocally = false
                lastFailoverEpoch = 0
                snapshot = nil
            }
            guard !hostId.isEmpty, !agentId.isEmpty else {
                snapshot = nil
                return
            }
            let hasActiveFailoverInSnapshot = snapshot?.activeFailovers.contains(where: {
                $0.agentId == agentId && $0.status.isActive
            }) == true
            // Always run one initial in-memory FFI read on scope change so an already-active
            // failover state surfaces immediately even before a new attention/quota signal arrives.
            guard scopeChanged || hasActiveFailoverInSnapshot || Self.hasFailoverAttentionSignal(triggerKey) else {
                return
            }
            await refreshFailoverSnapshot()
        }
        .task(id: pollKey) {
            guard !pollKey.isEmpty, !hostId.isEmpty, !agentId.isEmpty else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                } catch {
                    return
                }
                await refreshFailoverSnapshot()
                guard let current = activeFailover,
                      current.status == .switching || current.status == .burstBackoff else {
                    return
                }
            }
        }
    }

    private func refreshFailoverSnapshot() async {
        let expectedHostId = hostId
        let expectedAgentId = agentId
        let loaded = await store.fetchAccountSlotsSnapshot(hostId: expectedHostId)
        guard !Task.isCancelled, hostId == expectedHostId, agentId == expectedAgentId else { return }
        snapshot = loaded
        if let nextFailover = loaded?.activeFailovers.first(where: { $0.agentId == expectedAgentId }),
           nextFailover.epoch != lastFailoverEpoch {
            lastFailoverEpoch = nextFailover.epoch
            isDismissedLocally = false
        }
    }

    @ViewBuilder
    private func failoverCard(for failover: OrbitStageFailoverState, palette: OrbitPalette) -> some View {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let quotas = OrbitStageFailoverLogic.convertQuotas(hostDetail?.quotas ?? [])
        let allSlots: [OrbitAccountSlotRecord] = {
            if let local = snapshot?.slots, !local.isEmpty { return local }
            return store.accountSlotsSnapshot(forHostId: hostId).slots
        }()
        let sortedSlots = computeProviderSlots(for: failover, quotas: quotas, nowMs: nowMs)
        let effectiveCandidates = OrbitStageFailoverLogic.resolveEffectiveCandidates(
            failover: failover,
            allSlots: allSlots,
            quotas: quotas,
            nowMs: nowMs,
            defaultLabel: OrbitL10n.tr("Default")
        )
        let signedInCount = sortedSlots.count
        let headline = OrbitStageFailoverLogic.headline(
            for: failover,
            signedInSlotCount: signedInCount,
            effectiveCandidates: effectiveCandidates,
            nowMs: nowMs
        )
        let subline = OrbitStageFailoverLogic.subline(
            for: failover,
            signedInSlotCount: signedInCount,
            nowMs: nowMs
        )
        let tintColor: Color = failover.status.isDangerTone
            ? palette.danger
            : (failover.status == .switching ? palette.accentSky : palette.warning)
        let isBusy = busyActionKey != nil
        let isPausedPartial = failover.status == .pausedPartialTurn
        if failover.status == .idle,
           let pendingSlotId = failover.pendingSwitchSlotId,
           !pendingSlotId.isEmpty {
            let pendingSlot = allSlots.first(where: { $0.slotId == pendingSlotId })
            let pendingLabel = pendingSlot.map {
                OrbitAccountsQuotaLogic.formatAccountShortLabel($0, defaultLabel: OrbitL10n.tr("Default"))
            } ?? pendingSlotId
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.fmt("Will switch to %@ after this turn", pendingLabel))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button {
                    guard busyActionKey == nil, let slot = pendingSlot else { return }
                    busyActionKey = "pending:now"
                    Task { @MainActor in
                        defer { busyActionKey = nil }
                        _ = await store.switchConversationAccountSlot(
                            hostId: hostId,
                            agentId: agentId,
                            targetSlot: slot,
                            resumePartialTurn: false,
                            timing: "interrupt_now"
                        )
                    }
                } label: {
                    Text(OrbitL10n.tr("Switch now"))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy || pendingSlot == nil)
                Button {
                    guard busyActionKey == nil else { return }
                    busyActionKey = "pending:cancel"
                    Task { @MainActor in
                        defer { busyActionKey = nil }
                        _ = await store.cancelPendingAccountSwitch(hostId: hostId, agentId: agentId)
                    }
                } label: {
                    Text(OrbitL10n.tr("Cancel"))
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .disabled(isBusy)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .orbitLiquidGlassSurface(cornerRadius: 16)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(palette.accentSky.opacity(palette.isDark ? 0.34 : 0.28), lineWidth: 0.75)
            )
        } else {

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                statusLeadingGlyph(for: failover, tintColor: tintColor)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(headline)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .fixedSize(horizontal: false, vertical: true)

                        statusPill(for: failover.status, tintColor: tintColor)
                    }

                    if let subline, !subline.isEmpty {
                        Text(subline)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                // Manual Account Slot Switcher (available across failover states)
                if !sortedSlots.isEmpty && failover.status != .switching {
                    manualSlotSwitcherMenu(
                        failover: failover,
                        slots: sortedSlots,
                        quotas: quotas,
                        isPausedPartial: isPausedPartial,
                        disabled: isBusy,
                        palette: palette
                    )
                }
            }

            // Action row covering all 6 states + external relogin + 3-way reconciliation
            failoverActionRow(
                failover: failover,
                effectiveCandidates: effectiveCandidates,
                isPausedPartial: isPausedPartial,
                isBusy: isBusy,
                palette: palette
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(tintColor.opacity(palette.isDark ? 0.34 : 0.28), lineWidth: 0.75)
        )
        }
    }

    @ViewBuilder
    private func statusLeadingGlyph(for failover: OrbitStageFailoverState, tintColor: Color) -> some View {
        if failover.status == .switching || failover.status == .burstBackoff {
            OrbitMacActivitySpinner(.compact)
                .frame(width: 14, height: 14)
        } else {
            Image(systemName: failover.status.isDangerTone ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tintColor)
        }
    }

    @ViewBuilder
    private func statusPill(for status: OrbitStageFailoverStatus, tintColor: Color) -> some View {
        let label: String = {
            switch status {
            case .idle: return ""
            case .burstBackoff: return OrbitL10n.tr("Backoff")
            case .offerAvailable: return OrbitL10n.tr("Spare Ready")
            case .switching: return OrbitL10n.tr("Switching")
            case .pausedPartialTurn: return OrbitL10n.tr("Paused")
            case .deliveryUncertain: return OrbitL10n.tr("Reconcile")
            case .allExhausted: return OrbitL10n.tr("Exhausted")
            }
        }()
        if !label.isEmpty {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tintColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(tintColor.opacity(0.12), in: Capsule())
        }
    }

    @ViewBuilder
    private func manualSlotSwitcherMenu(
        failover: OrbitStageFailoverState,
        slots: [OrbitAccountSlotRecord],
        quotas: [OrbitQuotaSnapshotRecord],
        isPausedPartial: Bool,
        disabled: Bool,
        palette: OrbitPalette
    ) -> some View {
        Menu {
            ForEach(slots) { slot in
                let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(
                    slot,
                    defaultLabel: OrbitL10n.tr("Default")
                )
                let remPct = OrbitAccountsQuotaLogic.getSlotRemainingPercent(slot: slot, quotas: quotas)
                let isCurrent = slot.slotId == failover.currentSlotId
                Button {
                    triggerFailoverAction(
                        key: "switch:\(slot.slotId)",
                        targetSlotId: slot.slotId,
                        action: isPausedPartial ? "switch_and_resume" : "switch"
                    )
                } label: {
                    let suffix = remPct.map { " (\($0)%)" } ?? ""
                    let prefix = isCurrent ? "✓ " : ""
                    Text("\(prefix)\(displayName)\(suffix)")
                }
            }

            Divider()

            Button {
                triggerRefreshLogin(for: failover)
            } label: {
                Label(OrbitL10n.tr("Refresh login & quotas"), systemImage: "arrow.clockwise")
            }

            if let providerKind = OrbitStageFailoverLogic.parseProviderKind(from: failover.provider) {
                Button {
                    openAddAccountLogin(provider: providerKind)
                } label: {
                    Label(OrbitL10n.tr("Sign in another account…"), systemImage: "plus")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "person.2")
                    .font(.system(size: 11, weight: .medium))
                Text(OrbitL10n.tr("Accounts"))
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(palette.fgSecondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(disabled)
    }

    @ViewBuilder
    private func failoverActionRow(
        failover: OrbitStageFailoverState,
        effectiveCandidates: [OrbitStageFailoverCandidate],
        isPausedPartial: Bool,
        isBusy: Bool,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 6) {
            if failover.defaultCredentialChanged {
                let detectedLabel = failover.detectedDefaultAccount
                    ?? effectiveCandidates.first?.label
                    ?? OrbitStageFailoverLogic.displayProviderLabel(for: failover.provider)
                Button {
                    triggerFailoverAction(
                        key: "relogin",
                        targetSlotId: OrbitAccountsQuotaLogic.defaultSlotId,
                        action: "apply_new_login"
                    )
                } label: {
                    HStack(spacing: 5) {
                        if busyActionKey == "relogin" {
                            OrbitMacActivitySpinner(.inline)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(OrbitL10n.fmt("Apply new login (%@)", detectedLabel))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isBusy)
            } else if failover.status == .deliveryUncertain {
                let targetCand = effectiveCandidates.first
                Button {
                    if let cand = targetCand {
                        triggerFailoverAction(
                            key: "reconcile:continue",
                            targetSlotId: cand.slotId,
                            action: "continue_on_new_slot"
                        )
                    } else {
                        triggerFailoverAction(
                            key: "reconcile:resend",
                            targetSlotId: nil,
                            action: "manual_resend"
                        )
                    }
                } label: {
                    HStack(spacing: 5) {
                        if busyActionKey == "reconcile:continue" || busyActionKey == "reconcile:resend" {
                            OrbitMacActivitySpinner(.inline)
                        }
                        Text(
                            targetCand != nil
                                ? OrbitL10n.tr("Continue on new slot")
                                : OrbitL10n.tr("Resend prompt")
                        )
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isBusy)

                Button {
                    triggerFailoverAction(
                        key: "reconcile:keep",
                        targetSlotId: nil,
                        action: "keep_original"
                    )
                } label: {
                    HStack(spacing: 5) {
                        if busyActionKey == "reconcile:keep" {
                            OrbitMacActivitySpinner(.inline)
                        }
                        Text(OrbitL10n.tr("Keep original"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)

                Spacer(minLength: 4)

                Button {
                    triggerFailoverAction(
                        key: "reconcile:dismiss",
                        targetSlotId: nil,
                        action: "dismiss"
                    )
                } label: {
                    HStack(spacing: 5) {
                        if busyActionKey == "reconcile:dismiss" {
                            OrbitMacActivitySpinner(.inline)
                        }
                        Text(OrbitL10n.tr("Dismiss"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
            } else {
                if failover.status == .offerAvailable
                    || failover.status == .pausedPartialTurn
                    || failover.status == .allExhausted {
                    ForEach(Array(effectiveCandidates.prefix(3).enumerated()), id: \.element.id) { idx, cand in
                        let key = "switch:\(cand.slotId)"
                        let labelText = isPausedPartial
                            ? OrbitL10n.fmt("Switch & resume (%@)", cand.label)
                            : OrbitL10n.fmt("Switch to %@", cand.label)
                        if idx == 0 {
                            Button {
                                triggerFailoverAction(
                                    key: key,
                                    targetSlotId: cand.slotId,
                                    action: isPausedPartial ? "switch_and_resume" : "switch"
                                )
                            } label: {
                                candidateButtonLabel(
                                    text: labelText,
                                    remainingPercent: cand.remainingPercent,
                                    loading: busyActionKey == key
                                )
                            }
                            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                            .disabled(isBusy)
                        } else {
                            Button {
                                triggerFailoverAction(
                                    key: key,
                                    targetSlotId: cand.slotId,
                                    action: isPausedPartial ? "switch_and_resume" : "switch"
                                )
                            } label: {
                                candidateButtonLabel(
                                    text: labelText,
                                    remainingPercent: cand.remainingPercent,
                                    loading: busyActionKey == key
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)
                        }
                    }

                    if effectiveCandidates.isEmpty {
                        if let providerKind = OrbitStageFailoverLogic.parseProviderKind(from: failover.provider) {
                            Button {
                                openAddAccountLogin(provider: providerKind)
                            } label: {
                                Label(OrbitL10n.tr("Sign in another & continue"), systemImage: "plus")
                            }
                            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                            .disabled(isBusy)
                        }

                        Button {
                            triggerRefreshLogin(for: failover)
                        } label: {
                            HStack(spacing: 5) {
                                if busyActionKey == "refresh" {
                                    OrbitMacActivitySpinner(.inline)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11))
                                }
                                Text(OrbitL10n.tr("Refresh login"))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy)
                    } else if let providerKind = OrbitStageFailoverLogic.parseProviderKind(from: failover.provider) {
                        Button {
                            openAddAccountLogin(provider: providerKind)
                        } label: {
                            Label(OrbitL10n.tr("Add account"), systemImage: "plus")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy)
                    }
                }

                Spacer(minLength: 4)

                if failover.status != .switching {
                    Button {
                        isDismissedLocally = true
                    } label: {
                        Text(OrbitL10n.tr("Dismiss"))
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .disabled(isBusy)
                }
            }
        }
    }

    @ViewBuilder
    private func candidateButtonLabel(text: String, remainingPercent: Double?, loading: Bool) -> some View {
        HStack(spacing: 5) {
            if loading {
                OrbitMacActivitySpinner(.inline)
            } else {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(text)
                .lineLimit(1)
            if let pct = remainingPercent, pct.isFinite {
                let clamped = Int(max(0, min(100, pct)).rounded())
                Text("\(clamped)%")
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .opacity(0.82)
            }
        }
    }

    private func triggerFailoverAction(key: String, targetSlotId: String?, action: String) {
        guard busyActionKey == nil else { return }
        let expectedHostId = hostId
        let expectedAgentId = agentId
        busyActionKey = key
        Task { @MainActor in
            defer { busyActionKey = nil }
            await store.reconcileFailover(
                hostId: expectedHostId,
                agentId: expectedAgentId,
                targetSlotId: targetSlotId,
                action: action
            )
            let updated = await store.fetchAccountSlotsSnapshot(hostId: expectedHostId)
            guard hostId == expectedHostId else { return }
            snapshot = updated
        }
    }

    private func triggerRefreshLogin(for failover: OrbitStageFailoverState) {
        guard busyActionKey == nil else { return }
        let expectedHostId = hostId
        let expectedAgentId = agentId
        busyActionKey = "refresh"
        Task { @MainActor in
            defer { busyActionKey = nil }
            let latestSnap = await store.refreshQuotasAndAccountSlotsSnapshot(hostId: expectedHostId)
            guard hostId == expectedHostId else { return }
            snapshot = latestSnap
            let latestSlots = latestSnap?.slots ?? []
            let latestQuotas = OrbitStageFailoverLogic.convertQuotas(hostDetail?.quotas ?? [])
            if let targetSlot = OrbitStageFailoverLogic.resolveRefreshLoginTargetSlot(
                failover: failover,
                allSlots: latestSlots,
                quotas: latestQuotas
            ) {
                await store.reconcileFailover(
                    hostId: expectedHostId,
                    agentId: expectedAgentId,
                    targetSlotId: targetSlot,
                    action: failover.status == .pausedPartialTurn ? "switch_and_resume" : "switch"
                )
                let refreshed = await store.fetchAccountSlotsSnapshot(hostId: expectedHostId)
                guard hostId == expectedHostId else { return }
                snapshot = refreshed
            } else {
                store.showToast(OrbitL10n.tr("Refreshed account quotas"), style: .info)
            }
        }
    }

    private func openAddAccountLogin(provider: FfiProviderKind) {
        store.ui.accountLoginRequest = OrbitMacAccountLoginRequest(
            hostId: hostId,
            provider: provider,
            slotId: nil,
            methodId: nil,
            label: nil,
            switchAgentId: agentId
        )
    }
}
