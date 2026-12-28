import Foundation
import SwiftUI

// MARK: - Single-Slot Composer Action & Delivery Behavior (H-22)

/// Single stationary circular right-hand action state in `OmniComposerView`,
/// matching HarmonyOS `resolveHarmonyComposerRightAction` and Desktop `resolveComposerActionMode` 1:1.
public enum OrbitComposerRightAction: Equatable, Sendable {
    case voiceStop
    case stop
    case sendBusy
    case sendIdle
    case voiceIdle

    public static func resolve(
        isVoiceRecording: Bool,
        isAgentBusy: Bool,
        canSend: Bool
    ) -> OrbitComposerRightAction {
        if isVoiceRecording {
            return .voiceStop
        }
        if isAgentBusy {
            return canSend ? .sendBusy : .stop
        }
        return canSend ? .sendIdle : .voiceIdle
    }
}

/// Active-turn prompt delivery behavior selected via short tap or 300ms long-press delivery menu.
/// Aligned across all four Orbit clients to `queue | steer` only (abort uses the explicit Stop action).
public enum OrbitComposerDeliveryBehavior: String, CaseIterable, Identifiable, Equatable, Sendable {
    case queue
    case steer

    public var id: String { rawValue }

    /// Normalizes persisted/synced string values; legacy `"interrupt"` gracefully degrades to `.queue`.
    public static func fromStorage(_ raw: String?) -> OrbitComposerDeliveryBehavior {
        guard let raw else { return .queue }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "steer"
            ? .steer
            : .queue
    }

    public var ffiBehavior: FfiActiveTurnBehavior {
        switch self {
        case .queue: return .queue
        case .steer: return .steer
        }
    }

    public var ffiSendBehavior: FfiActiveTurnSendBehavior {
        switch self {
        case .queue: return .queue
        case .steer: return .steer
        }
    }

    public static func fromFfi(_ ffi: FfiActiveTurnSendBehavior) -> OrbitComposerDeliveryBehavior {
        switch ffi {
        case .queue: return .queue
        case .steer: return .steer
        }
    }

    /// Forces `.queue` whenever the agent is blocked on a pending permission or clarifying question
    /// so follow-ups never bypass an approval gate.
    public static func resolveEffective(
        requested: OrbitComposerDeliveryBehavior,
        isAwaitingDecision: Bool
    ) -> OrbitComposerDeliveryBehavior {
        isAwaitingDecision ? .queue : requested
    }
}

// MARK: - Fast Mode Capability Gate (H-27)

/// Desktop & HarmonyOS parity gate for Fast Mode visibility:
/// unconditionally hides Fast Mode for Antigravity / Gemini and providers that do not expose it,
/// and requires explicit `supportsFastMode == true` from the resolved selection or catalog spec.
public enum OrbitComposerFastModePolicy {
    public static func providerAllowsFastMode(_ provider: FfiProviderKind) -> Bool {
        switch provider {
        case .claudeCode, .codex:
            return true
        case .antigravity, .openCode, .geminiCli, .cursorAgent, .copilot,
             .goose, .pi, .kimi, .cline, .mistralVibe, .augment, .dsh, .acp:
            return false
        }
    }

    public static func supportsFastMode(
        provider: FfiProviderKind,
        spec: FfiProviderModelSpec?,
        resolved: FfiResolvedModelSelection?
    ) -> Bool {
        guard providerAllowsFastMode(provider) else { return false }
        if let spec {
            return spec.supportsFastMode
        }
        if let resolved, resolved.provider == provider {
            return resolved.supportsFastMode
        }
        return false
    }
}

// MARK: - Local Scoped SQLite Draft Envelope (H-24)

/// Compact JSON envelope persisted to Rust SQLite via `get_composer_draft` / `set_composer_draft` / `delete_composer_draft`.
/// Scoped strictly by `${hostId}::${agentId}` (active sessions), `workspace::${hostId}::${workspaceId}`,
/// or `draft::${hostId}::${canonicalCwd}` (new session drafts) with 30-day TTL pruning on load and 64 KB UTF-8 text budget.
public struct OrbitPersistedSqliteDraftEnvelope: Codable, Equatable, Sendable {
    public static let currentVersion: Int = 1
    public static let debounceNanoseconds: UInt64 = 350_000_000
    public static let ttlMs: Int64 = 30 * 24 * 60 * 60 * 1000
    public static let maxTextBytes: Int = 64 * 1024

    public let version: Int
    public let text: String
    public let slashDirectiveRaw: String?
    public let updatedAtMs: Int64
    public let isFromRemote: Bool?

    public init(
        version: Int = Self.currentVersion,
        text: String,
        slashDirectiveRaw: String? = nil,
        updatedAtMs: Int64 = Self.currentTimestampMs(),
        isFromRemote: Bool? = nil
    ) {
        self.version = version
        self.text = Self.truncateUtf8(text, maxBytes: Self.maxTextBytes)
        let trimmedDir = slashDirectiveRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.slashDirectiveRaw = (trimmedDir?.isEmpty == false) ? trimmedDir : nil
        self.updatedAtMs = updatedAtMs
        self.isFromRemote = isFromRemote
    }

    public var isEmpty: Bool {
        text.isEmpty && slashDirectiveRaw == nil
    }

    public func isExpired(nowMs: Int64 = Self.currentTimestampMs()) -> Bool {
        guard updatedAtMs > 0 else { return true }
        return (nowMs - updatedAtMs) > Self.ttlMs
    }

    public static func currentTimestampMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    public static func scopeKey(
        hostId: String?,
        agentId: String?,
        draftWorkspaceId: String? = nil,
        draftCwd: String? = nil
    ) -> String? {
        let cleanHost = (hostId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return nil }
        let cleanAgent = (agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanAgent.isEmpty {
            return "\(cleanHost)::\(cleanAgent)"
        }
        if let wid = draftWorkspaceId?.trimmingCharacters(in: .whitespacesAndNewlines), !wid.isEmpty {
            return "workspace::\(cleanHost)::\(wid)"
        }
        let canonicalCwd = OrbitPathLogic.normalizePath(draftCwd ?? "")
        return "draft::\(cleanHost)::\(canonicalCwd)"
    }

    public static func truncateUtf8(_ string: String, maxBytes: Int) -> String {
        guard maxBytes > 0, !string.isEmpty else { return "" }
        let utf8 = string.utf8
        if utf8.count <= maxBytes {
            return string
        }
        var byteCount = 0
        var endIdx = string.startIndex
        while endIdx < string.endIndex {
            let nextIdx = string.index(after: endIdx)
            let charBytes = utf8.distance(from: endIdx, to: nextIdx)
            if byteCount + charBytes > maxBytes {
                break
            }
            byteCount += charBytes
            endIdx = nextIdx
        }
        return String(string[..<endIdx])
    }
}

// MARK: - Composer Parity Store Helpers (Wave 1 / WS-IOS-3)

extension OrbitIosStore {
    /// True when queued prompts for the active session may safely be flushed/steered immediately.
    /// Strictly disabled while awaiting permission/question or on daemons lacking `supportsSafeQueueFlush`.
    public var canSafelyFlushActiveQueuedPrompts: Bool {
        let host = selectedHostDetail?.host ?? activeHost
        return composerState.canSafelyFlushActiveQueuedPrompts(
            isAwaitingDecision: isActiveAgentAwaitingDecision,
            supportsServerQueue: host?.supportsServerQueue == true,
            supportsSafeQueueFlush: host?.supportsSafeQueueFlush ?? false
        )
    }

    /// Strict Desktop/HarmonyOS parity gate for Fast Mode visibility on the active composer model.
    public var currentComposerSupportsFastMode: Bool {
        OrbitComposerFastModePolicy.supportsFastMode(
            provider: selectedProvider,
            spec: activeModelSpec,
            resolved: cachedResolvedModelSelection
        )
    }

    /// Dispatches the active composer draft with explicit `queue` / `steer` behavior.
    /// - Idle / new session / Personal Agent: uses `submitComposer()`.
    /// - Awaiting permission/question or `.queue`: safely enqueues via `enqueueComposerPrompt()`.
    /// - Busy + `.steer`: composes through core and sends via `sendPromptWithBehavior(...)`
    ///   with immediate local SQLite draft clear and lossless rollback on RPC failure.
    public func submitComposerWithDeliveryBehavior(
        _ requested: OrbitComposerDeliveryBehavior,
        skipGoalReplaceConfirm: Bool = false
    ) {
        guard checkComposerAttachments(attachedContexts) else { return }
        guard let hid = selectedHostId else {
            presentSheetSafely(.qrPair)
            return
        }

        // New session draft or idle session -> standard submit flow.
        guard isActiveAgentTurnBusy,
              let aid = selectedAgentId,
              !aid.isEmpty else {
            submitComposer(skipGoalReplaceConfirm: skipGoalReplaceConfirm)
            return
        }

        let effectiveBehavior = composerState.effectiveDeliveryBehavior(
            isAwaitingDecision: isActiveAgentAwaitingDecision
        )
        let effectiveRequested = OrbitComposerDeliveryBehavior.resolveEffective(
            requested: requested,
            isAwaitingDecision: isActiveAgentAwaitingDecision
        )
        let resolvedBehavior = (requested == composerState.deliveryBehavior) ? effectiveBehavior : effectiveRequested

        if resolvedBehavior == .queue {
            enqueueComposerPrompt(skipGoalReplaceConfirm: skipGoalReplaceConfirm)
            return
        }

        // Active-turn `.steer` dispatch via Wave 0 `sendPromptWithBehavior`.
        let draftText = composerText
        let draftDirective = slashDirective
        if handleLocalGoalSlashCommandIfNeeded(
            rawText: draftText,
            explicitDirective: draftDirective,
            hostId: hid,
            agentId: aid,
            skipReplaceConfirmation: skipGoalReplaceConfirm,
            onConfirmReplace: { [weak self] in
                self?.submitComposerWithDeliveryBehavior(requested, skipGoalReplaceConfirm: true)
            }
        ) {
            return
        }
        let draftQuotes = quotedDiffSnippets
        let draftBaseContexts = attachedContexts
        let draftInlineMentions = registeredInlineMentions
        var mergedContexts = draftBaseContexts
        for reg in draftInlineMentions {
            guard OrbitComposerLogic.containsWholeToken(draftText, token: reg.token) else { continue }
            if !mergedContexts.contains(where: { $0.id == reg.item.id }) {
                mergedContexts.append(reg.item)
            }
        }
        guard checkComposerAttachments(mergedContexts) else { return }
        let hasText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !mergedContexts.isEmpty || !draftQuotes.isEmpty || draftDirective != nil
        guard hasText || hasAttachments else { return }

        guard let core else {
            showToast(OrbitL10n.tr("Orbit core is not ready"), isWarning: true)
            return
        }
        guard let requestScope = captureHostScope(hostId: hid) else { return }
        let selectionGeneration = stageSelectionGeneration

        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let supportsV2Snap = selectedHostDetail?.host.supportsCommandKernelV2 == true
        let managedSkillsSnap = selectedHostDetail?.managedSkills ?? []
        let activeModeSnap = activeAgent?.mode ?? selectedMode
        let fastModeSnap = activeAgent?.fastMode ?? fastModeEnabled
        let acpAgentIdSnap = activeAgent?.acpAgentId
        let gitStagedSnap = gitStagedMode
        let gitRawDiffSnap = activeScopedGitReview?.rawDiff
        let ffiInputs = Self.buildParityComposerInputs(
            contexts: mergedContexts,
            quotes: draftQuotes,
            gitStagedMode: gitStagedSnap,
            gitRawDiff: gitRawDiffSnap
        )

        // Clear draft immediately for responsive UI; retain full snapshot for lossless rollback on error.
        stageState.userPromptSubmittedVersion &+= 1
        if !composerText.isEmpty { composerText = "" }
        if slashDirective != nil { slashDirective = nil }
        if !attachedContexts.isEmpty { attachedContexts.removeAll() }
        if !registeredInlineMentions.isEmpty { registeredInlineMentions.removeAll() }
        if !quotedDiffSnippets.isEmpty { quotedDiffSnippets.removeAll() }
        composerState.clearSqliteDraftNow(store: self, hostId: hid, agentId: aid)
        hapticLight()

        let stableMessageId = "u_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"

        Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func isSameActiveSession() -> Bool {
                !Task.isCancelled
                    && self.core === core
                    && self.isScopeCurrent(requestScope)
                    && self.selectedHostId == hid
                    && self.selectedAgentId == aid
                    && self.stageSelectionGeneration == selectionGeneration
            }

            let resolvedAndComposed: (plan: FfiResolvedSlashPlan?, composed: FfiComposedPrompt) = await self.runOnCoreRpcQueue {
                let trimmedDraft = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
                let isSlash = draftDirective != nil || trimmedDraft.hasPrefix("/")
                if isSlash {
                    let slashRaw = draftDirective.map {
                        trimmedDraft.isEmpty ? "/\($0.rawValue)" : "/\($0.rawValue) \(draftText)"
                    } ?? draftText
                    let plan = core.resolveSlashInput(
                        req: FfiResolveSlashInputRequest(
                            hostId: hid,
                            cwd: cwdSnap,
                            agentId: aid,
                            acpAgentId: acpAgentIdSnap,
                            rawText: slashRaw,
                            contexts: ffiInputs.contexts,
                            quotes: ffiInputs.quotes,
                            pastes: ffiInputs.pastes,
                            platform: .ios,
                            isDraftSession: false,
                            isFromHuman: true,
                            provider: providerSnap,
                            activeMode: activeModeSnap,
                            fastModeEnabled: fastModeSnap,
                            supportsCommandKernelV2: supportsV2Snap,
                            managedSkills: managedSkillsSnap
                        )
                    )
                    if plan.kind == "send_prompt" {
                        let inferredDir: FfiSlashDirective? = draftDirective?.ffiValue ?? {
                            switch plan.leadingCommand {
                            case "/goal": return .goal
                            case "/plan": return .plan
                            case "/review": return .review
                            default: return nil
                            }
                        }()
                        let c = FfiComposedPrompt(
                            wirePrompt: plan.wirePrompt,
                            displayPrompt: plan.displayPrompt,
                            badges: plan.badges,
                            effectiveDirective: inferredDir,
                            isCompact: false,
                            isBtw: false,
                            btwQuestion: nil,
                            isFork: false,
                            forkWorktree: false,
                            forkBranch: nil,
                            forkPrompt: nil,
                            fastModeAction: nil,
                            isEmpty: plan.wirePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && plan.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && plan.badges.isEmpty
                                && plan.commandInvocation == nil
                        )
                        return (plan, c)
                    }
                    if plan.kind != "not_slash" {
                        return (
                            plan,
                            FfiComposedPrompt(
                                wirePrompt: "",
                                displayPrompt: "",
                                badges: [],
                                effectiveDirective: nil,
                                isCompact: false,
                                isBtw: false,
                                btwQuestion: nil,
                                isFork: false,
                                forkWorktree: false,
                                forkBranch: nil,
                                forkPrompt: nil,
                                fastModeAction: nil,
                                isEmpty: true
                            )
                        )
                    }
                }
                let fallback = core.composePrompt(
                    req: FfiComposePromptRequest(
                        provider: providerSnap,
                        rawText: draftText,
                        explicitDirective: draftDirective?.ffiValue,
                        hostId: hid,
                        cwd: cwdSnap,
                        contexts: ffiInputs.contexts,
                        quotes: ffiInputs.quotes,
                        pastes: ffiInputs.pastes
                    )
                )
                return (nil, fallback)
            }

            let resolvedPlan = resolvedAndComposed.plan
            let composed = resolvedAndComposed.composed

            guard self.core === core else { return }
            guard isSameActiveSession() else {
                // User switched away before prompt dispatch even started — restore into target scope so it isn't lost.
                self.restoreFailedBusyDraft(
                    hostId: hid,
                    agentId: aid,
                    text: draftText,
                    directive: draftDirective,
                    contexts: draftBaseContexts,
                    quotes: draftQuotes,
                    mentions: draftInlineMentions
                )
                return
            }
            if let plan = resolvedPlan, plan.kind != "send_prompt" && plan.kind != "not_slash" {
                self.dispatchPromptInputs(
                    hostId: hid,
                    agentId: aid,
                    rawInput: draftText,
                    explicitDirective: draftDirective,
                    contexts: mergedContexts,
                    quotes: draftQuotes,
                    replaceExistingGoal: skipGoalReplaceConfirm
                )
                return
            }
            guard !composed.isEmpty else { return }

            if composed.isBtw {
                let q = (composed.btwQuestion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                self.openSideQuestion(prefillAndSubmit: q.isEmpty ? nil : q)
                return
            }

            if !supportsV2Snap, composed.effectiveDirective == .plan, self.selectedMode != .plan {
                self.applySessionMode(.plan)
            }

            if composed.isCompact {
                let compactOutcome = await self.compactAgentContextScoped(hostId: hid, agentId: aid)
                guard self.core === core else { return }
                switch compactOutcome {
                case .success:
                    guard isSameActiveSession() else { return }
                    self.hapticSuccess()
                    self.showToast(OrbitL10n.tr("Compacting context…"))
                    self.reloadAgentStage(hostId: hid, agentId: aid)
                case .stale:
                    break
                case let .failure(msg):
                    self.restoreFailedBusyDraft(
                        hostId: hid,
                        agentId: aid,
                        text: draftText,
                        directive: draftDirective,
                        contexts: draftBaseContexts,
                        quotes: draftQuotes,
                        mentions: draftInlineMentions
                    )
                    if isSameActiveSession() {
                        self.hapticWarning()
                        self.showToast(msg, isWarning: true)
                    }
                }
                return
            }

            if composed.effectiveDirective == .goal && (skipGoalReplaceConfirm || !supportsV2Snap || resolvedPlan?.leadingCommand != "/goal") {
                let goalObjective = composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !goalObjective.isEmpty {
                    let goalReq = StartGoalRunRequest(
                        hostId: hid,
                        agentId: aid,
                        objective: goalObjective,
                        criteria: [],
                        verifyCommand: nil,
                        maxIterations: nil,
                        maxDurationSecs: nil,
                        replaceExisting: skipGoalReplaceConfirm,
                        dispatchInitialPrompt: false
                    )
                    if let record: FfiGoalRunRecord = try? await self.runOnCoreRpcQueue({
                        try core.startGoal(req: goalReq)
                    }) {
                        if self.core === core {
                            if self.selectedHostId == hid && self.isScopeCurrent(requestScope) {
                                self.upsertGoalRecord(record)
                            }
                            if self.hosts.contains(where: { $0.hostId == hid }) {
                                self.reloadHostDetail(hid)
                            }
                        }
                    }
                }
            }

            let forceQueue = (resolvedPlan?.forceQueueIfBusyNonPlan == true) && activeModeSnap != .plan
            let effectiveFfiBehavior: FfiActiveTurnBehavior = forceQueue ? .queue : resolvedBehavior.ffiBehavior

            let outcome = await self.sendPromptWithBehavior(
                hostId: hid,
                agentId: aid,
                prompt: composed.wirePrompt,
                displayPrompt: composed.displayPrompt.isEmpty ? nil : composed.displayPrompt,
                badges: composed.badges,
                behavior: effectiveFfiBehavior,
                messageId: stableMessageId,
                commandInvocation: supportsV2Snap ? resolvedPlan?.commandInvocation : nil
            )

            guard self.core === core else { return }
            switch outcome {
            case .success:
                guard isSameActiveSession() else { return }
                self.reloadAgentStage(hostId: hid, agentId: aid)
                self.showToast(OrbitL10n.tr("Steered active turn"))
            case .stale:
                break
            case let .failure(msg):
                self.restoreFailedBusyDraft(
                    hostId: hid,
                    agentId: aid,
                    text: draftText,
                    directive: draftDirective,
                    contexts: draftBaseContexts,
                    quotes: draftQuotes,
                    mentions: draftInlineMentions
                )
                if isSameActiveSession() {
                    self.hapticWarning()
                    self.showToast(msg, isWarning: true)
                }
            }
        }
    }

    /// Dispatches a queued prompt immediately while respecting `canSafelyFlushActiveQueuedPrompts`.
    public func steerOrSendQueuedPrompt(_ item: QueuedPromptItem) {
        guard canSafelyFlushActiveQueuedPrompts else {
            hapticWarning()
            return
        }
        guard let hid = selectedHostId, let aid = selectedAgentId else { return }
        let useServerQueue = activeHost?.supportsServerQueue == true
        if useServerQueue || !isActiveAgentTurnBusy {
            sendQueuedPromptNow(item)
            return
        }

        // Validate core & request scope BEFORE removing the local queued item so nothing is dropped.
        guard let core, let requestScope = captureHostScope(hostId: hid) else { return }
        let selectionGeneration = stageSelectionGeneration
        let queueKey = "\(hid)::\(aid)"
        let originalIndex = queuedPromptsByAgent[queueKey]?.firstIndex(where: { $0.id == item.id })

        // Local-only queue while foreground running: remove from local tray and steer via `sendPromptWithBehavior`.
        removeQueuedPrompt(item)
        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let ffiInputs = Self.buildParityComposerInputs(
            contexts: item.attachedContexts,
            quotes: item.quotedDiffSnippets,
            gitStagedMode: gitStagedMode,
            gitRawDiff: activeScopedGitReview?.rawDiff
        )
        let messageId = "u_q_\(item.id)"

        Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func isSameActiveSession() -> Bool {
                !Task.isCancelled
                    && self.core === core
                    && self.isScopeCurrent(requestScope)
                    && self.selectedHostId == hid
                    && self.selectedAgentId == aid
                    && self.stageSelectionGeneration == selectionGeneration
            }
            @MainActor func restoreQueuedItem() {
                guard self.core === core else { return }
                var queue = self.queuedPromptsByAgent[queueKey] ?? []
                guard !queue.contains(where: { $0.id == item.id }) else { return }
                if let originalIndex, originalIndex <= queue.count {
                    queue.insert(item, at: originalIndex)
                } else {
                    queue.append(item)
                }
                self.queuedPromptsByAgent[queueKey] = queue
            }

            let composed: FfiComposedPrompt = await self.runOnCoreRpcQueue {
                core.composePrompt(
                    req: FfiComposePromptRequest(
                        provider: providerSnap,
                        rawText: item.text,
                        explicitDirective: item.slashDirective?.ffiValue,
                        hostId: hid,
                        cwd: cwdSnap,
                        contexts: ffiInputs.contexts,
                        quotes: ffiInputs.quotes,
                        pastes: ffiInputs.pastes
                    )
                )
            }
            guard isSameActiveSession(), !composed.isEmpty else {
                restoreQueuedItem()
                return
            }

            if composed.effectiveDirective == .goal {
                let goalObjective = composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !goalObjective.isEmpty {
                    let goalReq = StartGoalRunRequest(
                        hostId: hid,
                        agentId: aid,
                        objective: goalObjective,
                        criteria: [],
                        verifyCommand: nil,
                        maxIterations: nil,
                        maxDurationSecs: nil,
                        replaceExisting: false,
                        dispatchInitialPrompt: false
                    )
                    if let record: FfiGoalRunRecord = try? await self.runOnCoreRpcQueue({
                        try core.startGoal(req: goalReq)
                    }) {
                        if self.core === core {
                            if self.selectedHostId == hid && self.isScopeCurrent(requestScope) {
                                self.upsertGoalRecord(record)
                            }
                            if self.hosts.contains(where: { $0.hostId == hid }) {
                                self.reloadHostDetail(hid)
                            }
                        }
                    }
                }
            }

            let outcome = await self.sendPromptWithBehavior(
                hostId: hid,
                agentId: aid,
                prompt: composed.wirePrompt,
                displayPrompt: composed.displayPrompt.isEmpty ? nil : composed.displayPrompt,
                badges: composed.badges.isEmpty ? item.badges : composed.badges,
                behavior: .steer,
                messageId: messageId
            )
            switch outcome {
            case .success:
                if isSameActiveSession() {
                    self.reloadAgentStage(hostId: hid, agentId: aid)
                }
            case .stale:
                restoreQueuedItem()
            case let .failure(msg):
                restoreQueuedItem()
                if isSameActiveSession() {
                    self.hapticWarning()
                    self.showToast(msg, isWarning: true)
                }
            }
        }
    }

    func restoreFailedBusyDraft(
        hostId: String,
        agentId: String,
        text: String,
        directive: OrbitSlashDirective?,
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet],
        mentions: [InlineMentionRegistration]
    ) {
        let scopeKey = "agent::\(hostId)::\(agentId)"
        if selectedHostId == hostId && selectedAgentId == agentId {
            if !text.isEmpty {
                if composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    composerText = text
                } else {
                    composerText = "\(text)\n\(composerText)"
                }
            }
            if slashDirective == nil, let directive {
                slashDirective = directive
            }
            for ctx in contexts where !attachedContexts.contains(where: { $0.id == ctx.id }) {
                attachedContexts.append(ctx)
            }
            for quote in quotes where !quotedDiffSnippets.contains(where: { $0.id == quote.id }) {
                quotedDiffSnippets.append(quote)
            }
            for mention in mentions where !registeredInlineMentions.contains(where: { $0.token == mention.token }) {
                registeredInlineMentions.append(mention)
            }
            saveCurrentComposerDraft()
            flushPersistedComposerDraftsNow()
            composerState.persistBackgroundDraftSnapshotToSqlite(
                store: self,
                hostId: hostId,
                agentId: agentId,
                text: composerText,
                directiveRaw: slashDirective?.rawValue
            )
            return
        }

        // User switched away from `(hostId, agentId)` while the send was in flight:
        // always write the failed draft back into `composerDraftsByScope` + SQLite so it is never permanently lost.
        var existing = composerDraftsByScope[scopeKey] ?? OrbitScopeComposerDraft(
            text: "",
            slashDirective: nil,
            attachedContexts: [],
            quotedDiffSnippets: [],
            registeredInlineMentions: [],
            isFromRemote: false
        )
        if !text.isEmpty {
            if existing.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.text = text
            } else {
                existing.text = "\(text)\n\(existing.text)"
            }
        }
        if existing.slashDirective == nil, let directive {
            existing.slashDirective = directive
        }
        for ctx in contexts where !existing.attachedContexts.contains(where: { $0.id == ctx.id }) {
            existing.attachedContexts.append(ctx)
        }
        for quote in quotes where !existing.quotedDiffSnippets.contains(where: { $0.id == quote.id }) {
            existing.quotedDiffSnippets.append(quote)
        }
        for mention in mentions where !existing.registeredInlineMentions.contains(where: { $0.token == mention.token }) {
            existing.registeredInlineMentions.append(mention)
        }
        existing.isFromRemote = false
        composerDraftsByScope[scopeKey] = existing
        flushPersistedComposerDraftsNow()
        composerState.persistBackgroundDraftSnapshotToSqlite(
            store: self,
            hostId: hostId,
            agentId: agentId,
            text: existing.text,
            directiveRaw: existing.slashDirective?.rawValue
        )
    }

    private static func buildParityComposerInputs(
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet],
        gitStagedMode: Bool,
        gitRawDiff: String?
    ) -> (
        contexts: [FfiComposerContextInput],
        quotes: [FfiComposerQuoteInput],
        pastes: [FfiComposerPasteInput]
    ) {
        var ffiContexts: [FfiComposerContextInput] = []
        var ffiPastes: [FfiComposerPasteInput] = []

        for ctx in contexts {
            switch ctx {
            case let .file(path):
                ffiContexts.append(.workspaceFile(path: path))
            case let .gitDiff(staged, label):
                let diffText: String? = (staged == gitStagedMode) ? gitRawDiff : nil
                ffiContexts.append(.gitDiff(staged: staged, label: label, diffText: diffText))
            case let .terminalOutput(label, content):
                ffiContexts.append(.terminalOutput(label: label, content: content))
            case let .assistantQuote(_, label, excerpt):
                ffiContexts.append(.assistantQuote(label: label, content: excerpt))
            case let .stagedImage(_, filename, remotePath, _, _, _):
                if let path = remotePath, !path.isEmpty {
                    ffiContexts.append(.image(path: path, filename: filename))
                }
            case let .stagedFile(_, filename, remotePath, _, _):
                if let path = remotePath, !path.isEmpty {
                    ffiContexts.append(.stagedFile(path: path, filename: filename))
                }
            case let .inlineFile(_, filename, content, _, _):
                ffiPastes.append(
                    FfiComposerPasteInput(
                        label: filename,
                        filename: filename,
                        content: content
                    )
                )
            }
        }

        let ffiQuotes = quotes.map { q in
            FfiComposerQuoteInput(
                path: q.path,
                lineNumber: q.lineNumber,
                code: q.content
            )
        }

        return (ffiContexts, ffiQuotes, ffiPastes)
    }
}
