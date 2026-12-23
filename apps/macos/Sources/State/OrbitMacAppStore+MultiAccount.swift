import Foundation
import OrbitAppleCore
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Multi-Account Slots, Per-Draft Overrides, Per-Project Pinning & Mid-Session Switching

extension OrbitMacAppStore {
    public static let oneClickMultiAccountProviders: Set<FfiProviderKind> = [
        .antigravity,
        .codex,
        .claudeCode,
    ]

    /// Reactive, zero-JSON snapshot of a host's multi-account slots, capabilities, failover
    /// policy, and active failovers. Subscribes strictly to `fleet.accountSlotsSnapshotByHostId[hostId]`
    /// (with legacy JSON fallback for unit-test fixtures), so sibling-agent streaming ticks never invalidate callers.
    public func accountSlotsSnapshot(forHostId hostId: String) -> OrbitAccountSlotsSnapshot {
        guard !hostId.isEmpty else { return OrbitAccountSlotsSnapshot() }
        if let typed = fleet.accountSlotsSnapshotByHostId[hostId] {
            if let cached = composerParity.typedAccountSlotsCacheByHost[hostId],
               cached.ffi == typed {
                return cached.snapshot
            }
            let converted = OrbitStageFailoverLogic.fromFfi(typed)
            composerParity.typedAccountSlotsCacheByHost[hostId] = (typed, converted)
            return converted
        }
        if let rawJson = fleet.accountSlotsJsonByHostId[hostId], !rawJson.isEmpty {
            if let cached = composerParity.decodedAccountSlotsCacheByHost[hostId],
               cached.json == rawJson {
                return cached.snapshot
            }
            if let decoded = OrbitStageFailoverLogic.decodeSnapshot(fromJson: rawJson) {
                composerParity.decodedAccountSlotsCacheByHost[hostId] = (rawJson, decoded)
                return decoded
            }
        }
        return composerParity.fallbackAccountSlotsByHost[hostId] ?? OrbitAccountSlotsSnapshot()
    }

    /// Ensures account slots have been hydrated for `hostId` when a view mounts before
    /// `FfiHostDetail.accountSlotsSnapshot` arrives.
    public func ensureAccountSlotsLoaded(hostId: String) {
        guard !hostId.isEmpty,
              let core = session?.core,
              !composerParity.inFlightAccountSlotsFetchHosts.contains(hostId) else {
            return
        }
        let existing = accountSlotsSnapshot(forHostId: hostId)
        guard existing.slots.isEmpty && existing.capabilities.isEmpty else { return }
        composerParity.inFlightAccountSlotsFetchHosts.insert(hostId)
        Task { @MainActor [weak self] in
            defer { self?.composerParity.inFlightAccountSlotsFetchHosts.remove(hostId) }
            guard let self else { return }
            let fetched: OrbitAccountSlotsSnapshot? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                guard let snap = try? core.listAccountSlots(hostId: hostId) else { return nil }
                return OrbitStageFailoverLogic.fromFfi(snap)
            }
            guard self.session != nil, let fetched else { return }
            if self.composerParity.fallbackAccountSlotsByHost[hostId] != fetched {
                self.composerParity.fallbackAccountSlotsByHost[hostId] = fetched
            }
        }
    }

    public func domainQuotas(forHostId hostId: String) -> [OrbitQuotaSnapshotRecord] {
        guard !hostId.isEmpty else { return [] }
        return OrbitKeyedProviderQuota.buildDomainQuotas(from: fleet.quotasByHostId[hostId] ?? [])
    }

    public func providerAccountSlots(
        hostId: String,
        provider: FfiProviderKind
    ) -> [OrbitAccountSlotRecord] {
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        return accountSlotsSnapshot(forHostId: hostId).slots.filter {
            OrbitAgentLogic.normalizedProviderId($0.provider) == slug
        }
    }

    public func providerAccountCapability(
        hostId: String,
        provider: FfiProviderKind
    ) -> OrbitAccountProviderCapability? {
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        return accountSlotsSnapshot(forHostId: hostId).capabilities.first {
            OrbitAgentLogic.normalizedProviderId($0.provider) == slug
        }
    }

    public func supportsMultiAccount(hostId: String, provider: FfiProviderKind) -> Bool {
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        guard OrbitAccountsQuotaLogic.multiAccountProviders.contains(slug) else { return false }
        if let cap = providerAccountCapability(hostId: hostId, provider: provider) {
            return cap.supported
        }
        return Self.oneClickMultiAccountProviders.contains(provider)
    }

    /// Providers on `hostId` that currently have >= 2 slots (used by Project Pinning menus).
    public func multiAccountProvidersWithMultipleSlots(hostId: String) -> [FfiProviderKind] {
        let snap = accountSlotsSnapshot(forHostId: hostId)
        var counts: [String: Int] = [:]
        for slot in snap.slots where slot.authState != .unauthenticated {
            let slug = OrbitAgentLogic.normalizedProviderId(slot.provider)
            if OrbitAccountsQuotaLogic.multiAccountProviders.contains(slug) {
                counts[slug, default: 0] += 1
            }
        }
        var result: [FfiProviderKind] = []
        for slug in OrbitAccountsQuotaLogic.multiAccountProviders {
            if (counts[slug] ?? 0) >= 2, let kind = OrbitStageFailoverLogic.parseProviderKind(from: slug) {
                result.append(kind)
            }
        }
        return result
    }

    // MARK: - Ephemeral Draft Account Overrides (`"<hostId>::<providerSlug>" -> slotId`)

    public static func draftAccountSlotKey(hostId: String, provider: FfiProviderKind) -> String {
        "\(hostId.trimmingCharacters(in: .whitespacesAndNewlines))::\(OrbitStageFailoverLogic.wireProviderSlug(for: provider))"
    }

    public func draftAccountSlotId(hostId: String, provider: FfiProviderKind) -> String? {
        let key = Self.draftAccountSlotKey(hostId: hostId, provider: provider)
        guard let raw = composerParity.draftAccountSlotsByKey[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let slots = providerAccountSlots(hostId: hostId, provider: provider)
        if slots.isEmpty { return raw }
        guard let matched = slots.first(where: { $0.slotId == raw }),
              matched.authState != .unauthenticated && matched.authState != .authRequired else {
            return nil
        }
        return raw
    }

    public func setDraftAccountSlot(hostId: String, provider: FfiProviderKind, slotId: String?) {
        let key = Self.draftAccountSlotKey(hostId: hostId, provider: provider)
        let normalized = slotId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalized, !normalized.isEmpty {
            if composerParity.draftAccountSlotsByKey[key] != normalized {
                composerParity.draftAccountSlotsByKey[key] = normalized
            }
        } else if composerParity.draftAccountSlotsByKey[key] != nil {
            composerParity.draftAccountSlotsByKey.removeValue(forKey: key)
        }
    }

    // MARK: - Synced Per-Project Default Account Pinning (`ClientUiPreferences.project_account_slots`)

    public func projectAccountSlotId(
        hostId: String,
        cwd: String,
        provider: FfiProviderKind
    ) -> String? {
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        return OrbitAccountsQuotaLogic.resolveProjectAccountSlotId(
            from: sidebarPrefs.projectAccountSlotsByKey,
            hostId: hostId,
            cwd: cwd,
            provider: slug
        )
    }

    public func exactProjectAccountSlotId(
        hostId: String,
        cwd: String,
        provider: FfiProviderKind
    ) -> String? {
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        let key = OrbitAccountsQuotaLogic.projectAccountSlotKey(hostId: hostId, cwd: cwd, provider: slug)
        guard !key.isEmpty else { return nil }
        return sidebarPrefs.projectAccountSlotsByKey[key]
    }

    public func setProjectAccountSlot(
        hostId: String,
        cwd: String,
        provider: FfiProviderKind,
        slotId: String?
    ) {
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        let key = OrbitAccountsQuotaLogic.projectAccountSlotKey(hostId: hostId, cwd: cwd, provider: slug)
        guard !key.isEmpty else { return }
        let normalized = slotId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let patchValue: Any
        if let normalized, !normalized.isEmpty {
            guard sidebarPrefs.projectAccountSlotsByKey[key] != normalized else { return }
            sidebarPrefs.projectAccountSlotsByKey[key] = normalized
            patchValue = normalized
        } else {
            guard sidebarPrefs.projectAccountSlotsByKey[key] != nil else { return }
            sidebarPrefs.projectAccountSlotsByKey.removeValue(forKey: key)
            patchValue = NSNull()
        }
        enqueueUiPreferencesJsonPatch(["project_account_slots": [key: patchValue]])
    }

    // MARK: - Effective Resolution (Draft Precedence & Active Session Slot)

    public func resolvedDraftAccount(
        hostId: String,
        cwd: String,
        provider: FfiProviderKind,
        model: String?
    ) -> OrbitResolvedDraftAccount {
        let snap = accountSlotsSnapshot(forHostId: hostId)
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        let pSlots = snap.slots.filter { OrbitAgentLogic.normalizedProviderId($0.provider) == slug }
        let quotas = domainQuotas(forHostId: hostId)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        return OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
            draftOverrideSlotId: draftAccountSlotId(hostId: hostId, provider: provider),
            projectPinnedSlotId: projectAccountSlotId(hostId: hostId, cwd: cwd, provider: provider),
            slotsForProvider: pSlots,
            quotas: quotas,
            newSessionStrategy: snap.newSessionStrategy,
            slotRoles: snap.slotRoles,
            model: model,
            nowMs: nowMs
        )
    }

    public func resolvedSessionAccountSlot(
        hostId: String,
        agent: FfiAgentCard
    ) -> OrbitAccountSlotRecord? {
        let snap = accountSlotsSnapshot(forHostId: hostId)
        let slug = OrbitStageFailoverLogic.wireProviderSlug(for: agent.provider)
        let pSlots = snap.slots.filter { OrbitAgentLogic.normalizedProviderId($0.provider) == slug }
        let failover = snap.activeFailovers.first(where: { $0.agentId == agent.agentId })
        return OrbitAccountsQuotaLogic.resolveActiveSlotForAgent(
            pinnedSlotId: agent.labels["orbit.account_slot_id"],
            failoverStatus: failover?.status.rawValue,
            failoverCurrentSlotId: failover?.currentSlotId,
            slotsForProvider: pSlots
        )
    }

    // MARK: - Account Switch / Default Mutation / Login Sheet Actions

    public struct OrbitSessionSwitchActivity: Equatable, Sendable {
        public let isBusy: Bool
        public let isAwaitingApproval: Bool
        public let isBackgroundWaiting: Bool

        public init(isBusy: Bool, isAwaitingApproval: Bool, isBackgroundWaiting: Bool) {
            self.isBusy = isBusy
            self.isAwaitingApproval = isAwaitingApproval
            self.isBackgroundWaiting = isBackgroundWaiting
        }
    }

    public func sessionActivityForAccountSwitch(
        hostId: String,
        agentId: String?
    ) -> OrbitSessionSwitchActivity {
        guard !hostId.isEmpty, let agentId, !agentId.isEmpty else {
            return OrbitSessionSwitchActivity(isBusy: false, isAwaitingApproval: false, isBackgroundWaiting: false)
        }
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let card = stagePool.existingStore(for: scope)?.agentCard
            ?? fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId })
        let isForeground = card?.isForegroundRunning ?? false
        let isApproval = card?.isAwaitingPermission ?? false
        let isWaiting = card?.isBackgroundWaiting ?? false
        return OrbitSessionSwitchActivity(
            isBusy: isForeground || isApproval || isWaiting,
            isAwaitingApproval: isApproval,
            isBackgroundWaiting: isWaiting
        )
    }

    @discardableResult
    public func switchConversationAccountSlot(
        hostId: String,
        agentId: String,
        targetSlot: OrbitAccountSlotRecord,
        resumePartialTurn: Bool = false,
        timing: String = "defer_if_busy"
    ) async -> Bool {
        guard !hostId.isEmpty, !agentId.isEmpty, let core = session?.core else { return false }
        let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(
            targetSlot,
            defaultLabel: OrbitL10n.tr("Default")
        )
        do {
            let rawJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.switchConversationAccountWithTimingJson(
                    hostId: hostId,
                    agentId: agentId,
                    targetSlotId: targetSlot.slotId,
                    resumePartialTurn: resumePartialTurn,
                    timing: timing
                )
            }
            guard session != nil else { return true }
            let decoded = OrbitStageFailoverLogic.decodeSwitchResult(fromJson: rawJson)
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                _ = try? core.refreshQuotas(hostId: hostId)
            }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            if let stage = stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            await fleet.refreshSidebar(core: core)
            syncDerivedActiveState()
            if decoded?.deferred == true {
                showToast(
                    OrbitL10n.fmt("Will switch to %@ after this turn", displayName),
                    style: .info
                )
            } else if decoded?.transferTier == "cancelled_pending" {
                showToast(
                    OrbitL10n.tr("Cancelled pending account switch"),
                    style: .info
                )
            } else if decoded?.transferTier == "no_pending_switch" {
                // Switch already completed or was cancelled before this request arrived.
            } else if decoded?.transferTier == "tier2_credential_reload" {
                showToast(
                    OrbitL10n.tr("Reloaded provider credentials"),
                    style: .success
                )
            } else if decoded?.transferTier == "tier2_tail_handoff" {
                showToast(
                    OrbitL10n.fmt("Switched conversation to %@ (context restored)", displayName),
                    style: .success
                )
            } else {
                showToast(
                    OrbitL10n.fmt("Switched conversation to %@", displayName),
                    style: .success
                )
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func cancelPendingAccountSwitch(
        hostId: String,
        agentId: String
    ) async -> Bool {
        guard !hostId.isEmpty, !agentId.isEmpty, let core = session?.core else { return false }
        do {
            let rawJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.switchConversationAccountWithTimingJson(
                    hostId: hostId,
                    agentId: agentId,
                    targetSlotId: nil,
                    resumePartialTurn: false,
                    timing: "cancel_pending"
                )
            }
            guard session != nil else { return true }
            let decoded = OrbitStageFailoverLogic.decodeSwitchResult(fromJson: rawJson)
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            if decoded?.transferTier == "cancelled_pending" {
                showToast(OrbitL10n.tr("Cancelled pending account switch"), style: .info)
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func setDefaultAccountSlotQuick(
        hostId: String,
        provider: FfiProviderKind,
        slot: OrbitAccountSlotRecord,
        scope: String = "new_only"
    ) async -> Bool {
        guard !hostId.isEmpty, let core = session?.core else { return false }
        let providerSlug = OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(
            slot,
            defaultLabel: OrbitL10n.tr("Default")
        )
        do {
            let rawJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setDefaultAccountSlotWithScopeJson(
                    hostId: hostId,
                    provider: providerSlug,
                    slotId: slot.slotId,
                    migrationScope: scope
                )
            }
            guard session != nil else { return true }
            if let decoded = OrbitStageFailoverLogic.decodeSnapshot(fromJson: rawJson) {
                composerParity.fallbackAccountSlotsByHost[hostId] = decoded
            }
            let currentSnap = accountSlotsSnapshot(forHostId: hostId)
            if draftAccountSlotId(hostId: hostId, provider: provider) == slot.slotId,
               currentSnap.newSessionStrategy == "default_slot" {
                setDraftAccountSlot(hostId: hostId, provider: provider, slotId: nil)
            }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            showToast(
                OrbitL10n.fmt(
                    "Set %@ as default for %@",
                    displayName,
                    OrbitMacComposerLogic.providerDisplayName(provider)
                ),
                style: .success
            )
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func refreshHostQuotasAndAccountSlots(hostId: String) async {
        guard !hostId.isEmpty, let core = session?.core else { return }
        let fetched: OrbitAccountSlotsSnapshot? = await OrbitCoreExecutor.shared.run(lane: .utility) {
            _ = try? core.refreshQuotas(hostId: hostId)
            guard let snap = try? core.listAccountSlots(hostId: hostId) else { return nil }
            return OrbitStageFailoverLogic.fromFfi(snap)
        }
        guard session != nil else { return }
        if let fetched {
            composerParity.fallbackAccountSlotsByHost[hostId] = fetched
        }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
    }

    public func requestAccountSlotLogin(
        hostId: String,
        provider: FfiProviderKind,
        slotId: String? = nil,
        label: String? = nil,
        switchAgentId: String? = nil
    ) {
        ui.accountLoginRequest = OrbitMacAccountLoginRequest(
            hostId: hostId,
            provider: provider,
            slotId: slotId,
            methodId: nil,
            label: label,
            switchAgentId: switchAgentId
        )
    }
}
