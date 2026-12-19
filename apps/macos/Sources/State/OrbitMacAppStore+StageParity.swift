import AppKit
import Foundation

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
        candidates = try c.decodeIfPresent([OrbitStageFailoverCandidate].self, forKey: .candidates) ?? []
        earliestResetAtRfc3339 = try c.decodeIfPresent(String.self, forKey: .earliestResetAtRfc3339)
        partialTurnSummary = try c.decodeIfPresent(String.self, forKey: .partialTurnSummary)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        defaultCredentialChanged = try c.decodeIfPresent(Bool.self, forKey: .defaultCredentialChanged) ?? false
        detectedDefaultAccount = try c.decodeIfPresent(String.self, forKey: .detectedDefaultAccount)
        updatedAtRfc3339 = try c.decodeIfPresent(String.self, forKey: .updatedAtRfc3339)
    }
}

/// Decoded snapshot of `listAccountSlotsJson` for a host.
public struct OrbitAccountSlotsSnapshot: Equatable, Sendable {
    public let slots: [OrbitAccountSlotRecord]
    public let activeFailovers: [OrbitStageFailoverState]

    public init(
        slots: [OrbitAccountSlotRecord] = [],
        activeFailovers: [OrbitStageFailoverState] = []
    ) {
        self.slots = slots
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

    private struct WireAccountSlotsSnapshot: Decodable {
        let slots: [WireAccountSlot]?
        let active_failovers: [OrbitStageFailoverState]?
    }

    private struct WireSwitchResult: Decodable {
        let transfer_tier: String?
        let to_slot_id: String?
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
                isSystemDefault: raw.is_system_default ?? false,
                authState: state,
                cooldownUntilMs: cooldownMs
            )
        }
        return OrbitAccountSlotsSnapshot(
            slots: slots,
            activeFailovers: wire.active_failovers ?? []
        )
    }

    public static func decodeSwitchTransferTier(fromJson json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(WireSwitchResult.self, from: data) else {
            return nil
        }
        return parsed.transfer_tier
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

// MARK: - Stage Parity Store Actions (Batch Approvals, Editable Plans, Failover, Selective Rewind, Citations, Terminal Run)

extension OrbitMacAppStore {

    // MARK: 1. Safe Batch Permission Resolution

    public func resolvePermissionsBatchSafe(
        hostId: String,
        items: [FfiPermissionRequestId],
        decision: String
    ) async {
        guard !hostId.isEmpty, !items.isEmpty, let core = session?.core else { return }
        let cleanDecision = decision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "allow"
            : decision.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let result: ResolvePermissionsBatchResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.resolvePermissionsBatch(hostId: hostId, items: items, decision: cleanDecision)
            }
            guard session != nil else { return }

            let affectedAgentIds = Set(items.map(\.agentId))
            for aid in affectedAgentIds {
                let scope = OrbitSessionScopeKey(hostId: hostId, agentId: aid)
                if let stage = stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
            }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            await fleet.refreshSidebar(core: core)
            syncDerivedActiveState()

            let resolved = Int(result.resolvedCount)
            let skipped = Int(result.skippedCount)
            if resolved > 0 && skipped > 0 {
                showToast(
                    OrbitL10n.fmt("Approved %d safe request(s) · %d need manual review", resolved, skipped),
                    style: .info
                )
            } else if resolved > 0 {
                showToast(
                    OrbitL10n.fmt("Approved %d safe request(s)", resolved),
                    style: .success
                )
            } else if skipped > 0 {
                showToast(
                    OrbitL10n.fmt("%d request(s) require manual review", skipped),
                    style: .warning
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: 2. Plan Approval with Inline Markdown Edits & Revision Feedback

    @discardableResult
    public func resolvePlanApprovalWithEdits(
        hostId: String,
        agentId: String,
        requestId: String,
        decision: String,
        editedPlanMarkdown: String?,
        feedback: String?
    ) async -> Bool {
        guard !hostId.isEmpty, !agentId.isEmpty, !requestId.isEmpty, let core = session?.core else {
            return false
        }

        let norm = decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedFeedback: String? = {
            guard let f = feedback?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty else {
                return nil
            }
            return f
        }()
        let action: PlanApprovalAction = {
            switch norm {
            case "approve", "approve_and_build", "approve_with_edits", "allow", "allow_once", "allow_always", "accept":
                return .approveAndBuild
            case "request_changes", "revise", "changes", "reject_with_feedback":
                return .requestChanges
            case "dismiss", "reject", "deny", "decline", "cancel":
                return .dismiss
            default:
                return (trimmedFeedback != nil || editedPlanMarkdown != nil) ? .requestChanges : .dismiss
            }
        }()

        // Leave `targetMode` nil on `.approveAndBuild` so the daemon restores the session's
        // pre-plan mode (or account default) instead of downgrading Full Access sessions.
        let effectiveEditedMarkdown: String? = action == .dismiss ? nil : editedPlanMarkdown
        let effectiveFeedback: String? = action == .dismiss ? nil : trimmedFeedback

        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.resolvePlanApproval(
                    hostId: hostId,
                    agentId: agentId,
                    permissionRequestId: requestId,
                    action: action,
                    editedPlanMarkdown: effectiveEditedMarkdown,
                    feedback: effectiveFeedback,
                    targetMode: nil
                )
            }
            guard session != nil else { return true }
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            if let stage = stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            await fleet.refreshSidebar(core: core)
            syncDerivedActiveState()

            switch action {
            case .approveAndBuild:
                showToast(
                    effectiveEditedMarkdown != nil
                        ? OrbitL10n.tr("Approved plan with edits")
                        : OrbitL10n.tr("Approved plan"),
                    style: .success
                )
            case .requestChanges:
                showToast(OrbitL10n.tr("Sent plan revision feedback"), style: .info)
            case .dismiss:
                showToast(OrbitL10n.tr("Dismissed plan approval"), style: .info)
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    // MARK: 3. Multi-Account & Quota Failover Reconciliation

    public func reconcileFailover(
        hostId: String,
        agentId: String,
        targetSlotId: String?,
        action: String
    ) async {
        guard !hostId.isEmpty, !agentId.isEmpty, let core = session?.core else { return }

        let normAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedSlotId: String? = {
            guard let raw = targetSlotId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            return raw
        }()

        do {
            let toastMessage: String
            switch normAction {
            case "check_if_delivered", "keep_original", "keep":
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.reconcileConversationFailoverJson(
                        hostId: hostId,
                        agentId: agentId,
                        action: "check_if_delivered"
                    )
                }
                toastMessage = OrbitL10n.tr("Checked delivery status on original account")

            case "manual_resend", "resend":
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.reconcileConversationFailoverJson(
                        hostId: hostId,
                        agentId: agentId,
                        action: "manual_resend"
                    )
                }
                toastMessage = OrbitL10n.tr("Resent pending turn")

            case "cancel_pending", "dismiss", "cancel":
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.reconcileConversationFailoverJson(
                        hostId: hostId,
                        agentId: agentId,
                        action: "cancel_pending"
                    )
                }
                toastMessage = OrbitL10n.tr("Dismissed pending failover")

            case "switch", "switch_and_resume", "continue_on_new_slot", "apply_new_login":
                let resumePartial = normAction == "switch_and_resume"
                    || normAction == "continue_on_new_slot"
                    || normAction == "apply_new_login"
                let responseJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.switchConversationAccountJson(
                        hostId: hostId,
                        agentId: agentId,
                        targetSlotId: cleanedSlotId,
                        resumePartialTurn: resumePartial
                    )
                }
                let tier = OrbitStageFailoverLogic.decodeSwitchTransferTier(fromJson: responseJson)
                if tier == "tier2_credential_reload" {
                    toastMessage = OrbitL10n.tr("Reloaded provider credentials")
                } else {
                    toastMessage = OrbitL10n.tr("Switched conversation account")
                }

            default:
                if cleanedSlotId != nil {
                    let responseJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try core.switchConversationAccountJson(
                            hostId: hostId,
                            agentId: agentId,
                            targetSlotId: cleanedSlotId,
                            resumePartialTurn: true
                        )
                    }
                    let tier = OrbitStageFailoverLogic.decodeSwitchTransferTier(fromJson: responseJson)
                    toastMessage = tier == "tier2_credential_reload"
                        ? OrbitL10n.tr("Reloaded provider credentials")
                        : OrbitL10n.tr("Switched conversation account")
                } else {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try core.reconcileConversationFailoverJson(
                            hostId: hostId,
                            agentId: agentId,
                            action: normAction
                        )
                    }
                    toastMessage = OrbitL10n.tr("Updated failover state")
                }
            }

            guard session != nil else { return }
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            if let stage = stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            await fleet.refreshSidebar(core: core)
            syncDerivedActiveState()
            showToast(toastMessage, style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func fetchAccountSlotsSnapshot(hostId: String) async -> OrbitAccountSlotsSnapshot? {
        guard !hostId.isEmpty, let core = session?.core else { return nil }
        return await OrbitCoreExecutor.shared.run(lane: .utility) {
            guard let json = try? core.listAccountSlotsJson(hostId: hostId) else {
                return nil
            }
            return OrbitStageFailoverLogic.decodeSnapshot(fromJson: json)
        }
    }

    public func refreshQuotasAndAccountSlotsSnapshot(hostId: String) async -> OrbitAccountSlotsSnapshot? {
        guard !hostId.isEmpty, let core = session?.core else { return nil }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.refreshQuotas(hostId: hostId)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
        return await fetchAccountSlotsSnapshot(hostId: hostId)
    }

    // MARK: 4. Selective Interactive Rewind

    public func previewRewindSession(
        hostId: String,
        agentId: String,
        toSeq: UInt64
    ) async throws -> FfiRewindPreview {
        guard let core = session?.core else {
            throw NSError(
                domain: "OrbitStageRewind",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: OrbitL10n.tr("Orbit Core is not ready yet")]
            )
        }
        return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try core.previewRewindAgent(hostId: hostId, agentId: agentId, toSeq: toSeq)
        }
    }

    public func rewindSessionWithPaths(
        hostId: String,
        agentId: String,
        toBeforeSeq: UInt64,
        restoreFiles: Bool,
        restorePaths: [String]?
    ) async -> Bool {
        guard !hostId.isEmpty, !agentId.isEmpty, let core = session?.core else { return false }
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        let effectivePaths: [String]? = {
            guard restoreFiles, let restorePaths, !restorePaths.isEmpty else { return nil }
            return restorePaths
        }()

        do {
            let result: FfiRewindAgentResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.rewindAgentRequest(
                    req: FfiRewindAgentRequest(
                        hostId: hostId,
                        agentId: agentId,
                        toBeforeSeq: toBeforeSeq,
                        restoreFiles: restoreFiles,
                        restorePaths: effectivePaths
                    )
                )
            }
            guard session != nil else { return true }

            if activeScope == scope,
               let restoredPrompt = result.restoredPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
               !restoredPrompt.isEmpty,
               composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                composer.text = restoredPrompt
                composer.schedulePersist(core: core)
                publishLiveComposerDraft(immediate: true)
            }

            let scopeKey = "\(hostId)::\(agentId)"
            if let stageStore = stagePool.existingStore(for: scope) {
                await stageStore.refreshDelta(core: core, forceFull: true)
                if stageStore.turns.isEmpty {
                    ui.rewoundToZeroScopes.insert(scopeKey)
                } else {
                    ui.rewoundToZeroScopes.remove(scopeKey)
                }
            }

            await fleet.refreshHostDetail(hostId: hostId, core: core)
            await fleet.refreshSidebar(core: core)
            syncDerivedActiveState()

            if let notice = result.notice?.trimmingCharacters(in: .whitespacesAndNewlines), !notice.isEmpty {
                showToast(notice, style: .info)
            } else if result.restoredFiles > 0 {
                showToast(
                    OrbitL10n.fmt("Rewound turn and restored %d file(s)", Int(result.restoredFiles)),
                    style: .success
                )
            } else {
                showToast(OrbitL10n.tr("Rewound conversation"), style: .success)
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    // MARK: 5. Live Stall Recovery (`interrupt_agent_and_continue`)

    public func interruptAgentAndContinue(
        hostId: String,
        agentId: String,
        followUpPrompt: String?
    ) async {
        guard !hostId.isEmpty, !agentId.isEmpty, let core = session?.core else { return }
        let cleanFollowUp = followUpPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            if cleanFollowUp.isEmpty {
                await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                    core.interruptAgentAndContinue(hostId: hostId, agentId: agentId)
                }
            } else {
                await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                    core.interruptAgent(hostId: hostId, agentId: agentId)
                }
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.sendPromptWithBehavior(
                        req: FfiSendPromptWithBehaviorRequest(
                            hostId: hostId,
                            agentId: agentId,
                            prompt: cleanFollowUp,
                            displayPrompt: cleanFollowUp,
                            badges: [],
                            behavior: .steer,
                            messageId: UUID().uuidString
                        )
                    )
                }
            }
            guard session != nil else { return }
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            if let stage = stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Interrupted turn and resumed"), style: .info)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: 6 & 7. Media Timestamp & PDF Page Citations into Composer

    public func citeMediaTimestampInComposer(path: String, timestampSeconds: Double) {
        let clampedSeconds = timestampSeconds.isFinite ? max(0, Int(timestampSeconds.rounded(.down))) : 0
        let formattedTime = Self.formatMediaCitationTimestamp(totalSeconds: clampedSeconds)
        let displayPath = Self.formatCitationDisplayPath(path, cwd: activeCwd)
        let token = "`\(displayPath) @ \(formattedTime)`"
        appendCitationTokenToComposer(token)
        showToast(OrbitL10n.fmt("Cited %@ in composer", formattedTime), style: .info)
    }

    public func citePdfPageInComposer(path: String, pageNumber: Int) {
        let safePage = max(1, pageNumber)
        let displayPath = Self.formatCitationDisplayPath(path, cwd: activeCwd)
        let token = "`\(displayPath) (p. \(safePage))`"
        appendCitationTokenToComposer(token)
        showToast(OrbitL10n.fmt("Cited page %d in composer", safePage), style: .info)
    }

    private func appendCitationTokenToComposer(_ token: String) {
        let existing = composer.text
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            composer.text = "\(token) "
        } else if existing.last?.isWhitespace == true {
            composer.text = "\(existing)\(token) "
        } else {
            composer.text = "\(existing) \(token) "
        }
        scheduleComposerDraftPersist()
    }

    private static func formatMediaCitationTimestamp(totalSeconds: Int) -> String {
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private static func formatCitationDisplayPath(_ rawPath: String, cwd: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "media" }
        let stripped = OrbitMacStageLogic.stripWorkspacePrefix(trimmed, cwd: cwd)
        if !stripped.isEmpty {
            return stripped
        }
        let base = OrbitPathLogic.basename(trimmed)
        return base.isEmpty ? trimmed : base
    }

    // MARK: 8. Run / Paste Code Block in Integrated Terminal

    public func runCodeBlockInTerminal(code: String, execute: Bool) {
        let normalized = code
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .newlines)
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        guard let core = session?.core,
              let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }

        let desktop = session?.desktop
        let cwd = activeCwd

        // Open Terminal tab in Right Side Panel whenever an active or draft Inspector scope exists.
        if activeInspectorScope != nil {
            openInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"))
        }

        let hostDetail = fleet.hostDetailsById[hostId]
        let existingTerminals = hostDetail?.terminals ?? []
        let existingIds = Set(existingTerminals.map(\.terminalId))
        let rawCandidateId = ui.activeTerminalIdByHost[hostId]
            ?? activeTerminalId
            ?? hostDetail?.activeTerminalId
            ?? existingTerminals.first?.terminalId
        let validExistingTerminalId: String? = {
            guard let id = rawCandidateId, !id.isEmpty, !id.hasPrefix("slot-") else {
                return existingTerminals.first?.terminalId
            }
            if existingIds.isEmpty || existingIds.contains(id) {
                return id
            }
            return existingTerminals.first?.terminalId
        }()
        let preferredSlot: UInt8 = {
            if let raw = rawCandidateId,
               raw.hasPrefix("slot-"),
               let parsed = UInt8(raw.dropFirst(5)),
               parsed > 0 {
                return parsed
            }
            if let s = hostDetail?.activeTerminalSlot, s > 0 {
                return s
            }
            return 1
        }()
        let needsStart = validExistingTerminalId == nil && existingTerminals.isEmpty
        if needsStart {
            let placeholderId = "slot-\(preferredSlot)"
            workbench.recordPendingTerminalStart(
                hostId: hostId,
                slot: preferredSlot,
                beforeIds: existingIds,
                cwd: cwd
            )
            ui.activeTerminalIdByHost[hostId] = placeholderId
            activeTerminalId = placeholderId
            var tabs = ui.terminalTabsByHost[hostId] ?? []
            if !tabs.contains(where: { $0.slot == preferredSlot || $0.terminalId == placeholderId }) {
                let baseName = OrbitPathLogic.basename(cwd)
                let label = (baseName.isEmpty || cwd == "~") ? "zsh" : baseName
                tabs.append(
                    OrbitMacTerminalTabItem(
                        hostId: hostId,
                        terminalId: placeholderId,
                        slot: preferredSlot,
                        title: label,
                        cwd: cwd
                    )
                )
                ui.terminalTabsByHost[hostId] = tabs
            }
        }

        let payloadString = execute ? "\(normalized)\n" : normalized
        let payloadBytes = Data(payloadString.utf8)

        Task { @MainActor [weak self] in
            do {
                var resolvedTerminalId = validExistingTerminalId
                if needsStart {
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.startTerminalSlot(hostId: hostId, cwd: cwd, cols: 110, rows: 32, slot: preferredSlot)
                    }
                    // Bounded readiness poll (every 60ms up to 3.0s) until the daemon binds a real `terminalId`.
                    for _ in 0..<50 {
                        guard let self, !Task.isCancelled, self.session != nil else { return }
                        if let currentActive = self.ui.activeTerminalIdByHost[hostId],
                           !currentActive.isEmpty,
                           !currentActive.hasPrefix("slot-") {
                            resolvedTerminalId = currentActive
                            break
                        }
                        if let tabMatch = self.ui.terminalTabsByHost[hostId]?.first(where: {
                            $0.slot == preferredSlot && !$0.terminalId.isEmpty && !$0.terminalId.hasPrefix("slot-")
                        }) {
                            resolvedTerminalId = tabMatch.terminalId
                            break
                        }

                        let polled: (detail: FfiHostDetail?, matchedId: String?) =
                            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                                guard let detail = core.hostDetail(hostId: hostId) else {
                                    return (nil, nil)
                                }
                                if detail.activeTerminalSlot == preferredSlot,
                                   let activeId = detail.activeTerminalId,
                                   !activeId.isEmpty,
                                   !activeId.hasPrefix("slot-") {
                                    return (detail, activeId)
                                }
                                if let newlySpawned = detail.terminals.first(where: { !existingIds.contains($0.terminalId) }) {
                                    return (detail, newlySpawned.terminalId)
                                }
                                if let desktop {
                                    for term in detail.terminals {
                                        if (try? desktop.ensureTerminalSlot(hostId: hostId, terminalId: term.terminalId)) == preferredSlot {
                                            return (detail, term.terminalId)
                                        }
                                    }
                                }
                                return (detail, detail.terminals.first?.terminalId)
                            }
                        guard !Task.isCancelled, self.session != nil else { return }
                        if let detail = polled.detail {
                            self.fleet.applyHostDetail(detail, forHostId: hostId)
                            await self.reconcileTerminalPlaceholders(forHostId: hostId)
                        }
                        if let matchedId = polled.matchedId, !matchedId.isEmpty, !matchedId.hasPrefix("slot-") {
                            resolvedTerminalId = matchedId
                            break
                        }
                        do {
                            try await Task.sleep(nanoseconds: 60_000_000)
                        } catch {
                            return
                        }
                    }
                }

                guard let self, self.session != nil else { return }
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    if let desktop {
                        if let termId = resolvedTerminalId, !termId.isEmpty, !termId.hasPrefix("slot-") {
                            try desktop.writeTerminalInputByIdBytes(
                                hostId: hostId,
                                terminalId: termId,
                                bytes: payloadBytes
                            )
                        } else {
                            try desktop.writeTerminalInputBytes(
                                hostId: hostId,
                                slot: preferredSlot,
                                bytes: payloadBytes
                            )
                        }
                    } else {
                        core.sendTerminalBytes(hostId: hostId, slot: preferredSlot, bytes: payloadBytes)
                    }
                }
                self.showToast(
                    execute
                        ? OrbitL10n.tr("Running command in terminal")
                        : OrbitL10n.tr("Pasted snippet to terminal"),
                    style: .info
                )
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    // MARK: Scoped Decision Helpers (Multi-Host & Escalated Child Subagents)

    public func resolvePermissionForScope(
        hostId: String,
        agentId: String,
        requestId: String,
        decision: String
    ) async -> Bool {
        guard !hostId.isEmpty, !agentId.isEmpty, !requestId.isEmpty, let core = session?.core else {
            return false
        }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.resolvePermission(
                hostId: hostId,
                agentId: agentId,
                permissionRequestId: requestId,
                decision: decision
            )
        }
        guard session != nil else { return true }
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        if let stage = stagePool.existingStore(for: scope) {
            await stage.refreshDelta(core: core)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
        await fleet.refreshSidebar(core: core)
        syncDerivedActiveState()
        return true
    }

    public func answerPendingQuestionForScope(
        hostId: String,
        agentId: String,
        requestId: String,
        answers: [[String]]
    ) async -> Bool {
        guard !hostId.isEmpty, !agentId.isEmpty, !requestId.isEmpty, let core = session?.core else {
            return false
        }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.answerQuestion(
                hostId: hostId,
                agentId: agentId,
                questionRequestId: requestId,
                answers: answers
            )
        }
        guard session != nil else { return true }
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        if let stage = stagePool.existingStore(for: scope) {
            await stage.refreshDelta(core: core)
        }
        await fleet.refreshSidebar(core: core)
        syncDerivedActiveState()
        return true
    }

    public func fetchPendingPermissionsForSubagent(
        hostId: String,
        agentId: String
    ) async -> [FfiTimelineItem] {
        guard !hostId.isEmpty, !agentId.isEmpty, let core = session?.core else { return [] }
        let delta: FfiAgentStageDelta = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.agentStageDeltaRequest(
                req: FfiAgentStageDeltaRequest(
                    hostId: hostId,
                    agentId: agentId,
                    sinceRevision: 0,
                    sinceAuxRevision: nil,
                    turnLimit: 1,
                    sinceWindowStartTurnIndex: nil
                )
            )
        }
        return delta.pendingPermissions
    }
}
