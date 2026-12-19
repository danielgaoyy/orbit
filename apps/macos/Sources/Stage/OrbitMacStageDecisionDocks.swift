import AppKit
import Observation
import SwiftUI

// MARK: - 1. Bounded 32-Entry LRU Draft Cache for Editable Plan Approvals

@MainActor
public final class OrbitPlanDraftCache {
    public struct Entry: Equatable, Sendable {
        public enum TabMode: String, CaseIterable, Equatable, Hashable, Sendable {
            case preview
            case edit
        }

        public var markdown: String
        public var feedback: String
        public var tabMode: TabMode
        public var isFeedbackOpen: Bool
        public var isExpanded: Bool

        public init(
            markdown: String,
            feedback: String = "",
            tabMode: TabMode = .preview,
            isFeedbackOpen: Bool = false,
            isExpanded: Bool = false
        ) {
            self.markdown = markdown
            self.feedback = feedback
            self.tabMode = tabMode
            self.isFeedbackOpen = isFeedbackOpen
            self.isExpanded = isExpanded
        }
    }

    public static let shared = OrbitPlanDraftCache(maxEntries: 32)

    public let maxEntries: Int
    private var order: [String] = []
    private var entries: [String: Entry] = [:]

    public init(maxEntries: Int = 32) {
        self.maxEntries = max(1, maxEntries)
    }

    public var count: Int { entries.count }

    public func entry(for requestId: String) -> Entry? {
        guard !requestId.isEmpty, let existing = entries[requestId] else { return nil }
        touch(requestId)
        return existing
    }

    public func save(_ entry: Entry, for requestId: String) {
        guard !requestId.isEmpty else { return }
        entries[requestId] = entry
        touch(requestId)
        while order.count > maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    public func remove(for requestId: String) {
        entries.removeValue(forKey: requestId)
        if let idx = order.firstIndex(of: requestId) {
            order.remove(at: idx)
        }
    }

    public func clear() {
        order.removeAll()
        entries.removeAll()
    }

    private func touch(_ key: String) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }
}

// MARK: - 2. Stage Quota / Rate-Limit / Account Failover Dock (All 6 Active States)

public struct OrbitMacStageFailoverDock: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let hostId: String
    public let agentId: String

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
        agentId: String
    ) {
        self.store = store
        self.preferences = preferences
        self.hostId = hostId
        self.agentId = agentId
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
        let agentWaitingOn: FfiAgentWaitingSummary?
        let quotaSignatures: [QuotaTriggerSignature]
        let isAccountLoginModalOpen: Bool
    }

    private var hostDetail: FfiHostDetail? {
        store.fleet.hostDetailsById[hostId]
    }

    private var failoverTriggerKey: FailoverTriggerKey {
        let detail = hostDetail
        let agent = detail?.agents.first(where: { $0.agentId == agentId })
        let relevantQuotas: [FfiProviderQuota] = {
            guard let quotas = detail?.quotas else { return [] }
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
            connectionState: detail?.host.connectionState,
            agentProvider: agent?.provider,
            agentAttentionLabel: agent?.attentionLabel,
            agentWaitingOn: agent?.waitingOn,
            quotaSignatures: quotaSignatures,
            isAccountLoginModalOpen: store.ui.accountLoginRequest != nil
        )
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
        guard let found = snapshot?.activeFailovers.first(where: { $0.agentId == agentId }),
              found.status.isActive else {
            return nil
        }
        return found
    }

    private func computeProviderSlots(
        for failover: OrbitStageFailoverState,
        quotas: [OrbitQuotaSnapshotRecord],
        nowMs: Int64
    ) -> [OrbitAccountSlotRecord] {
        let allSlots = snapshot?.slots ?? []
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
        let triggerKey = failoverTriggerKey
        let pollKey = transitionalFailoverPollKey

        Group {
            if let failover = activeFailover, !isDismissedLocally {
                failoverCard(for: failover)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .move(edge: .bottom))
                    )
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: activeFailover?.id)
        .task(id: triggerKey) {
            let currentScopeKey = "\(hostId)::\(agentId)"
            if trackedScopeKey != currentScopeKey {
                trackedScopeKey = currentScopeKey
                isDismissedLocally = false
                lastFailoverEpoch = 0
            }
            guard !hostId.isEmpty, !agentId.isEmpty else {
                snapshot = nil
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
        let loaded = await store.fetchAccountSlotsSnapshot(hostId: hostId)
        guard !Task.isCancelled else { return }
        snapshot = loaded
        if let nextFailover = loaded?.activeFailovers.first(where: { $0.agentId == agentId }),
           nextFailover.epoch != lastFailoverEpoch {
            lastFailoverEpoch = nextFailover.epoch
            isDismissedLocally = false
        }
    }

    @ViewBuilder
    private func failoverCard(for failover: OrbitStageFailoverState) -> some View {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let quotas = OrbitStageFailoverLogic.convertQuotas(hostDetail?.quotas ?? [])
        let allSlots = snapshot?.slots ?? []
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
            ? Color(nsColor: .systemRed)
            : (failover.status == .switching ? Color.accentColor : Color(nsColor: .systemOrange))
        let isBusy = busyActionKey != nil
        let isPausedPartial = failover.status == .pausedPartialTurn

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                statusLeadingGlyph(for: failover, tintColor: tintColor)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(headline)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .fixedSize(horizontal: false, vertical: true)

                        statusPill(for: failover.status, tintColor: tintColor)
                    }

                    if let subline, !subline.isEmpty {
                        Text(subline)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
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
                        disabled: isBusy
                    )
                }
            }

            // Action row covering all 6 states + external relogin + 3-way reconciliation
            failoverActionRow(
                failover: failover,
                effectiveCandidates: effectiveCandidates,
                isPausedPartial: isPausedPartial,
                isBusy: isBusy
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(tintColor.opacity(colorScheme == .dark ? 0.34 : 0.28), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func statusLeadingGlyph(for failover: OrbitStageFailoverState, tintColor: Color) -> some View {
        if failover.status == .switching || failover.status == .burstBackoff {
            ProgressView()
                .controlSize(.small)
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
        disabled: Bool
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
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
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
        isBusy: Bool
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
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(OrbitL10n.fmt("Apply new login (%@)", detectedLabel))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)
            } else if failover.status == .deliveryUncertain {
                // Explicit 3-way reconcile actions: Continue on new slot / Keep original / Dismiss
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
                            ProgressView().controlSize(.mini)
                        }
                        Text(
                            targetCand != nil
                                ? OrbitL10n.tr("Continue on new slot")
                                : OrbitL10n.tr("Resend prompt")
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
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
                            ProgressView().controlSize(.mini)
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
                            ProgressView().controlSize(.mini)
                        }
                        Text(OrbitL10n.tr("Dismiss"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
            } else {
                // Candidate quick-switch buttons for offerAvailable / pausedPartialTurn / allExhausted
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
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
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
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isBusy)
                        }

                        Button {
                            triggerRefreshLogin(for: failover)
                        } label: {
                            HStack(spacing: 5) {
                                if busyActionKey == "refresh" {
                                    ProgressView().controlSize(.mini)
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
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .disabled(isBusy)
                }
            }
        }
    }

    @ViewBuilder
    private func candidateButtonLabel(text: String, remainingPercent: Double?, loading: Bool) -> some View {
        HStack(spacing: 5) {
            if loading {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            Text(text)
                .lineLimit(1)
            if let pct = remainingPercent, pct.isFinite {
                let clamped = Int(max(0, min(100, pct)).rounded())
                Text("\(clamped)%")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
                    .opacity(0.82)
            }
        }
    }

    private func triggerFailoverAction(key: String, targetSlotId: String?, action: String) {
        guard busyActionKey == nil else { return }
        busyActionKey = key
        Task { @MainActor in
            await store.reconcileFailover(
                hostId: hostId,
                agentId: agentId,
                targetSlotId: targetSlotId,
                action: action
            )
            let updated = await store.fetchAccountSlotsSnapshot(hostId: hostId)
            snapshot = updated
            busyActionKey = nil
        }
    }

    private func triggerRefreshLogin(for failover: OrbitStageFailoverState) {
        guard busyActionKey == nil else { return }
        busyActionKey = "refresh"
        Task { @MainActor in
            let latestSnap = await store.refreshQuotasAndAccountSlotsSnapshot(hostId: hostId)
            snapshot = latestSnap
            let latestSlots = latestSnap?.slots ?? []
            let latestQuotas = OrbitStageFailoverLogic.convertQuotas(hostDetail?.quotas ?? [])
            if let targetSlot = OrbitStageFailoverLogic.resolveRefreshLoginTargetSlot(
                failover: failover,
                allSlots: latestSlots,
                quotas: latestQuotas
            ) {
                await store.reconcileFailover(
                    hostId: hostId,
                    agentId: agentId,
                    targetSlotId: targetSlot,
                    action: failover.status == .pausedPartialTurn ? "switch_and_resume" : "switch"
                )
                snapshot = await store.fetchAccountSlotsSnapshot(hostId: hostId)
            } else {
                store.showToast(OrbitL10n.tr("Refreshed account quotas"), style: .info)
            }
            busyActionKey = nil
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

// MARK: - 3. Unified Pending Decisions Deck (< 1/N >, Escalated Subagents, Guardian, Safe Batch, Interactive Questions)

private struct OrbitQuestionDraftState: Equatable {
    var selections: [Int: [String]] = [:]
    var customAnswers: [Int: String] = [:]
    var useCustom: [Int: Bool] = [:]

    mutating func toggleOption(_ option: String, at qIdx: Int, isMultiSelect: Bool) {
        var current = selections[qIdx] ?? []
        if !isMultiSelect {
            selections[qIdx] = [option]
            useCustom[qIdx] = false
        } else {
            if let existing = current.firstIndex(of: option) {
                current.remove(at: existing)
            } else {
                current.append(option)
            }
            selections[qIdx] = current
        }
    }

    mutating func updateCustom(_ value: String, at qIdx: Int, isMultiSelect: Bool) {
        customAnswers[qIdx] = value
        if !isMultiSelect {
            let hasText = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasText {
                selections[qIdx] = []
            }
            useCustom[qIdx] = hasText
        }
    }

    mutating func activateCustomIfNonEmpty(at qIdx: Int, isMultiSelect: Bool) {
        guard !isMultiSelect else { return }
        let trimmed = (customAnswers[qIdx] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        selections[qIdx] = []
        useCustom[qIdx] = true
    }

    func resolveAnswers(for questions: [FfiQuestionItem]) -> [[String]] {
        questions.enumerated().map { idx, q in
            let custom = (customAnswers[idx] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = selections[idx] ?? []
            if !q.isMultiSelect {
                let customActive = useCustom[idx] ?? (chosen.isEmpty && !custom.isEmpty)
                if customActive && !custom.isEmpty {
                    return [custom]
                }
                return chosen
            }
            if !custom.isEmpty && !chosen.contains(custom) {
                return chosen + [custom]
            }
            return chosen
        }
    }
}

private struct OrbitEscalatedSubagentContext: Equatable {
    let hostId: String
    let agentId: String
    let title: String
    let avatarSeed: String
    let avatarAsset: OrbitSubagentAvatarAsset?
    let cwd: String
}

private struct OrbitEscalatedSubagentPermission: Equatable {
    let subagent: OrbitEscalatedSubagentContext
    let item: FfiTimelineItem
}

private enum OrbitUnifiedDecisionItem: Identifiable, Equatable {
    case permission(
        queueKey: String,
        sortGroup: Int,
        orderSeq: UInt64,
        targetHostId: String,
        targetAgentId: String,
        targetCwd: String,
        requestId: String,
        title: String,
        commandOrPath: String,
        detail: FfiToolCallDetail,
        allowedDecisions: [String],
        guardianAssessment: FfiGuardianAssessment?,
        planApproval: FfiPlanApprovalPayload?,
        diffFiles: [FfiDiffFile],
        subagent: OrbitEscalatedSubagentContext?
    )
    case question(
        queueKey: String,
        sortGroup: Int,
        orderSeq: UInt64,
        targetHostId: String,
        targetAgentId: String,
        requestId: String,
        questions: [FfiQuestionItem]
    )

    var id: String {
        switch self {
        case let .permission(queueKey, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return queueKey
        case let .question(queueKey, _, _, _, _, _, _):
            return queueKey
        }
    }

    var sortGroup: Int {
        switch self {
        case let .permission(_, sortGroup, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return sortGroup
        case let .question(_, sortGroup, _, _, _, _, _):
            return sortGroup
        }
    }

    var orderSeq: UInt64 {
        switch self {
        case let .permission(_, _, orderSeq, _, _, _, _, _, _, _, _, _, _, _, _):
            return orderSeq
        case let .question(_, _, orderSeq, _, _, _, _):
            return orderSeq
        }
    }
}

public struct OrbitMacStagePendingDecisionsDeck: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var stageStore: OrbitStageStore
    public let hostId: String
    public let agentId: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var focusedQueueKey: String?
    @State private var fallbackIndex: Int = 0
    @State private var questionDrafts: [String: OrbitQuestionDraftState] = [:]
    @State private var fetchedChildPermissions: [OrbitEscalatedSubagentPermission] = []
    @State private var isBatchSubmitting: Bool = false

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        stageStore: OrbitStageStore,
        hostId: String,
        agentId: String
    ) {
        self.store = store
        self.preferences = preferences
        self.stageStore = stageStore
        self.hostId = hostId
        self.agentId = agentId
    }

    private var sessionCwd: String {
        if let cwd = stageStore.agentCard?.cwd, !cwd.isEmpty {
            return cwd
        }
        return store.activeCwd
    }

    /// Recursively collects non-archived descendant subagents awaiting permission across all hosts (depth <= 8).
    /// Short-circuits in O(1) when fleet has zero pending approvals (eliminating 8-level BFS on normal ticks).
    private func computeAwaitingDescendantSubagents() -> [OrbitEscalatedSubagentContext] {
        guard store.fleet.totalPendingApprovals > 0 else {
            return []
        }
        let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
        let allSubagents = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: hostId,
            parentAgentId: agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: hostsById,
            insightsSubagents: stageStore.insights?.subagents ?? []
        )
        let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(allSubagents)
        var avatarsByCompositeKey: [String: OrbitSubagentAvatarAsset] = [:]
        avatarsByCompositeKey.reserveCapacity(allSubagents.count)
        for item in allSubagents {
            if let asset = avatarsById[item.id] {
                avatarsByCompositeKey[item.id] = asset
                if let childId = item.childAgentId, !childId.isEmpty {
                    avatarsByCompositeKey["\(item.hostId)::\(childId)"] = asset
                }
            }
        }

        var descendants: [OrbitEscalatedSubagentContext] = []
        var visited: Set<String> = ["\(hostId)::\(agentId)"]
        var frontier: [(hostId: String, agentId: String)] = [(hostId, agentId)]

        for _ in 0..<OrbitSubagentTreeLogic.maxLineageDepth {
            guard !frontier.isEmpty else { break }
            var nextFrontier: [(hostId: String, agentId: String)] = []
            for parent in frontier {
                for (hid, detail) in store.fleet.hostDetailsById {
                    for agent in detail.agents where agent.archivedAtRfc3339 == nil {
                        guard agent.parentAgentId == parent.agentId else { continue }
                        if let pHost = agent.parentHostId, !pHost.isEmpty, pHost != parent.hostId {
                            continue
                        }
                        let compositeKey = "\(hid)::\(agent.agentId)"
                        guard visited.insert(compositeKey).inserted else { continue }
                        nextFrontier.append((hid, agent.agentId))
                        if agent.isAwaitingPermission {
                            let resolvedTitle = agent.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? (agent.handle ?? agent.agentId)
                                : agent.title
                            descendants.append(
                                OrbitEscalatedSubagentContext(
                                    hostId: hid,
                                    agentId: agent.agentId,
                                    title: resolvedTitle,
                                    avatarSeed: agent.agentId,
                                    avatarAsset: avatarsByCompositeKey[compositeKey],
                                    cwd: agent.cwd.isEmpty ? sessionCwd : agent.cwd
                                )
                            )
                        }
                    }
                }
            }
            frontier = nextFrontier
        }

        return descendants.sorted { $0.agentId < $1.agentId }
    }

    private func awaitingSubagentsTaskKey(for subagents: [OrbitEscalatedSubagentContext]) -> String {
        guard !subagents.isEmpty else { return "" }
        return subagents
            .map { sub in
                let latest = store.fleet.hostDetailsById[sub.hostId]?.agents
                    .first(where: { $0.agentId == sub.agentId })?.latestSeq ?? 0
                return "\(sub.hostId)::\(sub.agentId)::\(latest)"
            }
            .joined(separator: "|")
    }

    private var primaryPlanApproval: (requestId: String, title: String, payload: FfiPlanApprovalPayload, allowedDecisions: [String])? {
        if let pending = stageStore.pendingPlanApproval {
            let matchingPermDecisions: [String] = stageStore.pendingPermissions.compactMap { item in
                if case let .permissionRequest(_, reqId, _, _, _, allowed, _, _, _, _, _) = item,
                   reqId == pending.requestId {
                    return allowed
                }
                return nil
            }.first ?? ["allow", "deny"]
            let payload = FfiPlanApprovalPayload(
                planMarkdown: pending.planMarkdown,
                planTitle: pending.planTitle,
                planFilePath: pending.planFilePath,
                summary: pending.summary,
                planFileBacked: !(pending.planFilePath?.isEmpty ?? true),
                allowedPrompts: pending.allowedPrompts,
                source: pending.source
            )
            return (pending.requestId, pending.title, payload, matchingPermDecisions)
        }
        for item in stageStore.pendingPermissions {
            if case let .permissionRequest(_, reqId, title, _, _, allowed, resolved, _, planPayload, _, _) = item,
               resolved == nil,
               let planPayload {
                return (reqId, title, planPayload, allowed)
            }
        }
        return nil
    }

    private func buildUnifiedQueue(
        awaitingSubagents: [OrbitEscalatedSubagentContext]
    ) -> [OrbitUnifiedDecisionItem] {
        var items: [OrbitUnifiedDecisionItem] = []
        var seen = Set<String>()
        let activePlanReqId = primaryPlanApproval?.requestId

        // 1. Parent session non-plan pending permissions
        for item in stageStore.pendingPermissions {
            if case let .permissionRequest(seq, reqId, title, cmdOrPath, detail, allowed, resolved, guardian, planPayload, diffFiles, _) = item,
               resolved == nil {
                if reqId == activePlanReqId || planPayload != nil {
                    continue
                }
                let key = "perm:\(hostId):\(agentId):\(reqId)"
                guard seen.insert(key).inserted else { continue }
                items.append(
                    .permission(
                        queueKey: key,
                        sortGroup: 0,
                        orderSeq: seq,
                        targetHostId: hostId,
                        targetAgentId: agentId,
                        targetCwd: sessionCwd,
                        requestId: reqId,
                        title: title,
                        commandOrPath: cmdOrPath,
                        detail: detail,
                        allowedDecisions: allowed,
                        guardianAssessment: guardian,
                        planApproval: nil,
                        diffFiles: diffFiles,
                        subagent: nil
                    )
                )
            }
        }

        // 2. Parent session pending questions
        for item in stageStore.pendingQuestions {
            if case let .questionRequest(seq, reqId, questions, resolvedAnswers, _) = item,
               resolvedAnswers == nil,
               !questions.isEmpty {
                let key = "question:\(hostId):\(agentId):\(reqId)"
                guard seen.insert(key).inserted else { continue }
                items.append(
                    .question(
                        queueKey: key,
                        sortGroup: 0,
                        orderSeq: seq,
                        targetHostId: hostId,
                        targetAgentId: agentId,
                        requestId: reqId,
                        questions: questions
                    )
                )
            }
        }

        // 3. Escalated child subagent permissions (pooled first, then off-main fetched)
        if !awaitingSubagents.isEmpty {
            let awaitingSet = Set(awaitingSubagents.map { "\($0.hostId)::\($0.agentId)" })
            var combinedChildPerms: [OrbitEscalatedSubagentPermission] = []

            for sub in awaitingSubagents {
                let scope = OrbitSessionScopeKey(hostId: sub.hostId, agentId: sub.agentId)
                if let pooled = store.stagePool.existingStoreUntracked(for: scope), !pooled.pendingPermissions.isEmpty {
                    for item in pooled.pendingPermissions {
                        combinedChildPerms.append(OrbitEscalatedSubagentPermission(subagent: sub, item: item))
                    }
                }
            }
            for fetched in fetchedChildPermissions where awaitingSet.contains("\(fetched.subagent.hostId)::\(fetched.subagent.agentId)") {
                combinedChildPerms.append(fetched)
            }

            for entry in combinedChildPerms {
                if case let .permissionRequest(seq, reqId, title, cmdOrPath, detail, allowed, resolved, guardian, planPayload, diffFiles, _) = entry.item,
                   resolved == nil {
                    let key = "subperm:\(entry.subagent.hostId):\(entry.subagent.agentId):\(reqId)"
                    guard seen.insert(key).inserted else { continue }
                    items.append(
                        .permission(
                            queueKey: key,
                            sortGroup: 1,
                            orderSeq: seq,
                            targetHostId: entry.subagent.hostId,
                            targetAgentId: entry.subagent.agentId,
                            targetCwd: entry.subagent.cwd,
                            requestId: reqId,
                            title: title,
                            commandOrPath: cmdOrPath,
                            detail: detail,
                            allowedDecisions: allowed,
                            guardianAssessment: guardian,
                            planApproval: planPayload,
                            diffFiles: diffFiles,
                            subagent: entry.subagent
                        )
                    )
                }
            }
        }

        items.sort { lhs, rhs in
            if lhs.sortGroup != rhs.sortGroup {
                return lhs.sortGroup < rhs.sortGroup
            }
            if lhs.orderSeq != rhs.orderSeq {
                return lhs.orderSeq < rhs.orderSeq
            }
            return lhs.id < rhs.id
        }
        return items
    }

    private func computeSafeBatchCandidates(from queue: [OrbitUnifiedDecisionItem]) -> [OrbitBatchApprovalCandidate] {
        var candidates: [OrbitBatchApprovalCandidate] = []
        for entry in queue {
            switch entry {
            case .question:
                continue
            case let .permission(_, _, _, targetHostId, targetAgentId, _, reqId, title, cmdOrPath, detail, allowed, guardian, planPayload, _, _):
                // Strictly exclude PlanApprovals, Guardian High/Critical, and RequireHuman / AutoDeny!
                if planPayload != nil { continue }
                if let guardian {
                    if guardian.riskLevel == .high || guardian.riskLevel == .critical { continue }
                    if guardian.decision == .requireHuman || guardian.decision == .autoDeny { continue }
                }
                let toolName = OrbitMacAppStore.extractToolName(from: detail)
                let argumentsJson: String? = {
                    if case let .generic(_, argsJson) = detail { return argsJson }
                    return nil
                }()
                candidates.append(
                    OrbitBatchApprovalCandidate(
                        hostId: targetHostId,
                        agentId: targetAgentId,
                        requestId: reqId,
                        title: title,
                        commandOrPath: cmdOrPath,
                        toolName: toolName,
                        argumentsJson: argumentsJson,
                        allowedDecisions: allowed,
                        isQuestion: false
                    )
                )
            }
        }
        return OrbitBatchApprovalLogic.selectSafeBatchPermissions(candidates)
    }

    private func resolvedActiveIndex(for queue: [OrbitUnifiedDecisionItem]) -> Int {
        guard !queue.isEmpty else { return 0 }
        if let focused = focusedQueueKey, let idx = queue.firstIndex(where: { $0.id == focused }) {
            return idx
        }
        return min(max(0, fallbackIndex), queue.count - 1)
    }

    public var body: some View {
        let awaitingSubagents = computeAwaitingDescendantSubagents()
        let taskKey = awaitingSubagentsTaskKey(for: awaitingSubagents)
        let queue = buildUnifiedQueue(awaitingSubagents: awaitingSubagents)
        let activeIdx = resolvedActiveIndex(for: queue)
        let activeItem = queue.indices.contains(activeIdx) ? queue[activeIdx] : nil
        let safeBatch = computeSafeBatchCandidates(from: queue)

        OrbitLiquidGlassGroup(spacing: 8) {
            VStack(spacing: 8) {
                if let plan = primaryPlanApproval {
                    OrbitMacEditablePlanApprovalCard(
                        store: store,
                        preferences: preferences,
                        requestId: plan.requestId,
                        title: plan.title,
                        planPayload: plan.payload,
                        allowedDecisions: plan.allowedDecisions,
                        hostId: hostId,
                        agentId: agentId
                    )
                    .id("plan:\(hostId):\(agentId):\(plan.requestId)")
                }

                if let activeItem {
                    Group {
                        switch activeItem {
                        case let .permission(queueKey, _, _, targetHostId, targetAgentId, targetCwd, requestId, title, commandOrPath, detail, allowedDecisions, guardianAssessment, planApproval, diffFiles, subagent):
                            OrbitDecisionPermissionCard(
                                store: store,
                                preferences: preferences,
                                targetHostId: targetHostId,
                                targetAgentId: targetAgentId,
                                targetCwd: targetCwd,
                                requestId: requestId,
                                title: title,
                                commandOrPath: commandOrPath,
                                detail: detail,
                                allowedDecisions: allowedDecisions,
                                guardianAssessment: guardianAssessment,
                                isPlanApproval: planApproval != nil,
                                diffFiles: diffFiles,
                                subagent: subagent,
                                queueIndex: activeIdx,
                                queueTotal: queue.count,
                                safeBatchCount: safeBatch.count,
                                isBatchSubmitting: isBatchSubmitting,
                                onStepPrev: { stepQueue(-1, queue: queue, currentIndex: activeIdx) },
                                onStepNext: { stepQueue(1, queue: queue, currentIndex: activeIdx) },
                                onApproveSafeBatch: { approveSafeBatch(safeBatch) }
                            )
                            .id(queueKey)

                        case let .question(queueKey, _, _, targetHostId, targetAgentId, requestId, questions):
                            OrbitDecisionQuestionCard(
                                store: store,
                                targetHostId: targetHostId,
                                targetAgentId: targetAgentId,
                                requestId: requestId,
                                questions: questions,
                                draft: Binding(
                                    get: { questionDrafts[queueKey] ?? OrbitQuestionDraftState() },
                                    set: { questionDrafts[queueKey] = $0 }
                                ),
                                queueIndex: activeIdx,
                                queueTotal: queue.count,
                                onStepPrev: { stepQueue(-1, queue: queue, currentIndex: activeIdx) },
                                onStepNext: { stepQueue(1, queue: queue, currentIndex: activeIdx) },
                                onSubmitted: {
                                    questionDrafts.removeValue(forKey: queueKey)
                                }
                            )
                            .id(queueKey)
                        }
                    }
                    .overlay {
                        if queue.count > 1 {
                            // Scoped macOS `⌘[` / `⌘]` queue stepping without interfering with text editing.
                            HStack {
                                Button("") { stepQueue(-1, queue: queue, currentIndex: activeIdx) }
                                    .keyboardShortcut("[", modifiers: .command)
                                Button("") { stepQueue(1, queue: queue, currentIndex: activeIdx) }
                                    .keyboardShortcut("]", modifiers: .command)
                            }
                            .frame(width: 0, height: 0)
                            .opacity(0.001)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        .onChange(of: queue.map(\.id)) { _, activeKeys in
            let validSet = Set(activeKeys)
            questionDrafts = questionDrafts.filter { validSet.contains($0.key) }
            if let focused = focusedQueueKey, !validSet.contains(focused) {
                focusedQueueKey = activeKeys.indices.contains(fallbackIndex)
                    ? activeKeys[fallbackIndex]
                    : activeKeys.last
            }
        }
        .task(id: taskKey) {
            guard !awaitingSubagents.isEmpty else {
                if !fetchedChildPermissions.isEmpty {
                    fetchedChildPermissions = []
                }
                return
            }
            var loaded: [OrbitEscalatedSubagentPermission] = []
            for sub in awaitingSubagents {
                guard !Task.isCancelled else { return }
                let scope = OrbitSessionScopeKey(hostId: sub.hostId, agentId: sub.agentId)
                if let pooled = store.stagePool.existingStoreUntracked(for: scope), !pooled.pendingPermissions.isEmpty {
                    continue
                }
                let perms = await store.fetchPendingPermissionsForSubagent(hostId: sub.hostId, agentId: sub.agentId)
                for p in perms {
                    loaded.append(OrbitEscalatedSubagentPermission(subagent: sub, item: p))
                }
            }
            guard !Task.isCancelled else { return }
            fetchedChildPermissions = loaded
        }
    }

    private func stepQueue(_ delta: Int, queue: [OrbitUnifiedDecisionItem], currentIndex: Int) {
        guard queue.count > 1 else { return }
        let nextIdx = (currentIndex + delta + queue.count) % queue.count
        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
            fallbackIndex = nextIdx
            focusedQueueKey = queue[nextIdx].id
        }
    }

    private func approveSafeBatch(_ candidates: [OrbitBatchApprovalCandidate]) {
        guard !isBatchSubmitting, candidates.count >= 2 else { return }
        isBatchSubmitting = true

        // Multi-host fleet first: group eligible items by hostId.
        var groupedByHost: [String: [FfiPermissionRequestId]] = [:]
        for cand in candidates {
            groupedByHost[cand.hostId, default: []].append(
                FfiPermissionRequestId(agentId: cand.agentId, permissionRequestId: cand.requestId)
            )
        }

        Task { @MainActor in
            for (targetHostId, reqItems) in groupedByHost {
                await store.resolvePermissionsBatchSafe(
                    hostId: targetHostId,
                    items: reqItems,
                    decision: "allow"
                )
            }
            isBatchSubmitting = false
        }
    }
}

// MARK: - 3A. Shared Stepper, Shortcut Cap, and Inline Diff Preview Primitives

private struct OrbitDecisionQueueStepper: View {
    let activeIndex: Int
    let total: Int
    let onPrev: () -> Void
    let onNext: () -> Void

    var body: some View {
        if total > 1 {
            HStack(spacing: 2) {
                Button(action: onPrev) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .help("\(OrbitL10n.tr("Previous decision")) (⌘[)")

                Text("\(activeIndex + 1)/\(total)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .padding(.horizontal, 3)

                Button(action: onNext) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .help("\(OrbitL10n.tr("Next decision")) (⌘])")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5))
        }
    }
}

private struct OrbitDecisionShortcutBadge: View {
    let keys: String
    var inverted: Bool = false

    var body: some View {
        Text(keys)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(inverted ? Color.white.opacity(0.85) : Color(nsColor: .tertiaryLabelColor))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                inverted ? Color.white.opacity(0.16) : Color(nsColor: .quaternarySystemFill),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
    }
}

private struct OrbitDecisionInlineDiffView: View {
    let lines: [FfiDiffLine]
    let codeFontSize: CGFloat
    var maxHeight: CGFloat = 210
    var maxLines: Int = 120

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let (visibleLines, remaining): ([FfiDiffLine], Int) = {
            var collected: [FfiDiffLine] = []
            collected.reserveCapacity(min(maxLines, lines.count))
            var extra = 0
            for line in lines where line.kind != .meta {
                if collected.count < maxLines {
                    collected.append(line)
                } else {
                    extra += 1
                }
            }
            return (collected, extra)
        }()

        VStack(alignment: .leading, spacing: 0) {
            ScrollView([.vertical, .horizontal], showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleLines.indices, id: \.self) { idx in
                        let line = visibleLines[idx]
                        HStack(spacing: 6) {
                            if line.kind != .hunkHeader {
                                Text(line.oldLine.map(String.init) ?? "")
                                    .frame(width: 28, alignment: .trailing)
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                Text(line.newLine.map(String.init) ?? "")
                                    .frame(width: 28, alignment: .trailing)
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            }
                            Text(prefix(for: line.kind))
                                .foregroundStyle(foreground(for: line.kind).opacity(0.75))
                                .frame(width: 10, alignment: .leading)
                            Text(line.content)
                                .foregroundStyle(foreground(for: line.kind))
                        }
                        .font(.system(size: codeFontSize, design: .monospaced).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, line.kind == .hunkHeader ? 3 : 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(for: line.kind))
                    }
                }
                .textSelection(.enabled)
            }
            .frame(maxHeight: maxHeight)

            if remaining > 0 {
                Divider()
                Text(OrbitL10n.fmt("%d more diff line(s)", remaining))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(colorScheme == .dark ? 0.55 : 0.7), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func prefix(for kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .context, .meta: return " "
        }
    }

    private func foreground(for kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return Color(nsColor: .systemGreen)
        case .removed: return Color(nsColor: .systemRed)
        case .hunkHeader: return Color(nsColor: .tertiaryLabelColor)
        case .context, .meta: return Color(nsColor: .labelColor).opacity(0.88)
        }
    }

    private func background(for kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return Color(nsColor: .systemGreen).opacity(0.11)
        case .removed: return Color(nsColor: .systemRed).opacity(0.11)
        case .hunkHeader: return Color(nsColor: .quaternarySystemFill).opacity(0.45)
        case .context, .meta: return .clear
        }
    }
}

// MARK: - 3B. Rich Permission Approval Card (Guardian Banner, Expandable Payload, Safe Batch, Wire Tokens)

private struct OrbitDecisionPermissionCard: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetHostId: String
    let targetAgentId: String
    let targetCwd: String
    let requestId: String
    let title: String
    let commandOrPath: String
    let detail: FfiToolCallDetail
    let allowedDecisions: [String]
    let guardianAssessment: FfiGuardianAssessment?
    let isPlanApproval: Bool
    let diffFiles: [FfiDiffFile]
    let subagent: OrbitEscalatedSubagentContext?
    let queueIndex: Int
    let queueTotal: Int
    let safeBatchCount: Int
    let isBatchSubmitting: Bool
    let onStepPrev: () -> Void
    let onStepNext: () -> Void
    let onApproveSafeBatch: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isDetailExpanded: Bool = false
    @State private var copiedPreview: Bool = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var submittingDecision: String?

    private struct TargetPresentation {
        let kindLabel: String
        let glyph: OrbitLucideGlyph
        let preview: String
        let secondaryMeta: String?
        let isShell: Bool
        let copyText: String?
        let openFilePath: String?
        let diffLines: [FfiDiffLine]
        let diffStats: (additions: Int, deletions: Int)?
        let expandableText: String?
        let expandLabel: String
    }

    private var effectiveRisk: OrbitPermissionRiskLevel {
        OrbitMacAppStore.resolveEffectivePermissionRisk(
            guardianAssessment: guardianAssessment,
            title: title,
            commandOrPath: commandOrPath,
            toolName: OrbitMacAppStore.extractToolName(from: detail)
        )
    }

    private var guardianRequiresHuman: Bool {
        guardianAssessment?.decision == .requireHuman
    }

    private var guardianForbidsAllow: Bool {
        guardianAssessment?.decision == .autoDeny
    }

    private var filteredOrderedDecisions: [String] {
        var source = allowedDecisions.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if source.isEmpty {
            source = guardianForbidsAllow ? ["deny"] : ["allow", "deny"]
        }
        var deduped: [String] = []
        var seen = Set<String>()
        for token in source {
            if seen.insert(token).inserted {
                deduped.append(token)
            }
        }
        // Hide blind `always` decisions when Guardian requires human review / high-critical risk,
        // and hide all allow buttons when Guardian explicitly forbids (`autoDeny`).
        let gated = deduped.filter { token in
            let isDeny = Self.isDenyToken(token)
            let isAlways = Self.isAlwaysToken(token)
            if guardianForbidsAllow && !isDeny {
                return false
            }
            if isAlways && (guardianRequiresHuman || effectiveRisk == .high || effectiveRisk == .critical || isPlanApproval) {
                return false
            }
            return true
        }
        let finalSet = gated.isEmpty ? deduped.filter(Self.isDenyToken) : gated
        return finalSet.sorted { lhs, rhs in
            Self.decisionRank(lhs) < Self.decisionRank(rhs)
        }
    }

    private var presentation: TargetPresentation {
        buildTargetPresentation()
    }

    private var headerTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return presentation.kindLabel
    }

    private var borderTint: Color {
        if guardianForbidsAllow || effectiveRisk == .critical || effectiveRisk == .high {
            return Color(nsColor: .systemRed).opacity(colorScheme == .dark ? 0.42 : 0.32)
        }
        if guardianRequiresHuman || effectiveRisk == .medium {
            return Color(nsColor: .systemOrange).opacity(colorScheme == .dark ? 0.36 : 0.28)
        }
        return Color(nsColor: .separatorColor).opacity(0.6)
    }

    var body: some View {
        let target = presentation
        let decisions = filteredOrderedDecisions
        let primaryAllow = decisions.first { !Self.isDenyToken($0) && !Self.isAlwaysToken($0) }
        let primaryAlways = decisions.first { Self.isAlwaysToken($0) }
        let primaryDeny = decisions.first { Self.isDenyToken($0) }
        let isBusy = submittingDecision != nil || isBatchSubmitting

        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                if let subagent {
                    OrbitSubagentAvatarView(
                        seed: subagent.avatarSeed,
                        size: 20,
                        assetOverride: subagent.avatarAsset,
                        status: .awaitingPermission
                    )
                } else {
                    Circle()
                        .fill(
                            (effectiveRisk == .high || effectiveRisk == .critical)
                                ? Color(nsColor: .systemRed)
                                : Color(nsColor: .systemOrange)
                        )
                        .frame(width: 7, height: 7)
                }

                OrbitLucideIcon(target.glyph, size: 13.5)
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                if let subagent {
                    Text(subagent.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .lineLimit(1)
                }

                Text(headerTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)

                Spacer(minLength: 6)

                if let stats = target.diffStats, stats.additions > 0 || stats.deletions > 0 {
                    HStack(spacing: 4) {
                        if stats.additions > 0 {
                            Text("+\(stats.additions)")
                                .foregroundStyle(Color(nsColor: .systemGreen))
                        }
                        if stats.deletions > 0 {
                            Text("-\(stats.deletions)")
                                .foregroundStyle(Color(nsColor: .systemRed))
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                }

                if let subagent {
                    Button {
                        if subagent.hostId == store.fleet.selectedHostId {
                            store.openSubagentFromStage(childAgentId: subagent.agentId, title: subagent.title)
                        } else {
                            store.selectSession(hostId: subagent.hostId, agentId: subagent.agentId)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(OrbitL10n.tr("Inspect"))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Inspect child subagent"))
                }

                Text(target.kindLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))

                OrbitDecisionQueueStepper(
                    activeIndex: queueIndex,
                    total: queueTotal,
                    onPrev: onStepPrev,
                    onNext: onStepNext
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().opacity(0.6)

            // Body
            VStack(alignment: .leading, spacing: 8) {
                if let guardian = guardianAssessment {
                    guardianRiskBanner(guardian)
                } else if effectiveRisk == .high || effectiveRisk == .critical {
                    heuristicHighRiskBanner
                }

                // Target command / file / tool preview box
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            if target.isShell {
                                Text("$")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            }
                            Text(target.preview)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        if let meta = target.secondaryMeta, !meta.isEmpty {
                            Text(meta)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        if let filePath = target.openFilePath {
                            Button {
                                store.openStageLink(filePath)
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 12))
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .help(OrbitL10n.tr("Open file"))
                        }
                        if let copyText = target.copyText, !copyText.isEmpty {
                            Button {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(copyText, forType: .string)
                                copiedPreview = true
                                copyResetTask?.cancel()
                                copyResetTask = Task { @MainActor in
                                    do {
                                        try await Task.sleep(nanoseconds: 1_400_000_000)
                                    } catch {
                                        return
                                    }
                                    if !Task.isCancelled {
                                        copiedPreview = false
                                    }
                                }
                            } label: {
                                OrbitLucideIcon(copiedPreview ? .check : .copy, size: 12)
                                    .frame(width: 22, height: 22)
                                    .foregroundStyle(
                                        copiedPreview
                                            ? Color(nsColor: .systemGreen)
                                            : Color(nsColor: .secondaryLabelColor)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Copy command or payload"))
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(nsColor: .quaternarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5)
                )

                // Expandable detail drawer (Shell full command, File Edit unified diff, MCP/Generic JSON)
                if !target.diffLines.isEmpty || !(target.expandableText?.isEmpty ?? true) {
                    DisclosureGroup(isExpanded: $isDetailExpanded) {
                        Group {
                            if !target.diffLines.isEmpty {
                                OrbitDecisionInlineDiffView(
                                    lines: target.diffLines,
                                    codeFontSize: max(11, preferences.codeFontSize - 1)
                                )
                            } else if let text = target.expandableText {
                                ScrollView([.vertical, .horizontal], showsIndicators: true) {
                                    Text(text)
                                        .font(.system(size: max(11, preferences.codeFontSize - 1), design: .monospaced))
                                        .foregroundStyle(Color(nsColor: .labelColor))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                        .padding(10)
                                }
                                .frame(maxHeight: 190)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
                                )
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        Text(isDetailExpanded ? OrbitL10n.tr("Hide details") : target.expandLabel)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().opacity(0.6)

            // Footer actions: Safe Batch Approval (left) + Exact Wire Decision Buttons (right)
            HStack(spacing: 8) {
                if safeBatchCount >= 2 {
                    Button {
                        onApproveSafeBatch()
                    } label: {
                        HStack(spacing: 5) {
                            if isBatchSubmitting {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "checkmark.circle.badge.questionmark")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            Text(OrbitL10n.fmt("Approve %d safe", safeBatchCount))
                                .monospacedDigit()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                    .help(OrbitL10n.tr("Approve all low/medium-risk queued tool requests (never includes plan approvals, questions, or high-risk actions)"))
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    ForEach(decisions, id: \.self) { token in
                        let isDeny = Self.isDenyToken(token)
                        let isAlways = Self.isAlwaysToken(token)
                        let isPrimaryAllow = token == primaryAllow
                        let isPrimaryAlways = token == primaryAlways
                        let isPrimaryDeny = token == primaryDeny
                        let label = Self.displayLabel(for: token)
                        let isSubmittingThis = submittingDecision == token

                        if isPrimaryAllow {
                            Button {
                                submitDecision(token)
                            } label: {
                                HStack(spacing: 5) {
                                    if isSubmittingThis {
                                        ProgressView().controlSize(.mini)
                                    }
                                    Text(label)
                                    if !isSubmittingThis && !guardianRequiresHuman {
                                        OrbitDecisionShortcutBadge(keys: "⌘Y", inverted: true)
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isBusy)
                            .modifier(OptionalCommandShortcutModifier(
                                enabled: !guardianRequiresHuman && !isBusy,
                                key: "y",
                                modifiers: .command
                            ))
                        } else if isAlways {
                            Button {
                                submitDecision(token)
                            } label: {
                                HStack(spacing: 5) {
                                    if isSubmittingThis {
                                        ProgressView().controlSize(.mini)
                                    }
                                    Text(label)
                                    if !isSubmittingThis && isPrimaryAlways {
                                        OrbitDecisionShortcutBadge(keys: "⌘⇧Y")
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)
                            .modifier(OptionalCommandShortcutModifier(
                                enabled: isPrimaryAlways && !isBusy,
                                key: "y",
                                modifiers: [.command, .shift]
                            ))
                        } else {
                            Button(role: isDeny ? .destructive : nil) {
                                submitDecision(token)
                            } label: {
                                HStack(spacing: 5) {
                                    if isSubmittingThis {
                                        ProgressView().controlSize(.mini)
                                    }
                                    Text(label)
                                    if !isSubmittingThis && isPrimaryDeny {
                                        OrbitDecisionShortcutBadge(keys: "⌘⌫")
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)
                            .modifier(OptionalCommandShortcutModifier(
                                enabled: isPrimaryDeny && !isBusy,
                                key: .delete,
                                modifiers: .command
                            ))
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(borderTint, lineWidth: 0.75)
        )
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDetailExpanded)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    @ViewBuilder
    private func guardianRiskBanner(_ guardian: FfiGuardianAssessment) -> some View {
        let riskTint: Color = {
            switch guardian.riskLevel {
            case .low: return Color(nsColor: .systemGreen)
            case .medium: return Color(nsColor: .systemOrange)
            case .high, .critical: return Color(nsColor: .systemRed)
            }
        }()
        let riskLabel: String = {
            switch guardian.riskLevel {
            case .low: return OrbitL10n.tr("Low Risk")
            case .medium: return OrbitL10n.tr("Medium Risk")
            case .high: return OrbitL10n.tr("High Risk")
            case .critical: return OrbitL10n.tr("Critical Risk")
            }
        }()
        let tierLabel = Self.guardianTierLabel(guardian.classifierTier)
        let reasonText = guardian.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let signals = guardian.signals.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(3)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                OrbitLucideIcon(guardian.riskLevel == .low ? .shieldCheck : .shieldAlert, size: 13)
                    .foregroundStyle(riskTint)

                Text(riskLabel)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(riskTint)

                if let tierLabel {
                    Text(tierLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(riskTint.opacity(0.82))
                }

                Spacer(minLength: 4)

                if guardian.decision == .requireHuman {
                    Text(OrbitL10n.tr("Require Human"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(riskTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(riskTint.opacity(0.14), in: Capsule())
                } else if guardian.decision == .autoDeny {
                    Text(OrbitL10n.tr("Blocked by Guardian"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(nsColor: .systemRed).opacity(0.14), in: Capsule())
                }
            }

            if !reasonText.isEmpty {
                Text(reasonText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(nsColor: .labelColor).opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !signals.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(signals), id: \.self) { sig in
                        Text(Self.formatSignalLabel(sig))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(riskTint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(riskTint.opacity(0.1), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(riskTint.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(riskTint.opacity(0.28), lineWidth: 0.5)
        )
    }

    private var heuristicHighRiskBanner: some View {
        let tint = Color(nsColor: .systemRed)
        return HStack(spacing: 6) {
            OrbitLucideIcon(.shieldAlert, size: 13)
                .foregroundStyle(tint)
            Text(
                effectiveRisk == .critical
                    ? OrbitL10n.tr("Critical Risk — review command carefully before allowing")
                    : OrbitL10n.tr("High Risk — manual confirmation required")
            )
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(tint)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
        )
    }

    private func submitDecision(_ decision: String) {
        guard submittingDecision == nil else { return }
        submittingDecision = decision
        Task { @MainActor in
            if isPlanApproval {
                await store.resolvePlanApprovalWithEdits(
                    hostId: targetHostId,
                    agentId: targetAgentId,
                    requestId: requestId,
                    decision: decision,
                    editedPlanMarkdown: nil,
                    feedback: nil
                )
            } else {
                _ = await store.resolvePermissionForScope(
                    hostId: targetHostId,
                    agentId: targetAgentId,
                    requestId: requestId,
                    decision: decision
                )
            }
            submittingDecision = nil
        }
    }

    private func buildTargetPresentation() -> TargetPresentation {
        switch detail {
        case let .shell(command, cmdCwd, _, _):
            let clean = command.trimmingCharacters(in: .whitespacesAndNewlines)
            let cwdHint: String? = {
                guard let cmdCwd, !cmdCwd.isEmpty else { return nil }
                let normCmd = cmdCwd.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                let normSes = targetCwd.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                guard normCmd != normSes else { return nil }
                return "cwd: \(OrbitMacStageLogic.stripWorkspacePrefix(cmdCwd, cwd: targetCwd))"
            }()
            let needsExpand = clean.contains("\n") || clean.count > 72
            return TargetPresentation(
                kindLabel: OrbitL10n.tr("Shell"),
                glyph: .terminal,
                preview: clean.isEmpty ? commandOrPath : clean,
                secondaryMeta: cwdHint,
                isShell: true,
                copyText: clean.isEmpty ? commandOrPath : clean,
                openFilePath: nil,
                diffLines: [],
                diffStats: nil,
                expandableText: needsExpand ? clean : nil,
                expandLabel: OrbitL10n.tr("Show full command")
            )

        case let .fileEdit(path, unifiedDiff):
            let rel = OrbitMacStageLogic.stripWorkspacePrefix(path, cwd: targetCwd)
            let parsedLines: [FfiDiffLine] = {
                if let firstDiff = diffFiles.first, !firstDiff.lines.isEmpty {
                    return firstDiff.lines
                }
                if let unifiedDiff, !unifiedDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return OrbitMacStageLogic.parseUnifiedDiffFallback(unifiedDiff)
                }
                return []
            }()
            let stats: (Int, Int)? = {
                if !diffFiles.isEmpty {
                    let add = diffFiles.reduce(0) { $0 + Int($1.additions) }
                    let del = diffFiles.reduce(0) { $0 + Int($1.deletions) }
                    return (add, del)
                }
                if !parsedLines.isEmpty {
                    let add = parsedLines.filter { $0.kind == .added }.count
                    let del = parsedLines.filter { $0.kind == .removed }.count
                    return (add, del)
                }
                return nil
            }()
            let isCreate = (unifiedDiff?.contains("--- /dev/null") ?? false)
            return TargetPresentation(
                kindLabel: isCreate ? OrbitL10n.tr("Create") : OrbitL10n.tr("Edit"),
                glyph: isCreate ? .filePlus2 : .filePenLine,
                preview: rel.isEmpty ? path : rel,
                secondaryMeta: nil,
                isShell: false,
                copyText: path,
                openFilePath: path.isEmpty ? nil : path,
                diffLines: parsedLines,
                diffStats: stats,
                expandableText: nil,
                expandLabel: OrbitL10n.tr("View unified diff")
            )

        case let .fileRead(path, startLine, endLine):
            let rel = OrbitMacStageLogic.stripWorkspacePrefix(path, cwd: targetCwd)
            let rangeLabel: String? = {
                if let s = startLine, let e = endLine { return "L\(s)–L\(e)" }
                if let s = startLine { return "L\(s)+" }
                return nil
            }()
            return TargetPresentation(
                kindLabel: OrbitL10n.tr("Read"),
                glyph: .fileText,
                preview: rel.isEmpty ? path : rel,
                secondaryMeta: rangeLabel,
                isShell: false,
                copyText: path,
                openFilePath: path.isEmpty ? nil : path,
                diffLines: [],
                diffStats: nil,
                expandableText: nil,
                expandLabel: OrbitL10n.tr("Show details")
            )

        case let .search(query, scope):
            let relScope = scope.map { OrbitMacStageLogic.stripWorkspacePrefix($0, cwd: targetCwd) }
            return TargetPresentation(
                kindLabel: OrbitL10n.tr("Search"),
                glyph: .search,
                preview: query.isEmpty ? commandOrPath : query,
                secondaryMeta: relScope.flatMap { $0.isEmpty ? nil : "in \($0)" },
                isShell: false,
                copyText: query,
                openFilePath: nil,
                diffLines: [],
                diffStats: nil,
                expandableText: nil,
                expandLabel: OrbitL10n.tr("Show details")
            )

        case let .subagent(_, role, promptPreview):
            let cleanPrompt = promptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let firstLine = cleanPrompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = firstLine.isEmpty
                ? (cleanRole.isEmpty ? OrbitL10n.tr("Subagent") : cleanRole)
                : "\(cleanRole.isEmpty ? OrbitL10n.tr("Subagent") : cleanRole) — \(firstLine)"
            return TargetPresentation(
                kindLabel: OrbitL10n.tr("Subagent"),
                glyph: .gitBranch,
                preview: preview,
                secondaryMeta: nil,
                isShell: false,
                copyText: cleanPrompt.isEmpty ? cleanRole : cleanPrompt,
                openFilePath: nil,
                diffLines: [],
                diffStats: nil,
                expandableText: cleanPrompt.isEmpty ? nil : cleanPrompt,
                expandLabel: OrbitL10n.tr("Show prompt")
            )

        case let .generic(toolName, argumentsJson):
            let parsed = Self.parseGenericToolName(toolName)
            let trimmedArgs = argumentsJson.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasArgs = !trimmedArgs.isEmpty && trimmedArgs != "{}" && trimmedArgs != "null"
            let pretty = hasArgs ? OrbitMacStageLogic.formatPrettyJSONPreview(trimmedArgs) : nil
            let summary = hasArgs ? Self.summarizeGenericJsonArgs(trimmedArgs) : nil
            let previewText: String = {
                if let summary, !summary.isEmpty {
                    return "\(parsed.displayLabel) · \(summary)"
                }
                return parsed.displayLabel.isEmpty ? commandOrPath : parsed.displayLabel
            }()
            return TargetPresentation(
                kindLabel: parsed.serverName ?? OrbitL10n.tr("MCP / Tool"),
                glyph: parsed.serverName != nil ? .blocks : .wrench,
                preview: previewText,
                secondaryMeta: nil,
                isShell: false,
                copyText: pretty ?? toolName,
                openFilePath: nil,
                diffLines: [],
                diffStats: nil,
                expandableText: pretty,
                expandLabel: OrbitL10n.tr("Show arguments")
            )
        }
    }

    private static func isDenyToken(_ raw: String) -> Bool {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return norm == "deny" || norm == "reject" || norm == "reject_once" || norm == "decline" || norm == "cancel"
    }

    private static func isAlwaysToken(_ raw: String) -> Bool {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return norm.contains("always")
    }

    private static func decisionRank(_ raw: String) -> Int {
        if isDenyToken(raw) { return 0 }
        if isAlwaysToken(raw) { return 1 }
        return 2
    }

    private static func displayLabel(for raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "allow", "allow_once", "accept", "approve":
            return OrbitL10n.tr("Allow")
        case "allow_always", "always":
            return OrbitL10n.tr("Always Allow")
        case "deny", "reject", "reject_once":
            return OrbitL10n.tr("Deny")
        case "decline":
            return OrbitL10n.tr("Decline")
        default:
            let cleaned = raw.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? raw : cleaned.prefix(1).uppercased() + cleaned.dropFirst()
        }
    }

    private static func guardianTierLabel(_ tier: String) -> String? {
        switch tier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "llm_tier2": return OrbitL10n.tr("LLM Review")
        case "heuristic_fallback", "ai_rubric": return OrbitL10n.tr("Heuristic")
        case "deterministic_tier1", "deterministic", "tier1": return OrbitL10n.tr("Rule Policy")
        case "fail_closed": return OrbitL10n.tr("Fail-Closed")
        default: return nil
        }
    }

    private static func formatSignalLabel(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func parseGenericToolName(_ raw: String) -> (serverName: String?, displayLabel: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("mcp__") {
            let parts = trimmed.dropFirst(5).components(separatedBy: "__").filter { !$0.isEmpty }
            if parts.count >= 2 {
                let server = parts[0].replacingOccurrences(of: "_", with: " ").capitalized
                let action = parts.dropFirst().joined(separator: " ").replacingOccurrences(of: "_", with: " ")
                return (server, "\(server): \(action)")
            }
        }
        if let colon = trimmed.firstIndex(of: ":") {
            let server = String(trimmed[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            let action = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !server.isEmpty && !action.isEmpty {
                return (server.capitalized, "\(server): \(action)")
            }
        }
        return (nil, trimmed)
    }

    private static func summarizeGenericJsonArgs(_ rawJson: String) -> String? {
        guard let data = rawJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !obj.isEmpty else {
            return nil
        }
        let preferredKeys = ["command", "CommandLine", "path", "file", "TargetFile", "url", "query", "pattern", "repo", "title", "host_id"]
        var picked: [(String, String)] = []
        for key in preferredKeys {
            if let val = obj[key] {
                let str = stringifySummaryVal(val)
                if !str.isEmpty {
                    picked.append((key, str))
                }
                if picked.count >= 2 { break }
            }
        }
        if picked.isEmpty {
            for key in obj.keys.sorted() {
                if let val = obj[key] {
                    let str = stringifySummaryVal(val)
                    if !str.isEmpty {
                        picked.append((key, str))
                    }
                    if picked.count >= 2 { break }
                }
            }
        }
        guard !picked.isEmpty else { return nil }
        return picked.map { k, v in
            let clipped = v.count > 56 ? String(v.prefix(55)) + "…" : v
            return "\(k): \(clipped)"
        }.joined(separator: " · ")
    }

    private static func stringifySummaryVal(_ val: Any) -> String {
        if let s = val as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let b = val as? Bool { return b ? "true" : "false" }
        if let n = val as? NSNumber { return n.stringValue }
        return ""
    }
}

private struct OptionalCommandShortcutModifier: ViewModifier {
    let enabled: Bool
    let key: KeyEquivalent
    let modifiers: EventModifiers

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.keyboardShortcut(key, modifiers: modifiers)
        } else {
            content
        }
    }
}

// MARK: - 3C. Multi-Question Interactive Card (1–9 Shortcuts, Recommended Badges, Preserved Custom Drafts)

@MainActor
private final class OrbitQuestionCardShortcutContext {
    weak var hostWindow: NSWindow?
    var isSubmitting: Bool = false
    var hasFocusedCustomField: Bool = false
    var singleQuestion: FfiQuestionItem? = nil
    var onSelectOption: ((String, Bool) -> Void)? = nil
}

private struct OrbitQuestionCardWindowAnchor: NSViewRepresentable {
    let contextBox: OrbitQuestionCardShortcutContext

    func makeNSView(context: Context) -> OrbitQuestionWindowProbeView {
        let view = OrbitQuestionWindowProbeView(frame: .zero)
        view.isHidden = true
        view.onWindowChanged = { [weak contextBox] window in
            contextBox?.hostWindow = window
        }
        return view
    }

    func updateNSView(_ nsView: OrbitQuestionWindowProbeView, context: Context) {
        contextBox.hostWindow = nsView.window
    }

    @MainActor
    final class OrbitQuestionWindowProbeView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }
    }
}

private struct OrbitDecisionQuestionCard: View {
    @Bindable var store: OrbitMacAppStore
    let targetHostId: String
    let targetAgentId: String
    let requestId: String
    let questions: [FfiQuestionItem]
    @Binding var draft: OrbitQuestionDraftState
    let queueIndex: Int
    let queueTotal: Int
    let onStepPrev: () -> Void
    let onStepNext: () -> Void
    let onSubmitted: () -> Void

    @FocusState private var focusedCustomIndex: Int?
    @State private var isSubmitting: Bool = false
    @State private var digitShortcutMonitor: Any?
    @State private var shortcutContext = OrbitQuestionCardShortcutContext()

    private var resolvedAnswers: [[String]] {
        draft.resolveAnswers(for: questions)
    }

    private var answeredCount: Int {
        resolvedAnswers.filter { !$0.isEmpty }.count
    }

    private var canSubmit: Bool {
        !questions.isEmpty && answeredCount == questions.count
    }

    private var singleQuestion: FfiQuestionItem? {
        questions.count == 1 ? questions.first : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(nsColor: .systemOrange))
                    .frame(width: 7, height: 7)
                OrbitLucideIcon(.messageCircleQuestion, size: 13.5)
                    .foregroundStyle(Color.accentColor)
                Text(OrbitL10n.tr("Clarification Needed"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                Spacer()
                if questions.count > 1 {
                    Text("\(answeredCount)/\(questions.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
                OrbitDecisionQueueStepper(
                    activeIndex: queueIndex,
                    total: queueTotal,
                    onPrev: onStepPrev,
                    onNext: onStepNext
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().opacity(0.6)

            // Questions list
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(questions.enumerated()), id: \.element.id) { qIdx, q in
                        questionSection(q, qIdx: qIdx)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .frame(maxHeight: 300)

            Divider().opacity(0.6)

            // Footer
            HStack(spacing: 8) {
                if let single = singleQuestion, !single.options.isEmpty, !canSubmit {
                    let maxDigit = min(9, single.options.count)
                    Text(
                        maxDigit == 1
                            ? OrbitL10n.tr("Press 1 to select or write a custom answer")
                            : OrbitL10n.fmt("Press 1–%d to select or write a custom answer", maxDigit)
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                } else {
                    HStack(spacing: 4) {
                        OrbitDecisionShortcutBadge(keys: "⌘↵")
                        Text(OrbitL10n.tr("Submit"))
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                }

                Spacer()

                Button {
                    submitAnswers()
                } label: {
                    HStack(spacing: 5) {
                        if isSubmitting {
                            ProgressView().controlSize(.mini)
                        }
                        Text(isSubmitting ? OrbitL10n.tr("Submitting…") : OrbitL10n.tr("Submit"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSubmit || isSubmitting)
                .modifier(OptionalCommandShortcutModifier(
                    enabled: canSubmit && !isSubmitting,
                    key: .return,
                    modifiers: .command
                ))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
        )
        .background(
            OrbitQuestionCardWindowAnchor(contextBox: shortcutContext)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .onAppear {
            syncShortcutContext()
            installDigitShortcutMonitorIfNeeded()
        }
        .onChange(of: requestId) { _, _ in
            syncShortcutContext()
        }
        .onChange(of: questions) { _, _ in
            syncShortcutContext()
        }
        .onChange(of: isSubmitting) { _, _ in
            syncShortcutContext()
        }
        .onChange(of: focusedCustomIndex) { _, _ in
            syncShortcutContext()
        }
        .onDisappear {
            removeDigitShortcutMonitor()
        }
    }

    private func syncShortcutContext() {
        shortcutContext.isSubmitting = isSubmitting
        shortcutContext.hasFocusedCustomField = (focusedCustomIndex != nil)
        shortcutContext.singleQuestion = singleQuestion
        let draftBinding = $draft
        shortcutContext.onSelectOption = { option, isMultiSelect in
            draftBinding.wrappedValue.toggleOption(option, at: 0, isMultiSelect: isMultiSelect)
        }
    }

    private func installDigitShortcutMonitorIfNeeded() {
        guard digitShortcutMonitor == nil else { return }
        let box = shortcutContext
        digitShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak box] event in
            MainActor.assumeIsolated {
                guard let box,
                      !box.isSubmitting,
                      !box.hasFocusedCustomField,
                      let single = box.singleQuestion,
                      !single.options.isEmpty else {
                    return event
                }
                // Scope 1–9 shortcut strictly to the hosting workspace window (never steal digits from Settings/Lightbox).
                guard let hostWindow = box.hostWindow,
                      event.window === hostWindow,
                      hostWindow.isKeyWindow,
                      hostWindow.attachedSheet == nil else {
                    return event
                }
                let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
                guard flags.isEmpty else { return event }
                guard let chars = event.charactersIgnoringModifiers,
                      chars.count == 1,
                      let digit = Int(chars),
                      digit >= 1,
                      digit <= min(9, single.options.count) else {
                    return event
                }
                // Never steal digits when typing in OmniComposer, Find bar, Terminal, WebView, or any text control.
                if let responder = hostWindow.firstResponder {
                    if let textView = responder as? NSTextView {
                        if textView.isEditable || textView.hasMarkedText() {
                            return event
                        }
                    } else if responder is NSText || responder is NSTextField || responder is OrbitTerminalHostNSView {
                        return event
                    } else {
                        let className = String(describing: type(of: responder))
                        if className.contains("WebView") || className.contains("Terminal") || className.contains("Text") {
                            return event
                        }
                    }
                }
                box.onSelectOption?(single.options[digit - 1], single.isMultiSelect)
                return nil
            }
        }
    }

    private func removeDigitShortcutMonitor() {
        if let monitor = digitShortcutMonitor {
            NSEvent.removeMonitor(monitor)
            digitShortcutMonitor = nil
        }
    }

    @ViewBuilder
    private func questionSection(_ q: FfiQuestionItem, qIdx: Int) -> some View {
        let customVal = draft.customAnswers[qIdx] ?? ""
        let hasCustomText = !customVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let chosen = draft.selections[qIdx] ?? []
        let isCustomActive = q.isMultiSelect
            ? hasCustomText
            : ((draft.useCustom[qIdx] ?? (chosen.isEmpty && hasCustomText)) && hasCustomText)

        VStack(alignment: .leading, spacing: 6) {
            if qIdx > 0 {
                Divider().opacity(0.45).padding(.bottom, 2)
            }

            if let header = q.header?.trimmingCharacters(in: .whitespacesAndNewlines),
               !header.isEmpty,
               header != q.question.trimmingCharacters(in: .whitespacesAndNewlines) {
                Text(header.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if questions.count > 1 {
                    Text("\(qIdx + 1).")
                        .font(.system(size: 12, design: .monospaced).monospacedDigit())
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
                Text(q.question)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if q.isMultiSelect {
                Text(OrbitL10n.tr("Select all that apply"))
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }

            VStack(spacing: 0) {
                ForEach(Array(q.options.enumerated()), id: \.offset) { optIdx, rawOption in
                    let isSelected = chosen.contains(rawOption)
                    let parsed = Self.parseOptionDisplay(rawOption)

                    Button {
                        draft.toggleOption(rawOption, at: qIdx, isMultiSelect: q.isMultiSelect)
                        focusedCustomIndex = nil
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: q.isMultiSelect
                                ? (isSelected ? "checkmark.square.fill" : "square")
                                : (isSelected ? "largecircle.fill.circle" : "circle"))
                                .font(.system(size: 13))
                                .foregroundStyle(isSelected ? Color.accentColor : Color(nsColor: .secondaryLabelColor))
                                .padding(.top, 1)

                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(parsed.label)
                                    .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                                    .foregroundStyle(Color(nsColor: .labelColor))
                                    .multilineTextAlignment(.leading)

                                if parsed.isRecommended {
                                    Text(OrbitL10n.tr("recommended"))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                                }
                            }

                            Spacer(minLength: 6)

                            if singleQuestion != nil && optIdx < 9 {
                                Text("\(optIdx + 1)")
                                    .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(isSelected ? Color.accentColor.opacity(0.09) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)

                    Divider().opacity(0.4)
                }

                // Custom answer row (preserves custom text across option switches & deck pagination!)
                HStack(spacing: 7) {
                    Image(systemName: "pencil")
                        .font(.system(size: 11.5))
                        .foregroundStyle(isCustomActive ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))

                    TextField(
                        q.options.isEmpty
                            ? OrbitL10n.tr("Type your answer…")
                            : OrbitL10n.tr("Or type a custom answer…"),
                        text: Binding(
                            get: { draft.customAnswers[qIdx] ?? "" },
                            set: { draft.updateCustom($0, at: qIdx, isMultiSelect: q.isMultiSelect) }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(
                        (hasCustomText && !isCustomActive)
                            ? Color(nsColor: .secondaryLabelColor)
                            : Color(nsColor: .labelColor)
                    )
                    .focused($focusedCustomIndex, equals: qIdx)
                    .disabled(isSubmitting)
                    .onChange(of: focusedCustomIndex) { _, newFocus in
                        if newFocus == qIdx {
                            draft.activateCustomIfNonEmpty(at: qIdx, isMultiSelect: q.isMultiSelect)
                        }
                    }
                    .onSubmit {
                        if canSubmit {
                            submitAnswers()
                        } else {
                            focusNextUnanswered(after: qIdx)
                        }
                    }

                    if !customVal.isEmpty && !isSubmitting {
                        Button {
                            draft.updateCustom("", at: qIdx, isMultiSelect: q.isMultiSelect)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Clear custom answer"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(isCustomActive ? Color.accentColor.opacity(0.08) : Color.clear)
            }
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func focusNextUnanswered(after currentIdx: Int) {
        let answers = resolvedAnswers
        for offset in 1..<questions.count {
            let candidate = (currentIdx + offset) % questions.count
            if answers[candidate].isEmpty {
                focusedCustomIndex = candidate
                return
            }
        }
        if currentIdx + 1 < questions.count {
            focusedCustomIndex = currentIdx + 1
        }
    }

    private func submitAnswers() {
        guard canSubmit, !isSubmitting else { return }
        let payload = resolvedAnswers
        isSubmitting = true
        Task { @MainActor in
            let ok = await store.answerPendingQuestionForScope(
                hostId: targetHostId,
                agentId: targetAgentId,
                requestId: requestId,
                answers: payload
            )
            isSubmitting = false
            if ok {
                onSubmitted()
            }
        }
    }

    private static func parseOptionDisplay(_ raw: String) -> (label: String, isRecommended: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let tag = "(recommended)"
        if lower.hasPrefix(tag) {
            let rest = String(trimmed.dropFirst(tag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (rest.isEmpty ? trimmed : rest, true)
        }
        if lower.hasSuffix(tag) {
            let rest = String(trimmed.dropLast(tag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (rest.isEmpty ? trimmed : rest, true)
        }
        return (trimmed, false)
    }
}

// MARK: - 4. Editable Plan Approval Card (Preview | Edit Segmented Mode, 32-Entry LRU Cache, Allowed Prompts, Feedback)

public struct OrbitMacEditablePlanApprovalCard: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let requestId: String
    public let title: String
    public let planPayload: FfiPlanApprovalPayload
    public let allowedDecisions: [String]
    public let hostId: String
    public let agentId: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var draft: OrbitPlanDraftCache.Entry
    @State private var parsedPreviewBlocks: [FfiRichBlock]?
    @State private var submittingAction: String?
    @State private var markdownRouter: OrbitMacStageActionRouter

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        requestId: String,
        title: String,
        planPayload: FfiPlanApprovalPayload,
        allowedDecisions: [String],
        hostId: String,
        agentId: String
    ) {
        self.store = store
        self.preferences = preferences
        self.requestId = requestId
        self.title = title
        self.planPayload = planPayload
        self.allowedDecisions = allowedDecisions
        self.hostId = hostId
        self.agentId = agentId

        let cached = OrbitPlanDraftCache.shared.entry(for: requestId)
        _draft = State(initialValue: cached ?? OrbitPlanDraftCache.Entry(markdown: planPayload.planMarkdown))
        _markdownRouter = State(initialValue: OrbitMacStageActionRouter(
            onOpenLink: { [weak store] target in
                store?.openStageLink(target)
            },
            onOpenMedia: { [weak store] pathOrUrl, alt, mediaKind in
                store?.openMediaPreview(pathOrUrl: pathOrUrl, alt: alt, mediaKind: mediaKind)
            },
            onResolveMediaURL: { [weak store] pathOrUrl in
                await store?.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
            },
            store: store
        ))
    }

    private var normalizedOriginalMarkdown: String {
        planPayload.planMarkdown.replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func computeIsModified() -> Bool {
        let currentNorm = draft.markdown.replacingOccurrences(of: "\r\n", with: "\n")
        return currentNorm.trimmingCharacters(in: .whitespacesAndNewlines)
            != normalizedOriginalMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var headerTitle: String {
        OrbitSubagentTreeLogic.resolvePlanReviewHeaderTitle(
            planTitle: planPayload.planTitle,
            title: title,
            fallbackTitle: OrbitL10n.tr("Implementation Plan")
        )
    }

    private var sessionCwd: String {
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        if let cwd = store.stagePool.existingStoreUntracked(for: scope)?.agentCard?.cwd, !cwd.isEmpty {
            return cwd
        }
        return store.activeCwd
    }

    private var relativePlanFilePath: String? {
        guard let raw = planPayload.planFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let rel = OrbitMacStageLogic.stripWorkspacePrefix(raw, cwd: sessionCwd)
        return rel.isEmpty ? raw : rel
    }

    private var preParsedUnmodifiedBlocks: [FfiRichBlock] {
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        if let pending = store.stagePool.existingStoreUntracked(for: scope)?.pendingPlanApproval,
           pending.requestId == requestId,
           !pending.blocks.isEmpty {
            return pending.blocks
        }
        return []
    }

    private var contentHeight: CGFloat {
        draft.isExpanded ? 460 : 240
    }

    private func allowDecisionToken(isModified: Bool) -> String {
        let allowMatch = allowedDecisions.first { raw in
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return norm == "allow" || norm == "allow_once" || norm == "accept" || norm == "approve"
        }
        if isModified {
            return "approve_with_edits"
        }
        return allowMatch ?? "approve_and_build"
    }

    public var body: some View {
        let isBusy = submittingAction != nil
        let modified = computeIsModified()
        let canSendRevision = !draft.feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || modified
        let activeBlocks = modified ? (parsedPreviewBlocks ?? []) : (preParsedUnmodifiedBlocks.isEmpty ? (parsedPreviewBlocks ?? []) : preParsedUnmodifiedBlocks)

        VStack(alignment: .leading, spacing: 0) {
            // Header bar
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(nsColor: .systemOrange))
                    .frame(width: 7, height: 7)

                OrbitLucideIcon(.scrollText, size: 13.5)
                    .foregroundStyle(Color.accentColor)

                Text(headerTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)

                if modified {
                    Text(OrbitL10n.tr("Modified"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(nsColor: .systemOrange).opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 8)

                if let relPath = relativePlanFilePath, let fullPath = planPayload.planFilePath {
                    Button {
                        store.openStageLink(fullPath)
                    } label: {
                        HStack(spacing: 4) {
                            OrbitLucideIcon(.fileText, size: 11.5)
                            Text(relPath)
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            OrbitLucideIcon(.arrowUpRight, size: 10)
                                .opacity(0.75)
                        }
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(nsColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 190)
                    .help(OrbitL10n.tr("Open plan file in File Viewer"))
                }

                Picker("", selection: $draft.tabMode) {
                    Text(OrbitL10n.tr("Preview")).tag(OrbitPlanDraftCache.Entry.TabMode.preview)
                    Text(OrbitL10n.tr("Edit")).tag(OrbitPlanDraftCache.Entry.TabMode.edit)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 128)
                .disabled(isBusy)

                if modified {
                    Button {
                        draft.markdown = planPayload.planMarkdown
                    } label: {
                        OrbitLucideIcon(.rotateCw, size: 12)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .disabled(isBusy)
                    .help(OrbitL10n.tr("Reset edits to original plan"))
                }

                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        draft.isExpanded.toggle()
                    }
                } label: {
                    OrbitLucideIcon(draft.isExpanded ? .minimize2 : .maximize2, size: 12)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .disabled(isBusy)
                .help(draft.isExpanded ? OrbitL10n.tr("Collapse plan height") : OrbitL10n.tr("Expand plan height"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            // Optional summary callout
            if let summary = planPayload.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
               !summary.isEmpty,
               summary != planPayload.planMarkdown.trimmingCharacters(in: .whitespacesAndNewlines) {
                Divider().opacity(0.55)
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        .padding(.top, 2)
                    Text(summary)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .quaternarySystemFill).opacity(0.4))
            }

            Divider().opacity(0.55)

            // Plan body: Preview or Edit
            if draft.tabMode == .preview {
                ScrollView(.vertical, showsIndicators: true) {
                    if draft.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(OrbitL10n.tr("Empty plan content"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        OrbitMacStageMarkdownView(
                            blocks: activeBlocks,
                            fallbackText: draft.markdown,
                            density: preferences.density,
                            compact: true,
                            router: markdownRouter
                        )
                        .equatable()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxHeight: contentHeight)
            } else {
                TextEditor(text: $draft.markdown)
                    .font(.system(size: preferences.codeFontSize, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 150, maxHeight: contentHeight)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .disabled(isBusy)
            }

            // Requested permissions (`allowedPrompts`) strip
            if !planPayload.allowedPrompts.isEmpty {
                Divider().opacity(0.55)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text(OrbitL10n.fmt("Requested permissions (%d):", planPayload.allowedPrompts.count))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        ForEach(planPayload.allowedPrompts, id: \.self) { perm in
                            Text(perm)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .labelColor).opacity(0.85))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                }
                .background(Color(nsColor: .quaternarySystemFill).opacity(0.35))
            }

            // Optional inline revision feedback drawer
            if draft.isFeedbackOpen {
                Divider().opacity(0.55)
                VStack(alignment: .leading, spacing: 6) {
                    TextField(
                        OrbitL10n.tr("Describe requested plan changes…"),
                        text: $draft.feedback,
                        axis: .vertical
                    )
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                    .font(.system(size: 12))
                    .disabled(isBusy)

                    HStack(spacing: 8) {
                        Text(
                            modified
                                ? OrbitL10n.tr("Your inline Markdown edits will be included.")
                                : OrbitL10n.tr("Ask the agent to revise the plan before building.")
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))

                        Spacer()

                        Button(OrbitL10n.tr("Cancel")) {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                draft.isFeedbackOpen = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy)

                        Button {
                            submitPlan(decision: "request_changes", isModified: modified)
                        } label: {
                            HStack(spacing: 5) {
                                if submittingAction == "request_changes" {
                                    ProgressView().controlSize(.mini)
                                }
                                Text(OrbitL10n.tr("Send Changes"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isBusy || !canSendRevision)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(nsColor: .quaternarySystemFill).opacity(0.35))
            }

            Divider().opacity(0.55)

            // Footer action bar
            HStack(spacing: 8) {
                Button(role: .destructive) {
                    submitPlan(decision: "reject", isModified: modified)
                } label: {
                    HStack(spacing: 5) {
                        if submittingAction == "reject" {
                            ProgressView().controlSize(.mini)
                        }
                        Text(OrbitL10n.tr("Reject"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)

                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        draft.isFeedbackOpen.toggle()
                    }
                } label: {
                    Label(OrbitL10n.tr("Request Changes"), systemImage: "text.bubble")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)

                Spacer(minLength: 6)

                Button {
                    submitPlan(decision: allowDecisionToken(isModified: modified), isModified: modified)
                } label: {
                    HStack(spacing: 5) {
                        if submittingAction == "approve" {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10))
                        }
                        Text(
                            modified
                                ? OrbitL10n.tr("Approve with Edits")
                                : OrbitL10n.tr("Approve & Build")
                        )
                        if !isBusy {
                            OrbitDecisionShortcutBadge(keys: "⌘↵", inverted: true)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)
                .modifier(OptionalCommandShortcutModifier(
                    enabled: !isBusy && !draft.isFeedbackOpen,
                    key: .return,
                    modifiers: .command
                ))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
        )
        .onChange(of: requestId) { _, nextRequestId in
            let restored = OrbitPlanDraftCache.shared.entry(for: nextRequestId)
                ?? OrbitPlanDraftCache.Entry(markdown: planPayload.planMarkdown)
            draft = restored
            parsedPreviewBlocks = nil
            submittingAction = nil
        }
        .onChange(of: draft) { _, nextDraft in
            OrbitPlanDraftCache.shared.save(nextDraft, for: requestId)
        }
        .task(id: "\(draft.tabMode.rawValue)::\(draft.markdown.hashValue)::\(modified)") {
            guard draft.tabMode == .preview else { return }
            if !modified && !preParsedUnmodifiedBlocks.isEmpty {
                parsedPreviewBlocks = nil
                return
            }
            let markdownToParse = draft.markdown
            guard !markdownToParse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                parsedPreviewBlocks = []
                return
            }
            let blocks = await OrbitCoreExecutor.shared.runCancellable(lane: .userInitiated) {
                parseMarkdownPreview(markdown: markdownToParse, streaming: false)
            }
            guard !Task.isCancelled, let blocks else { return }
            parsedPreviewBlocks = blocks
        }
    }

    private func submitPlan(decision: String, isModified: Bool) {
        guard submittingAction == nil else { return }
        let isReject = decision == "reject" || decision == "dismiss"
        let isChanges = decision == "request_changes"
        submittingAction = isReject ? "reject" : (isChanges ? "request_changes" : "approve")

        let editedMarkdown: String? = (!isReject && isModified) ? draft.markdown : nil
        let feedbackText: String? = {
            guard !isReject else { return nil }
            let trimmed = draft.feedback.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()

        Task { @MainActor in
            let ok = await store.resolvePlanApprovalWithEdits(
                hostId: hostId,
                agentId: agentId,
                requestId: requestId,
                decision: decision,
                editedPlanMarkdown: editedMarkdown,
                feedback: feedbackText
            )
            // Keep draft cached if RPC failed or merely dismissed/rejected so user's inline edits aren't lost;
            // clear draft cache ONLY once approval or revision RPC succeeds.
            if ok && !isReject {
                OrbitPlanDraftCache.shared.remove(for: requestId)
            }
            submittingAction = nil
        }
    }
}

// MARK: - 5. Interactive Selective Rewind Sheet (Per-File Restore Paths, Conflicts & Inline Reverse Diff)

public struct OrbitMacStageRewindSheet: View {
    @Bindable var store: OrbitMacAppStore
    public let hostId: String
    public let agentId: String
    public let toBeforeSeq: UInt64
    public let promptText: String
    public let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var preview: FfiRewindPreview?
    @State private var isLoadingPreview: Bool = true
    @State private var previewError: String?
    @State private var restoreFiles: Bool = true
    @State private var selectedPaths: Set<String> = []
    @State private var inspectedFilePath: String?
    @State private var isSubmitting: Bool = false
    @State private var reloadNonce: UInt64 = 0

    public init(
        store: OrbitMacAppStore,
        hostId: String,
        agentId: String,
        toBeforeSeq: UInt64,
        promptText: String,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.hostId = hostId
        self.agentId = agentId
        self.toBeforeSeq = toBeforeSeq
        self.promptText = promptText
        self.onDismiss = onDismiss
    }

    private var scope: OrbitSessionScopeKey {
        OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
    }

    private var cwd: String {
        if let agentCwd = store.stagePool.existingStore(for: scope)?.agentCard?.cwd, !agentCwd.isEmpty {
            return agentCwd
        }
        return store.activeCwd
    }

    private var isAgentRunning: Bool {
        if let stageCard = store.stagePool.existingStore(for: scope)?.agentCard {
            return stageCard.isForegroundRunning
        }
        return store.fleet.hostDetailsById[hostId]?.agents
            .first(where: { $0.agentId == agentId })?.isForegroundRunning ?? false
    }

    private var affectedTurnsCount: Int {
        guard let turns = store.stagePool.existingStore(for: scope)?.turns else { return 1 }
        let count = turns.filter { $0.anchorSeq >= toBeforeSeq }.count
        return max(1, count)
    }

    private var files: [FfiRewindPreviewFile] {
        preview?.files ?? []
    }

    private var externalConflictCount: Int {
        let topLevel = preview?.externalConflicts.count ?? 0
        let perFile = files.filter(\.hasExternalConflict).count
        return max(topLevel, perFile)
    }

    private var selectedOrderedPaths: [String] {
        files.map(\.path).filter { selectedPaths.contains($0) }
    }

    private var inspectedFile: FfiRewindPreviewFile? {
        guard let path = inspectedFilePath else { return nil }
        return files.first(where: { $0.path == path })
    }

    public var body: some View {
        let sheetWidth: CGFloat = inspectedFile != nil ? 720 : 500
        let selectedCount = selectedOrderedPaths.count
        let canRestoreFiles = !files.isEmpty && restoreFiles && selectedCount > 0

        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "arrow.uturn.backward.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(OrbitL10n.tr("Rewind to this turn?"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .labelColor))
                    Text(
                        affectedTurnsCount > 1
                            ? OrbitL10n.fmt("Removes %d turn(s) from conversation history and returns the prompt to the composer.", affectedTurnsCount)
                            : OrbitL10n.tr("Removes this turn from conversation history and returns the prompt to the composer.")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Prompt being rewound
            let trimmedPrompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPrompt.isEmpty {
                Text(trimmedPrompt)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .lineLimit(3)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color(nsColor: .quaternarySystemFill),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
            }

            // Active turn warning
            if isAgentRunning {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .padding(.top, 1)
                    Text(OrbitL10n.tr("This agent is currently running. Rewinding will stop the active turn first."))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .systemOrange).opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .systemOrange).opacity(0.28), lineWidth: 0.5)
                )
            }

            // Preview loading / error / selective file list
            if isLoadingPreview {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Checking checkpoint and modified files…"))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
                .padding(.vertical, 4)
            } else if let previewError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(Color(nsColor: .systemOrange))
                    Text(previewError)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(2)
                    Spacer()
                    Button(OrbitL10n.tr("Retry")) {
                        reloadNonce &+= 1
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color(nsColor: .quaternarySystemFill).opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if !files.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if externalConflictCount > 0 && restoreFiles {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(nsColor: .systemOrange))
                                .padding(.top, 1)
                            Text(
                                OrbitL10n.fmt(
                                    "%d file(s) were modified externally since this checkpoint. Uncheck any file you want to keep as-is.",
                                    externalConflictCount
                                )
                            )
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .systemOrange).opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color(nsColor: .systemOrange).opacity(0.28), lineWidth: 0.5)
                        )
                    }

                    // Master checkbox + count
                    HStack {
                        Toggle(
                            OrbitL10n.tr("Restore modified files"),
                            isOn: Binding(
                                get: { restoreFiles && selectedCount > 0 },
                                set: { next in
                                    restoreFiles = next
                                    if next && selectedPaths.isEmpty {
                                        selectedPaths = Set(files.map(\.path))
                                    }
                                }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12.5, weight: .medium))
                        .disabled(isSubmitting)

                        Spacer()

                        Text(OrbitL10n.fmt("%d / %d selected", restoreFiles ? selectedCount : 0, files.count))
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }

                    // Per-file checkbox rows with conflict badges + inline reverse diff disclosure
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(files, id: \.path) { file in
                                rewindFileRow(file)
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 190)
                    .opacity(restoreFiles ? 1.0 : 0.5)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                    )

                    // Inline reverse diff preview for the inspected file
                    if let inspected = inspectedFile {
                        let reverseLines = Self.resolveReverseDiffLines(for: inspected)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.left.arrow.right.square")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                Text(OrbitMacStageLogic.stripWorkspacePrefix(inspected.path, cwd: cwd))
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(OrbitL10n.tr("(reverse diff preview)"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                Spacer()
                                Button {
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                                        inspectedFilePath = nil
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            }

                            if reverseLines.isEmpty {
                                Text(OrbitL10n.tr("No inline diff lines available for this file."))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            } else {
                                OrbitDecisionInlineDiffView(
                                    lines: reverseLines,
                                    codeFontSize: 11.5,
                                    maxHeight: 220,
                                    maxLines: 200
                                )
                            }
                        }
                    }
                }
            } else {
                Text(OrbitL10n.tr("No workspace file changes recorded after this turn."))
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }

            Divider().opacity(0.6)

            // Footer: Cancel + "Restore conversation only" vs "Restore conversation & selected files"
            HStack(spacing: 8) {
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isSubmitting)

                Spacer()

                if canRestoreFiles {
                    Button {
                        performRewind(shouldRestoreFiles: false)
                    } label: {
                        Text(OrbitL10n.tr("Restore conversation only"))
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSubmitting)
                }

                Button {
                    performRewind(shouldRestoreFiles: canRestoreFiles)
                } label: {
                    HStack(spacing: 6) {
                        if isSubmitting {
                            ProgressView().controlSize(.small)
                        }
                        Text(
                            canRestoreFiles
                                ? OrbitL10n.fmt("Restore conversation & %d file(s)", selectedCount)
                                : OrbitL10n.tr("Restore conversation only")
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitting || isLoadingPreview)
            }
        }
        .padding(20)
        .frame(width: sheetWidth)
        .animation(OrbitMotion.resolve(OrbitMotion.panel, reduceMotion: reduceMotion), value: inspectedFilePath)
        .task(id: "\(hostId)::\(agentId)::\(toBeforeSeq)::\(reloadNonce)") {
            isLoadingPreview = true
            previewError = nil
            do {
                let loaded = try await store.previewRewindSession(
                    hostId: hostId,
                    agentId: agentId,
                    toSeq: toBeforeSeq
                )
                guard !Task.isCancelled else { return }
                preview = loaded
                selectedPaths = Set(loaded.files.map(\.path))
                restoreFiles = !loaded.files.isEmpty
                isLoadingPreview = false
            } catch {
                guard !Task.isCancelled else { return }
                preview = nil
                previewError = error.localizedDescription
                restoreFiles = false
                isLoadingPreview = false
            }
        }
    }

    @ViewBuilder
    private func rewindFileRow(_ file: FfiRewindPreviewFile) -> some View {
        let isChecked = restoreFiles && selectedPaths.contains(file.path)
        let isInspected = inspectedFilePath == file.path
        let hasDiff = (file.diffFile?.lines.isEmpty == false)
            || !file.reverseUnifiedDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let relPath = OrbitMacStageLogic.stripWorkspacePrefix(file.path, cwd: cwd)

        HStack(spacing: 7) {
            Toggle(
                "",
                isOn: Binding(
                    get: { isChecked },
                    set: { checked in
                        if checked {
                            selectedPaths.insert(file.path)
                            restoreFiles = true
                        } else {
                            selectedPaths.remove(file.path)
                            if selectedPaths.isEmpty {
                                restoreFiles = false
                            }
                        }
                    }
                )
            )
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(isSubmitting)

            Button {
                guard hasDiff else { return }
                OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                    inspectedFilePath = isInspected ? nil : file.path
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: file.action.lowercased() == "delete" ? "doc.badge.minus" : "doc.text")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                    Text(relPath.isEmpty ? file.path : relPath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(isChecked ? Color(nsColor: .labelColor) : Color(nsColor: .tertiaryLabelColor))
                        .strikethrough(!isChecked)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if file.hasExternalConflict {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9))
                            Text(OrbitL10n.tr("Conflict"))
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color(nsColor: .systemOrange).opacity(0.14), in: Capsule())
                        .help(OrbitL10n.tr("Modified externally since this checkpoint"))
                    }

                    if file.additions > 0 || file.deletions > 0 {
                        HStack(spacing: 3) {
                            if file.additions > 0 {
                                Text("+\(file.additions)")
                                    .foregroundStyle(Color(nsColor: .systemGreen))
                            }
                            if file.deletions > 0 {
                                Text("-\(file.deletions)")
                                    .foregroundStyle(Color(nsColor: .systemRed))
                            }
                        }
                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    }

                    if hasDiff {
                        Image(systemName: isInspected ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isInspected ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasDiff)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            isInspected ? Color.accentColor.opacity(0.11) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }

    private func performRewind(shouldRestoreFiles: Bool) {
        guard !isSubmitting else { return }
        isSubmitting = true
        let orderedSelected = selectedOrderedPaths
        let pathsToRestore: [String]? = {
            guard shouldRestoreFiles, !orderedSelected.isEmpty else { return nil }
            return orderedSelected.count < files.count ? orderedSelected : nil
        }()

        Task { @MainActor in
            let ok = await store.rewindSessionWithPaths(
                hostId: hostId,
                agentId: agentId,
                toBeforeSeq: toBeforeSeq,
                restoreFiles: shouldRestoreFiles,
                restorePaths: pathsToRestore
            )
            isSubmitting = false
            if ok {
                onDismiss()
            }
        }
    }

    private static func resolveReverseDiffLines(for file: FfiRewindPreviewFile) -> [FfiDiffLine] {
        if let diffFile = file.diffFile, !diffFile.lines.isEmpty {
            return diffFile.lines
        }
        let raw = file.reverseUnifiedDiff.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }
        return OrbitMacStageLogic.parseUnifiedDiffFallback(raw)
    }
}
