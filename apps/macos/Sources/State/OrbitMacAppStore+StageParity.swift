import AppKit
import Foundation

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
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
                toastMessage = tier == "tier2_credential_reload"
                    ? OrbitL10n.tr("Reloaded provider credentials")
                    : OrbitL10n.tr("Switched conversation account")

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
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
            guard let snap = try? core.listAccountSlots(hostId: hostId) else {
                return nil
            }
            return OrbitStageFailoverLogic.fromFfi(snap)
        }
    }

    public func refreshQuotasAndAccountSlotsSnapshot(hostId: String) async -> OrbitAccountSlotsSnapshot? {
        guard !hostId.isEmpty, let core = session?.core else { return nil }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.refreshQuotas(hostId: hostId)
        }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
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
            let stageStore = stagePool.existingStore(for: scope)
            // Dismiss the rewind sheet immediately once the daemon commits; reconcile Stage,
            // host detail, and sidebar CONCURRENTLY in the background instead of serializing
            // 3 extra blocking RPCs before closing the modal.
            Task { @MainActor [weak self, weak stageStore] in
                guard let self else { return }
                await withTaskGroup(of: Void.self) { group in
                    if let stageStore {
                        group.addTask { @MainActor in
                            await stageStore.refreshDelta(core: core, forceFull: true)
                        }
                    }
                    group.addTask { @MainActor in
                        await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
                    }
                    group.addTask { @MainActor in
                        await self.fleet.refreshSidebar(core: core)
                    }
                }
                guard self.session != nil else { return }
                if let stageStore {
                    if stageStore.turns.isEmpty {
                        self.ui.rewoundToZeroScopes.insert(scopeKey)
                    } else {
                        self.ui.rewoundToZeroScopes.remove(scopeKey)
                    }
                }
                self.syncDerivedActiveState()
            }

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
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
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

    /// Hard-recycles a session's underlying CLI shim runtime (e.g. Hermes ACP after a hang or
    /// stale process state) while preserving conversation history and restoring `Idle` readiness.
    public func restartAgentRuntime(hostId: String, agentId: String) async {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanAgent.isEmpty, !cleanAgent.hasPrefix("opt_"),
              let core = session?.core else {
            return
        }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.restartAgentRuntime(hostId: cleanHost, agentId: cleanAgent)
            }
            guard session != nil else { return }
            let scope = OrbitSessionScopeKey(hostId: cleanHost, agentId: cleanAgent)
            await refreshAndReconcileHostDetail(hostId: cleanHost, core: core)
            if let stage = stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            syncDerivedActiveState()
            showToast(
                OrbitL10n.tr("Session runtime restarted — ready for your next message"),
                style: .success
            )
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: 6 & 7. Rich Media Timestamp & PDF Page Citations into Composer

    public func citeMediaTimestampInComposer(path: String, timestampSeconds: Double) {
        let clampedSeconds = timestampSeconds.isFinite ? max(0, Int(timestampSeconds.rounded(.down))) : 0
        let formattedTime = Self.formatMediaCitationTimestamp(totalSeconds: clampedSeconds)
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayPath = Self.formatCitationDisplayPath(cleanPath, cwd: activeCwd)
        let token = "`\(displayPath) @ \(formattedTime)`"
        appendCitationTokenToComposer(token)

        if !cleanPath.isEmpty {
            let alreadyAttached = activeRichAttachments.contains { item in
                if case let .mediaTimestamp(existingPath, existingTs) = item.kind {
                    return existingPath == cleanPath && existingTs == formattedTime
                }
                return false
            }
            if !alreadyAttached {
                let base = OrbitPathLogic.basename(cleanPath)
                let chipLabel = "\((base.isEmpty ? displayPath : base)) @ \(formattedTime)"
                addRichAttachment(
                    OrbitMacRichAttachment(
                        kind: .mediaTimestamp(path: cleanPath, timestamp: formattedTime),
                        displayName: chipLabel,
                        referencePath: cleanPath,
                        subtitle: formattedTime,
                        isUploading: false
                    )
                )
            }
        }
        showToast(OrbitL10n.fmt("Cited %@ in composer", formattedTime), style: .info)
    }

    public func citePdfPageInComposer(path: String, pageNumber: Int) {
        let safePage = max(1, pageNumber)
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayPath = Self.formatCitationDisplayPath(cleanPath, cwd: activeCwd)
        let token = "`\(displayPath) (p. \(safePage))`"
        appendCitationTokenToComposer(token)

        if !cleanPath.isEmpty {
            let alreadyAttached = activeRichAttachments.contains { item in
                if case let .pdfCitation(existingPath, existingPage) = item.kind {
                    return existingPath == cleanPath && existingPage == safePage
                }
                return false
            }
            if !alreadyAttached {
                let base = OrbitPathLogic.basename(cleanPath)
                let chipLabel = "\((base.isEmpty ? displayPath : base)) (p. \(safePage))"
                addRichAttachment(
                    OrbitMacRichAttachment(
                        kind: .pdfCitation(path: cleanPath, page: safePage),
                        displayName: chipLabel,
                        referencePath: cleanPath,
                        subtitle: "p. \(safePage)",
                        isUploading: false
                    )
                )
            }
        }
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

    // MARK: 8. Fail-Closed Run / Paste Code Block in Integrated Terminal (`P2-STATE-01`)

    public func runCodeBlockInTerminal(
        code: String,
        execute: Bool,
        hostId: String? = nil,
        cwd: String? = nil
    ) {
        let normalized = code
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .newlines)
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        guard let core = session?.core,
              let targetHostId = Self.nonEmptyTrimmed(hostId)
                  ?? resolvedWorkbenchHostId()
                  ?? fleet.selectedHostId
                  ?? fleet.hosts.first?.hostId else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }

        let desktop = session?.desktop
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd

        if activeInspectorScope != nil {
            openInspectorTab(
                .terminal,
                title: OrbitL10n.tr("Terminal"),
                explicitHostId: targetHostId,
                explicitCwd: targetCwd
            )
        }

        let hostDetail = fleet.hostDetailsById[targetHostId]
        let existingTerminals = hostDetail?.terminals ?? []
        let existingIds = Set(existingTerminals.map(\.terminalId))
        let existingTabs = ui.terminalTabsByHost[targetHostId] ?? []

        // Strictly verify that any reused terminal exists on `targetHostId` AND matches `targetCwd`.
        // NEVER fall back to `existingTerminals.first?.terminalId` across mismatched CWDs!
        let candidateIds: [String] = {
            var list: [String] = []
            if let hostActive = ui.activeTerminalIdByHost[targetHostId] { list.append(hostActive) }
            if targetHostId == fleet.selectedHostId, let globalActive = activeTerminalId { list.append(globalActive) }
            if let detailActive = hostDetail?.activeTerminalId { list.append(detailActive) }
            for tab in existingTabs where Self.terminalCwdMatches(tab.cwd, expected: targetCwd) {
                list.append(tab.terminalId)
            }
            for term in existingTerminals where Self.terminalCwdMatches(term.cwd, expected: targetCwd) {
                list.append(term.terminalId)
            }
            return list
        }()

        let validExistingTerminalId: String? = {
            for id in candidateIds where !id.isEmpty && !id.hasPrefix("slot-") {
                guard let summary = existingTerminals.first(where: { $0.terminalId == id }) else {
                    continue
                }
                let tabCwd = existingTabs.first(where: { $0.terminalId == id })?.cwd ?? ""
                let effectiveTermCwd = !summary.cwd.isEmpty ? summary.cwd : tabCwd
                if Self.terminalCwdMatches(effectiveTermCwd, expected: targetCwd) {
                    return summary.terminalId
                }
            }
            return nil
        }()

        if let existingId = validExistingTerminalId {
            ui.activeTerminalIdByHost[targetHostId] = existingId
            if targetHostId == fleet.selectedHostId {
                activeTerminalId = existingId
            }
        }

        let preferredSlot: UInt8 = {
            if let pendingTab = existingTabs.first(where: {
                $0.terminalId.hasPrefix("slot-") && Self.terminalCwdMatches($0.cwd, expected: targetCwd)
            }), pendingTab.slot > 0 {
                return pendingTab.slot
            }
            var occupied = Set(existingTabs.map(\.slot).filter { $0 > 0 })
            if !existingTerminals.isEmpty, let detailSlot = hostDetail?.activeTerminalSlot, detailSlot > 0 {
                occupied.insert(detailSlot)
            }
            for candidate in UInt8(1)...UInt8(250) where !occupied.contains(candidate) {
                return candidate
            }
            return 1
        }()

        let needsStart = (validExistingTerminalId == nil)
        if needsStart {
            let placeholderId = "slot-\(preferredSlot)"
            workbench.recordPendingTerminalStart(
                hostId: targetHostId,
                slot: preferredSlot,
                beforeIds: existingIds,
                cwd: targetCwd
            )
            ui.activeTerminalIdByHost[targetHostId] = placeholderId
            if targetHostId == fleet.selectedHostId {
                activeTerminalId = placeholderId
            }
            var tabs = existingTabs
            if !tabs.contains(where: { $0.slot == preferredSlot || $0.terminalId == placeholderId }) {
                let baseName = OrbitPathLogic.basename(targetCwd)
                let label = (baseName.isEmpty || targetCwd == "~") ? "zsh" : baseName
                tabs.append(
                    OrbitMacTerminalTabItem(
                        hostId: targetHostId,
                        terminalId: placeholderId,
                        slot: preferredSlot,
                        title: label,
                        cwd: targetCwd
                    )
                )
                ui.terminalTabsByHost[targetHostId] = tabs
            }
        }

        let payloadString = execute ? "\(normalized)\n" : normalized
        let payloadBytes = Data(payloadString.utf8)

        Task { @MainActor [weak self] in
            do {
                var resolvedTerminalId = validExistingTerminalId
                if needsStart {
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.startTerminalSlot(
                            hostId: targetHostId,
                            cwd: targetCwd,
                            cols: 110,
                            rows: 32,
                            slot: preferredSlot
                        )
                    }
                    // Bounded readiness poll (every 60ms up to 3.0s) until a real `terminalId` bound to
                    // `(targetHostId, preferredSlot/targetCwd)` settles. Never fall back to unrelated CWDs!
                    for _ in 0..<50 {
                        guard let self, !Task.isCancelled, self.session != nil else { return }
                        if let tabMatch = self.ui.terminalTabsByHost[targetHostId]?.first(where: {
                            $0.slot == preferredSlot
                                && !$0.terminalId.isEmpty
                                && !$0.terminalId.hasPrefix("slot-")
                                && Self.terminalCwdMatches($0.cwd, expected: targetCwd)
                        }) {
                            resolvedTerminalId = tabMatch.terminalId
                            break
                        }

                        let polled: (detail: FfiHostDetail?, matchedId: String?) =
                            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                                guard let detail = core.hostDetail(hostId: targetHostId) else {
                                    return (nil, nil)
                                }
                                let newlySpawned = detail.terminals.filter {
                                    !existingIds.contains($0.terminalId)
                                        && !$0.terminalId.isEmpty
                                        && !$0.terminalId.hasPrefix("slot-")
                                }
                                if let exactNew = newlySpawned.first(where: {
                                    $0.cwd.isEmpty || Self.terminalCwdMatches($0.cwd, expected: targetCwd)
                                }) {
                                    return (detail, exactNew.terminalId)
                                }
                                if detail.activeTerminalSlot == preferredSlot,
                                   let activeId = detail.activeTerminalId,
                                   !activeId.isEmpty,
                                   !activeId.hasPrefix("slot-"),
                                   let summary = detail.terminals.first(where: { $0.terminalId == activeId }),
                                   (!existingIds.contains(activeId)
                                       || Self.terminalCwdMatches(summary.cwd, expected: targetCwd)) {
                                    return (detail, activeId)
                                }
                                if let desktop {
                                    for term in detail.terminals where !term.terminalId.isEmpty && !term.terminalId.hasPrefix("slot-") {
                                        if (try? desktop.ensureTerminalSlot(hostId: targetHostId, terminalId: term.terminalId)) == preferredSlot,
                                           (!existingIds.contains(term.terminalId)
                                               || Self.terminalCwdMatches(term.cwd, expected: targetCwd)) {
                                            return (detail, term.terminalId)
                                        }
                                    }
                                }
                                return (detail, nil)
                            }
                        guard !Task.isCancelled, self.session != nil else { return }
                        if let detail = polled.detail {
                            self.fleet.applyHostDetail(detail, forHostId: targetHostId)
                            self.reconcileReplacedOptimisticAgents(forHostId: targetHostId, detail: detail)
                            await self.reconcileTerminalPlaceholders(forHostId: targetHostId)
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

                // Fail closed if no confirmed `terminalId` bound to `(targetHostId, preferredSlot/targetCwd)` settled!
                guard let confirmedTerminalId = resolvedTerminalId,
                      !confirmedTerminalId.isEmpty,
                      !confirmedTerminalId.hasPrefix("slot-") else {
                    let message = execute
                        ? OrbitL10n.tr("Terminal was not ready in this workspace — command was not executed")
                        : OrbitL10n.tr("Terminal is still starting — try pasting again once the shell prompt opens")
                    self.lastActionError = message
                    self.showToast(message, style: execute ? .error : .warning)
                    return
                }

                self.ui.activeTerminalIdByHost[targetHostId] = confirmedTerminalId
                if targetHostId == self.fleet.selectedHostId {
                    self.activeTerminalId = confirmedTerminalId
                }

                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    if let desktop {
                        try desktop.writeTerminalInputByIdBytes(
                            hostId: targetHostId,
                            terminalId: confirmedTerminalId,
                            bytes: payloadBytes
                        )
                    } else {
                        core.sendTerminalBytes(hostId: targetHostId, slot: preferredSlot, bytes: payloadBytes)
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

    nonisolated private static func terminalCwdMatches(_ terminalCwd: String, expected: String) -> Bool {
        let cleanExpected = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanExpected.isEmpty || cleanExpected == "~" {
            return true
        }
        let cleanTerminal = terminalCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTerminal.isEmpty else { return false }
        return OrbitPathLogic.areCanonicalPathsEqual(cleanTerminal, cleanExpected)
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
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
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

    /// Reads the in-memory cached telemetry snapshot from `orbit-client-core` strictly off the main
    /// thread so live streaming TTFT and `~tok/s` updates never trigger redundant network RPCs.
    public func refreshCachedSessionTelemetry(hostId: String, agentId: String) async {
        guard !hostId.isEmpty,
              !agentId.isEmpty,
              !agentId.hasPrefix("opt_"),
              let desktop = session?.desktop else {
            return
        }
        let capturedGen = sessionGeneration
        let cached: FfiSessionTelemetrySnapshot? = await OrbitCoreExecutor.shared.run(lane: .utility) {
            desktop.getCachedSessionTelemetry(hostId: hostId, agentId: agentId)
        }
        guard session != nil, sessionGeneration == capturedGen, let cached else { return }
        storeSessionTelemetry(cached, forScopeKey: "\(hostId)::\(agentId)")
    }

    /// Fetches the authoritative session telemetry snapshot (`SessionStats` + `LastTurn` + `SessionUsage`)
    /// from the host daemon off the main thread, deduplicating concurrent refreshes per scope.
    public func refreshSessionTelemetry(hostId: String, agentId: String) async {
        guard !hostId.isEmpty,
              !agentId.isEmpty,
              !agentId.hasPrefix("opt_"),
              let desktop = session?.desktop else {
            return
        }
        let scopeKey = "\(hostId)::\(agentId)"
        if let existingTask = sessionTelemetryRefreshTaskByScopeKey[scopeKey] {
            await existingTask.value
            return
        }
        let capturedGen = sessionGeneration
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionTelemetryRefreshTaskByScopeKey[scopeKey] != nil {
                    self.sessionTelemetryRefreshTaskByScopeKey.removeValue(forKey: scopeKey)
                }
            }
            if self.sessionTelemetryByScopeKey[scopeKey] == nil {
                let cached: FfiSessionTelemetrySnapshot? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    desktop.getCachedSessionTelemetry(hostId: hostId, agentId: agentId)
                }
                guard !Task.isCancelled, self.session != nil, self.sessionGeneration == capturedGen else { return }
                if let cached {
                    self.storeSessionTelemetry(cached, forScopeKey: scopeKey)
                }
            }
            do {
                let fetched: FfiSessionTelemetrySnapshot = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try desktop.getSessionTelemetry(hostId: hostId, agentId: agentId)
                }
                guard !Task.isCancelled, self.session != nil, self.sessionGeneration == capturedGen else { return }
                self.storeSessionTelemetry(fetched, forScopeKey: scopeKey)
            } catch {
                OrbitMacLogger.shared.log(
                    category: "telemetry",
                    level: .debug,
                    message: "getSessionTelemetry failed for \(scopeKey): \(error)"
                )
            }
        }
        sessionTelemetryRefreshTaskByScopeKey[scopeKey] = task
        await task.value
    }
}
