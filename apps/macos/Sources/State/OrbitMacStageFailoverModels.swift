import Foundation
import OrbitCoreFFI

// MARK: - Stage Failover Models & Logic (6-State Quota / Rate-Limit / Delivery Reconciliation)

/// Wire status values mirroring `orbit_protocol::accounts::ConversationFailoverStatus`.
public enum OrbitStageFailoverStatus: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case idle
    case burstBackoff = "burst_backoff"
    case offerAvailable = "offer_available"
    case switching
    case pausedPartialTurn = "paused_partial_turn"
    case deliveryUncertain = "delivery_uncertain"
    case allExhausted = "all_exhausted"

    public var isActive: Bool {
        self != .idle
    }

    public var isDangerTone: Bool {
        self == .allExhausted || self == .deliveryUncertain
    }

    public var isQuotaBlocked: Bool {
        self == .offerAvailable || self == .pausedPartialTurn || self == .allExhausted
    }
}

/// Spare account candidate surfaced in the Stage failover strip.
public struct OrbitStageFailoverCandidate: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { slotId }
    public let slotId: String
    public let label: String
    public let remainingPercent: Double?
    public let resetsAtRfc3339: String?

    public init(
        slotId: String,
        label: String,
        remainingPercent: Double? = nil,
        resetsAtRfc3339: String? = nil
    ) {
        self.slotId = slotId
        self.label = label
        self.remainingPercent = remainingPercent
        self.resetsAtRfc3339 = resetsAtRfc3339
    }

    private enum CodingKeys: String, CodingKey {
        case slotId = "slot_id"
        case label
        case remainingPercent = "remaining_percent"
        case resetsAtRfc3339 = "resets_at"
    }
}

/// Live per-conversation failover state projected from `AccountSlotsSnapshotView.active_failovers`.
public struct OrbitStageFailoverState: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { "\(agentId)::\(epoch)::\(generation)" }
    public let agentId: String
    public let provider: String
    public let currentSlotId: String?
    public let status: OrbitStageFailoverStatus
    public let epoch: UInt64
    public let generation: UInt64
    public let burstRetries: Int
    public let pendingMsgId: String?
    public let pendingSwitchSlotId: String?
    public let candidates: [OrbitStageFailoverCandidate]
    public let earliestResetAtRfc3339: String?
    public let partialTurnSummary: String?
    public let detail: String?
    public let defaultCredentialChanged: Bool
    public let detectedDefaultAccount: String?
    public let updatedAtRfc3339: String?

    public init(
        agentId: String,
        provider: String,
        currentSlotId: String? = nil,
        status: OrbitStageFailoverStatus,
        epoch: UInt64 = 0,
        generation: UInt64 = 0,
        burstRetries: Int = 0,
        pendingMsgId: String? = nil,
        pendingSwitchSlotId: String? = nil,
        candidates: [OrbitStageFailoverCandidate] = [],
        earliestResetAtRfc3339: String? = nil,
        partialTurnSummary: String? = nil,
        detail: String? = nil,
        defaultCredentialChanged: Bool = false,
        detectedDefaultAccount: String? = nil,
        updatedAtRfc3339: String? = nil
    ) {
        self.agentId = agentId
        self.provider = provider
        self.currentSlotId = currentSlotId
        self.status = status
        self.epoch = epoch
        self.generation = generation
        self.burstRetries = burstRetries
        self.pendingMsgId = pendingMsgId
        self.pendingSwitchSlotId = pendingSwitchSlotId
        self.candidates = candidates
        self.earliestResetAtRfc3339 = earliestResetAtRfc3339
        self.partialTurnSummary = partialTurnSummary
        self.detail = detail
        self.defaultCredentialChanged = defaultCredentialChanged
        self.detectedDefaultAccount = detectedDefaultAccount
        self.updatedAtRfc3339 = updatedAtRfc3339
    }

    private enum CodingKeys: String, CodingKey {
        case agentId = "agent_id"
        case provider
        case currentSlotId = "current_slot_id"
        case status
        case epoch
        case generation
        case burstRetries = "burst_retries"
        case pendingMsgId = "pending_msg_id"
        case pendingSwitchSlotId = "pending_switch_slot_id"
        case candidates
        case earliestResetAtRfc3339 = "earliest_reset_at"
        case partialTurnSummary = "partial_turn_summary"
        case detail
        case defaultCredentialChanged = "default_credential_changed"
        case detectedDefaultAccount = "detected_default_account"
        case updatedAtRfc3339 = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agentId = try c.decode(String.self, forKey: .agentId)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? ""
        currentSlotId = try c.decodeIfPresent(String.self, forKey: .currentSlotId)
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status) ?? "idle"
        status = OrbitStageFailoverStatus(rawValue: rawStatus) ?? .idle
        epoch = try c.decodeIfPresent(UInt64.self, forKey: .epoch) ?? 0
        generation = try c.decodeIfPresent(UInt64.self, forKey: .generation) ?? 0
        burstRetries = try c.decodeIfPresent(Int.self, forKey: .burstRetries) ?? 0
        pendingMsgId = try c.decodeIfPresent(String.self, forKey: .pendingMsgId)
        pendingSwitchSlotId = try c.decodeIfPresent(String.self, forKey: .pendingSwitchSlotId)
        candidates = try c.decodeIfPresent([OrbitStageFailoverCandidate].self, forKey: .candidates) ?? []
        earliestResetAtRfc3339 = try c.decodeIfPresent(String.self, forKey: .earliestResetAtRfc3339)
        partialTurnSummary = try c.decodeIfPresent(String.self, forKey: .partialTurnSummary)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        defaultCredentialChanged = try c.decodeIfPresent(Bool.self, forKey: .defaultCredentialChanged) ?? false
        detectedDefaultAccount = try c.decodeIfPresent(String.self, forKey: .detectedDefaultAccount)
        updatedAtRfc3339 = try c.decodeIfPresent(String.self, forKey: .updatedAtRfc3339)
    }
}

/// Multi-account capability boundary per provider projected from `AccountSlotsSnapshotView`.
public struct OrbitAccountProviderCapability: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { provider }
    public let provider: String
    public let supported: Bool
    public let maxSlots: Int
    public let isolationKind: String
    public let reason: String?

    public init(
        provider: String,
        supported: Bool,
        maxSlots: Int = 3,
        isolationKind: String = "env_dir",
        reason: String? = nil
    ) {
        self.provider = provider
        self.supported = supported
        self.maxSlots = maxSlots
        self.isolationKind = isolationKind
        self.reason = reason
    }
}

/// Decoded snapshot of `AccountSlotsSnapshotView` (`FfiHostDetail.accountSlotsSnapshotJson` / `listAccountSlotsJson`).
public struct OrbitAccountSlotsSnapshot: Equatable, Sendable {
    public let slots: [OrbitAccountSlotRecord]
    public let capabilities: [OrbitAccountProviderCapability]
    public let failoverMode: String
    public let newSessionStrategy: String
    public let slotRoles: [String: String]
    public let activeFailovers: [OrbitStageFailoverState]

    public init(
        slots: [OrbitAccountSlotRecord] = [],
        capabilities: [OrbitAccountProviderCapability] = [],
        failoverMode: String = "manual",
        newSessionStrategy: String = "default_slot",
        slotRoles: [String: String] = [:],
        activeFailovers: [OrbitStageFailoverState] = []
    ) {
        self.slots = slots
        self.capabilities = capabilities
        self.failoverMode = failoverMode
        self.newSessionStrategy = newSessionStrategy
        self.slotRoles = slotRoles
        self.activeFailovers = activeFailovers
    }
}

/// Pure decoding, candidate resolution, and presentation helpers for Stage Quota & Account Failover.
public enum OrbitStageFailoverLogic {
    private struct WireAccountSlot: Decodable {
        let slot_id: String
        let provider: String
        let label: String?
        let account_email: String?
        let is_default: Bool?
        let is_system_default: Bool?
        let auth_state: String?
        let cooldown_until: String?
    }

    private struct WireAccountCapability: Decodable {
        let provider: String
        let supported: Bool?
        let max_slots: Int?
        let isolation_kind: String?
        let reason: String?
    }

    private struct WireFailoverPolicy: Decodable {
        let mode: String?
        let new_session_strategy: String?
        let slot_roles: [String: String]?
    }

    private struct WireAccountSlotsSnapshot: Decodable {
        let slots: [WireAccountSlot]?
        let capabilities: [WireAccountCapability]?
        let policy: WireFailoverPolicy?
        let active_failovers: [OrbitStageFailoverState]?
    }

    private struct WireSwitchResult: Decodable {
        let transfer_tier: String?
        let to_slot_id: String?
        let deferred: Bool?
    }

    public static func fromFfi(_ snapshot: FfiAccountSlotsSnapshot) -> OrbitAccountSlotsSnapshot {
        let slots: [OrbitAccountSlotRecord] = snapshot.slots.map { raw in
            OrbitAccountSlotRecord(
                provider: wireProviderSlug(for: raw.provider),
                slotId: raw.slotId,
                label: raw.label.isEmpty ? raw.slotId : raw.label,
                accountEmail: raw.accountEmail,
                isDefault: raw.isDefault,
                isSystemDefault: raw.isSystemDefault || (raw.slotId == OrbitAccountsQuotaLogic.defaultSlotId),
                authState: domainAuthState(for: raw.authState),
                cooldownUntilMs: raw.cooldownUntilMs
            )
        }
        let capabilities: [OrbitAccountProviderCapability] = snapshot.capabilities.map { cap in
            OrbitAccountProviderCapability(
                provider: wireProviderSlug(for: cap.provider),
                supported: cap.supported,
                maxSlots: max(1, Int(cap.maxSlots)),
                isolationKind: wireIsolationKind(for: cap.isolationKind),
                reason: cap.reason
            )
        }
        let activeFailovers: [OrbitStageFailoverState] = snapshot.activeFailovers.map { f in
            OrbitStageFailoverState(
                agentId: f.agentId,
                provider: wireProviderSlug(for: f.provider),
                currentSlotId: f.currentSlotId,
                status: domainFailoverStatus(for: f.status),
                epoch: f.epoch,
                generation: f.generation,
                burstRetries: Int(f.burstRetries),
                pendingMsgId: f.pendingMsgId,
                pendingSwitchSlotId: f.pendingSwitchSlotId,
                candidates: f.candidates.map { c in
                    OrbitStageFailoverCandidate(
                        slotId: c.slotId,
                        label: c.label,
                        remainingPercent: c.remainingPercent.map(Double.init),
                        resetsAtRfc3339: c.resetsAtRfc3339
                    )
                },
                earliestResetAtRfc3339: f.earliestResetAtRfc3339,
                partialTurnSummary: f.partialTurnSummary,
                detail: f.detail,
                defaultCredentialChanged: f.defaultCredentialChanged,
                detectedDefaultAccount: f.detectedDefaultAccount,
                updatedAtRfc3339: f.updatedAtRfc3339
            )
        }
        return OrbitAccountSlotsSnapshot(
            slots: slots,
            capabilities: capabilities,
            failoverMode: wireFailoverMode(for: snapshot.policy.mode),
            newSessionStrategy: wireSelectionStrategy(for: snapshot.policy.newSessionStrategy),
            slotRoles: snapshot.policy.slotRoles.mapValues { wireSchedulingRole(for: $0) },
            activeFailovers: activeFailovers
        )
    }

    public static func wireIsolationKind(for kind: FfiAccountIsolationKind) -> String {
        switch kind {
        case .envDir: return "env_dir"
        case .gcpAdc: return "gcp_adc"
        case .apiKey: return "api_key"
        case .singleHostUnsupported: return "single_host_unsupported"
        case .wrapperPinnedUnsupported: return "wrapper_pinned_unsupported"
        }
    }

    public static func wireAuthState(for state: FfiAccountSlotAuthState) -> String {
        switch state {
        case .ready: return "ready"
        case .unauthenticated: return "unauthenticated"
        case .authRequired: return "auth_required"
        case .cooldown: return "cooldown"
        case .exhausted: return "exhausted"
        case .unknown: return "unknown"
        }
    }

    public static func domainAuthState(for state: FfiAccountSlotAuthState) -> OrbitAccountSlotAuthState {
        switch state {
        case .ready: return .ready
        case .unauthenticated: return .unauthenticated
        case .authRequired: return .authRequired
        case .cooldown: return .cooldown
        case .exhausted: return .exhausted
        case .unknown: return .unknown
        }
    }

    public static func wireFailoverMode(for mode: FfiAccountFailoverMode) -> String {
        switch mode {
        case .manual: return "manual"
        case .autoAfterOptIn: return "auto_after_opt_in"
        }
    }

    public static func wireSelectionStrategy(for strategy: FfiAccountSelectionStrategy) -> String {
        switch strategy {
        case .defaultSlot: return "default_slot"
        case .leastUsedWeekly: return "least_used_weekly"
        case .soonestReset: return "soonest_reset"
        }
    }

    public static func wireSchedulingRole(for role: FfiAccountSlotSchedulingRole) -> String {
        switch role {
        case .auto: return "auto"
        case .standby: return "standby"
        case .paused: return "paused"
        }
    }

    public static func domainFailoverStatus(for status: FfiConversationFailoverStatus) -> OrbitStageFailoverStatus {
        switch status {
        case .idle: return .idle
        case .burstBackoff: return .burstBackoff
        case .offerAvailable: return .offerAvailable
        case .switching: return .switching
        case .pausedPartialTurn: return .pausedPartialTurn
        case .deliveryUncertain: return .deliveryUncertain
        case .allExhausted: return .allExhausted
        }
    }

    public static func decodeSnapshot(fromJson json: String) -> OrbitAccountSlotsSnapshot? {
        guard let data = json.data(using: .utf8),
              let wire = try? JSONDecoder().decode(WireAccountSlotsSnapshot.self, from: data) else {
            return nil
        }
        let slots: [OrbitAccountSlotRecord] = (wire.slots ?? []).map { raw in
            let state = OrbitAccountSlotAuthState(rawValue: (raw.auth_state ?? "").lowercased()) ?? .unknown
            let cooldownMs = raw.cooldown_until.flatMap { parseRfc3339Ms($0) }
            return OrbitAccountSlotRecord(
                provider: raw.provider,
                slotId: raw.slot_id,
                label: raw.label ?? raw.slot_id,
                accountEmail: raw.account_email,
                isDefault: raw.is_default ?? false,
                isSystemDefault: raw.is_system_default ?? (raw.slot_id == OrbitAccountsQuotaLogic.defaultSlotId),
                authState: state,
                cooldownUntilMs: cooldownMs
            )
        }
        let capabilities: [OrbitAccountProviderCapability] = (wire.capabilities ?? []).map { cap in
            OrbitAccountProviderCapability(
                provider: cap.provider,
                supported: cap.supported ?? false,
                maxSlots: max(1, cap.max_slots ?? 3),
                isolationKind: cap.isolation_kind ?? "env_dir",
                reason: cap.reason
            )
        }
        return OrbitAccountSlotsSnapshot(
            slots: slots,
            capabilities: capabilities,
            failoverMode: wire.policy?.mode ?? "manual",
            newSessionStrategy: wire.policy?.new_session_strategy ?? "default_slot",
            slotRoles: wire.policy?.slot_roles ?? [:],
            activeFailovers: wire.active_failovers ?? []
        )
    }

    public static func decodeSwitchResult(fromJson json: String) -> (transferTier: String?, deferred: Bool)? {
        guard let data = json.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(WireSwitchResult.self, from: data) else {
            return nil
        }
        return (parsed.transfer_tier, parsed.deferred ?? false)
    }

    public static func decodeSwitchTransferTier(fromJson json: String) -> String? {
        decodeSwitchResult(fromJson: json)?.transferTier
    }

    public static func parseProviderKind(from wire: String) -> FfiProviderKind? {
        switch wire.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "antigravity", "agy": return .antigravity
        case "codex", "openai": return .codex
        case "claude_code", "claude", "claude-code": return .claudeCode
        case "opencode", "open_code", "open-code": return .openCode
        case "gemini_cli", "gemini", "gemini-cli": return .geminiCli
        case "cursor_agent", "cursor", "cursor-agent": return .cursorAgent
        case "copilot", "github_copilot", "github-copilot": return .copilot
        case "goose": return .goose
        case "pi", "pi_coding_agent", "pi-coding-agent": return .pi
        case "kimi", "kimi_cli", "kimi-cli": return .kimi
        case "cline": return .cline
        case "mistral_vibe", "vibe", "vibe_acp", "vibe-acp", "mistral-vibe": return .mistralVibe
        case "augment": return .augment
        case "dsh", "deepseek", "deepseek-harness", "deepseek_harness": return .dsh
        case "acp": return .acp
        default: return nil
        }
    }

    public static func wireProviderSlug(for provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity: return "antigravity"
        case .codex: return "codex"
        case .claudeCode: return "claude_code"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini_cli"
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

    public static func displayProviderLabel(for rawProvider: String) -> String {
        switch rawProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "antigravity", "agy": return "Antigravity"
        case "codex", "openai": return "Codex"
        case "claude_code", "claude", "claude-code": return "Claude Code"
        case "opencode", "open_code", "open-code": return "OpenCode"
        case "gemini_cli", "gemini", "gemini-cli": return "Gemini CLI"
        case "cursor_agent", "cursor", "cursor-agent": return "Cursor"
        case "copilot", "github_copilot": return "Copilot"
        case "goose": return "Goose"
        case "pi": return "Pi"
        case "kimi", "kimi_cli": return "Kimi"
        case "cline": return "Cline"
        case "mistral_vibe", "vibe": return "Mistral Vibe"
        case "augment": return "Augment"
        case "dsh", "deepseek": return "DSH"
        case "acp": return "ACP"
        default:
            let clean = rawProvider.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "Provider" : clean.capitalized
        }
    }

    public static func convertQuotas(_ ffiQuotas: [FfiProviderQuota]) -> [OrbitQuotaSnapshotRecord] {
        ffiQuotas.map { q in
            OrbitQuotaSnapshotRecord(
                provider: wireProviderSlug(for: q.provider),
                accountSlotId: q.accountSlotId,
                accountLabel: q.accountLabel,
                windows: q.windows.map { w in
                    OrbitQuotaWindowRecord(
                        label: w.label,
                        usedPercent: Double(w.usedPercent),
                        unknown: w.unknown,
                        resetsAtMs: w.resetsAtRfc3339.flatMap { parseRfc3339Ms($0) }
                    )
                },
                creditsRemaining: q.creditsRemaining,
                error: q.error
            )
        }
    }

    /// Merges daemon-projected candidates with live ready non-exhausted slots for the provider,
    /// excluding the currently exhausted slot unless external re-login refreshed it.
    public static func resolveEffectiveCandidates(
        failover: OrbitStageFailoverState,
        allSlots: [OrbitAccountSlotRecord],
        quotas: [OrbitQuotaSnapshotRecord],
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        defaultLabel: String = "Default"
    ) -> [OrbitStageFailoverCandidate] {
        var result: [OrbitStageFailoverCandidate] = []
        var seen = Set<String>()

        for cand in failover.candidates {
            guard seen.insert(cand.slotId).inserted else { continue }
            result.append(cand)
        }

        let providerSlots = allSlots.filter {
            $0.provider.lowercased() == failover.provider.lowercased()
                && $0.authState != .unauthenticated
                && $0.authState != .authRequired
        }
        let sortedSlots = OrbitAccountsQuotaLogic.sortAccountSlots(providerSlots, quotas: quotas, nowMs: nowMs)
        for slot in sortedSlots {
            if slot.slotId == failover.currentSlotId && !failover.defaultCredentialChanged {
                continue
            }
            if OrbitAccountsQuotaLogic.isSlotExhausted(slot: slot, quotas: quotas, nowMs: nowMs) {
                continue
            }
            guard seen.insert(slot.slotId).inserted else { continue }
            let rem = OrbitAccountsQuotaLogic.getSlotRemainingPercent(slot: slot, quotas: quotas)
            result.append(
                OrbitStageFailoverCandidate(
                    slotId: slot.slotId,
                    label: OrbitAccountsQuotaLogic.formatAccountDisplayName(slot, defaultLabel: defaultLabel),
                    remainingPercent: rem.map(Double.init),
                    resetsAtRfc3339: nil
                )
            )
        }

        return result
    }

    /// Selects the best refreshed slot after a manual "Refresh login" probe.
    public static func resolveRefreshLoginTargetSlot(
        failover: OrbitStageFailoverState,
        allSlots: [OrbitAccountSlotRecord],
        quotas: [OrbitQuotaSnapshotRecord],
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String? {
        let candidates = resolveEffectiveCandidates(
            failover: failover,
            allSlots: allSlots,
            quotas: quotas,
            nowMs: nowMs
        )
        if let first = candidates.first {
            return first.slotId
        }
        let providerSlots = allSlots.filter {
            $0.provider.lowercased() == failover.provider.lowercased()
                && $0.authState == .ready
        }
        if let current = failover.currentSlotId,
           let matchedCurrent = providerSlots.first(where: { $0.slotId == current }),
           !OrbitAccountsQuotaLogic.isSlotExhausted(slot: matchedCurrent, quotas: quotas, nowMs: nowMs) {
            return matchedCurrent.slotId
        }
        return providerSlots.first?.slotId
    }

    public static func formatResetRemaining(
        rfc3339: String?,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String? {
        guard let rfc3339, let resetMs = parseRfc3339Ms(rfc3339) else { return nil }
        let deltaSec = max(0, Int((resetMs - nowMs) / 1000))
        if deltaSec < 60 {
            return OrbitL10n.tr("now")
        }
        let totalMins = (deltaSec + 59) / 60
        if totalMins < 60 {
            return OrbitL10n.fmt("%dm", totalMins)
        }
        let hours = totalMins / 60
        let remMins = totalMins % 60
        if hours < 24 {
            return remMins > 0 ? OrbitL10n.fmt("%dh %dm", hours, remMins) : OrbitL10n.fmt("%dh", hours)
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? OrbitL10n.fmt("%dd %dh", days, remHours) : OrbitL10n.fmt("%dd", days)
    }

    public static func headline(
        for failover: OrbitStageFailoverState,
        signedInSlotCount: Int,
        effectiveCandidates: [OrbitStageFailoverCandidate],
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String {
        let providerLabel = displayProviderLabel(for: failover.provider)
        let resetDuration = formatResetRemaining(rfc3339: failover.earliestResetAtRfc3339, nowMs: nowMs)
        let effectiveCount = max(1, signedInSlotCount)

        if failover.defaultCredentialChanged {
            let detected = failover.detectedDefaultAccount ?? effectiveCandidates.first?.label ?? providerLabel
            return OrbitL10n.fmt("Detected new %@ login (%@)", providerLabel, detected)
        }

        switch failover.status {
        case .idle:
            return ""
        case .burstBackoff:
            return failover.burstRetries > 0
                ? OrbitL10n.fmt("Rate limit burst — retrying (attempt %d)…", failover.burstRetries)
                : OrbitL10n.tr("Rate limit burst — backing off…")
        case .offerAvailable:
            if let resetDuration {
                return OrbitL10n.fmt("%@ quota reached (resets in %@) — spare account available", providerLabel, resetDuration)
            }
            return OrbitL10n.fmt("%@ quota reached — spare account available", providerLabel)
        case .switching:
            return OrbitL10n.fmt("Switching %@ account…", providerLabel)
        case .pausedPartialTurn:
            if let summary = failover.partialTurnSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
               !summary.isEmpty {
                return summary
            }
            return OrbitL10n.tr("Turn paused mid-response due to quota limit")
        case .deliveryUncertain:
            return OrbitL10n.tr("Prompt delivery uncertain after account switch — choose how to reconcile")
        case .allExhausted:
            if let resetDuration {
                return OrbitL10n.fmt("All %@ accounts reached quota (earliest reset in %@)", providerLabel, resetDuration)
            }
            if effectiveCount > 1 {
                return OrbitL10n.fmt("All %d %@ accounts reached quota", effectiveCount, providerLabel)
            }
            return OrbitL10n.fmt("%@ account reached quota", providerLabel)
        }
    }

    public static func subline(
        for failover: OrbitStageFailoverState,
        signedInSlotCount: Int,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String? {
        let providerLabel = displayProviderLabel(for: failover.provider)
        let resetDuration = formatResetRemaining(rfc3339: failover.earliestResetAtRfc3339, nowMs: nowMs)
        if failover.status == .allExhausted && resetDuration != nil {
            let effectiveCount = max(1, signedInSlotCount)
            if effectiveCount > 1 {
                return OrbitL10n.fmt("%d signed-in %@ accounts exhausted", effectiveCount, providerLabel)
            }
            return OrbitL10n.fmt("Signed-in %@ account exhausted", providerLabel)
        }
        if let detail = failover.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
           !detail.isEmpty,
           failover.status != .pausedPartialTurn,
           failover.status != .offerAvailable,
           failover.status != .allExhausted,
           !failover.defaultCredentialChanged {
            return detail
        }
        return nil
    }

    private static let dateParserLock = NSLock()

    private static let isoWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func parseRfc3339Ms(_ raw: String) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        dateParserLock.lock()
        defer { dateParserLock.unlock() }
        if let d = isoWithFraction.date(from: trimmed) ?? isoBasic.date(from: trimmed) {
            return Int64(d.timeIntervalSince1970 * 1000)
        }
        return nil
    }
}
