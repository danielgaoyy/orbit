import Foundation
import SwiftUI

// MARK: - Composer Submission & Queued Prompts Management

extension OrbitIosStore {

    public func submitComposer(skipGoalReplaceConfirm: Bool = false) {
        guard checkComposerAttachments(attachedContexts) else { return }
        guard let hid = selectedHostId else {
            presentSheetSafely(.qrPair)
            return
        }

        let draftText = composerText
        let draftDirective = slashDirective
        if handleLocalGoalSlashCommandIfNeeded(
            rawText: draftText,
            explicitDirective: draftDirective,
            hostId: hid,
            agentId: selectedAgentId,
            skipReplaceConfirmation: skipGoalReplaceConfirm,
            onConfirmReplace: { [weak self] in
                self?.submitComposer(skipGoalReplaceConfirm: true)
            }
        ) {
            return
        }
        let draftQuotes = quotedDiffSnippets
        let draftContexts = mergedContextsResolvingInlineMentions(
            for: draftText,
            baseContexts: attachedContexts
        )
        guard checkComposerAttachments(draftContexts) else { return }
        let hasAnyText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAnyAttachments = !draftContexts.isEmpty || !draftQuotes.isEmpty || draftDirective != nil
        guard hasAnyText || hasAnyAttachments else { return }

        if isActiveAgentTurnBusy,
           let aid = selectedAgentId,
           !aid.isEmpty {
            submitComposerWithDeliveryBehavior(
                composerState.effectiveDeliveryBehavior(isAwaitingDecision: isActiveAgentAwaitingDecision),
                skipGoalReplaceConfirm: skipGoalReplaceConfirm
            )
            return
        }

        // Reset draft immediately for snappy 60/120fps responsiveness
        composerText = ""
        slashDirective = nil
        attachedContexts.removeAll()
        registeredInlineMentions.removeAll()
        quotedDiffSnippets.removeAll()
        stageState.userPromptSubmittedVersion &+= 1
        hapticLight()

        dispatchPromptInputs(
            hostId: hid,
            agentId: selectedAgentId,
            rawInput: draftText,
            explicitDirective: draftDirective,
            contexts: draftContexts,
            quotes: draftQuotes,
            replaceExistingGoal: skipGoalReplaceConfirm
        )
    }

    public func enqueueComposerPrompt(skipGoalReplaceConfirm: Bool = false) {
        guard checkComposerAttachments(attachedContexts) else { return }
        guard let hid = selectedHostId, let aid = selectedAgentId else {
            submitComposer(skipGoalReplaceConfirm: skipGoalReplaceConfirm)
            return
        }
        let draftText = composerText
        let draftDirective = slashDirective
        if handleLocalGoalSlashCommandIfNeeded(
            rawText: draftText,
            explicitDirective: draftDirective,
            hostId: hid,
            agentId: aid,
            skipReplaceConfirmation: skipGoalReplaceConfirm,
            onConfirmReplace: { [weak self] in
                self?.enqueueComposerPrompt(skipGoalReplaceConfirm: true)
            }
        ) {
            return
        }
        let draftQuotes = quotedDiffSnippets
        let draftBaseContexts = attachedContexts
        let mergedContexts = mergedContextsResolvingInlineMentions(
            for: draftText,
            baseContexts: draftBaseContexts
        )
        guard checkComposerAttachments(mergedContexts) else { return }
        let hasText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !mergedContexts.isEmpty || !draftQuotes.isEmpty || draftDirective != nil
        guard hasText || hasAttachments else { return }

        if OrbitComposerLogic.matchesLeadingSlashCommand(draftText, command: "/btw") {
            showToast(OrbitL10n.tr("Side question (/btw) cannot be queued"))
            return
        }

        let item = QueuedPromptItem(
            text: draftText.trimmingCharacters(in: .whitespacesAndNewlines),
            slashDirective: draftDirective,
            attachedContexts: mergedContexts,
            quotedDiffSnippets: draftQuotes
        )
        let key = "\(hid)::\(aid)"
        let useServerQueue = selectedHostDetail?.host.supportsServerQueue == true
        var queue = queuedPromptsByAgent[key] ?? []
        queue.append(item)
        queuedPromptsByAgent[key] = queue
        if !useServerQueue {
            lastKnownRunningByAgentKey[key] = true
        }

        composerText = ""
        slashDirective = nil
        attachedContexts.removeAll()
        registeredInlineMentions.removeAll()
        quotedDiffSnippets.removeAll()
        hapticLight()

        guard let core else {
            showToast(OrbitL10n.tr("Queued next prompt"))
            return
        }
        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let supportsV2Snap = selectedHostDetail?.host.supportsCommandKernelV2 == true
        let managedSkillsSnap = selectedHostDetail?.managedSkills ?? []
        let activeModeSnap = activeAgent?.mode ?? selectedMode
        let fastModeSnap = activeAgent?.fastMode ?? fastModeEnabled
        let acpAgentIdSnap = activeAgent?.acpAgentId
        let inputs = buildFfiComposerInputs(
            contexts: mergedContexts,
            quotes: draftQuotes,
            scopedGitRawDiff: activeScopedGitReview?.rawDiff
        )
        let hostEpoch = hostSelectionEpoch
        let selectionGen = stageSelectionGeneration
        Task { @MainActor [weak self] in
            let outcome: (
                plan: FfiResolvedSlashPlan?,
                preview: FfiComposedPrompt?,
                followUpQueuedItem: QueuedPromptItem?,
                startedGoal: FfiGoalRunRecord?
            ) = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                let trimmedDraft = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
                let isSlash = draftDirective != nil || trimmedDraft.hasPrefix("/")
                var resolvedPlan: FfiResolvedSlashPlan? = nil
                var commandInv: FfiSlashCommandInvocation? = nil
                var leadingCmd: String? = nil
                let preview: FfiComposedPrompt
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
                            contexts: inputs.contexts,
                            quotes: inputs.quotes,
                            pastes: inputs.pastes,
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
                    resolvedPlan = plan
                    if plan.kind == "compact" {
                        let compactFocus = (plan.focus ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let compactPreview = core.composePrompt(
                            req: FfiComposePromptRequest(
                                provider: providerSnap,
                                rawText: compactFocus,
                                explicitDirective: .compact,
                                hostId: hid,
                                cwd: cwdSnap,
                                contexts: [],
                                quotes: [],
                                pastes: []
                            )
                        )
                        let compactWire = compactPreview.wirePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? (compactFocus.isEmpty ? "/compact" : "/compact \(compactFocus)")
                            : compactPreview.wirePrompt
                        let compactDisplay = compactFocus.isEmpty ? "/compact" : "/compact \(compactFocus)"
                        if useServerQueue {
                            _ = core.enqueuePrompt(
                                hostId: hid,
                                agentId: aid,
                                prompt: compactWire,
                                displayPrompt: compactDisplay,
                                badges: compactPreview.badges,
                                queueId: item.id,
                                commandInvocation: nil
                            )
                        }
                        var followUpItem: QueuedPromptItem? = nil
                        if let follow = plan.followUpPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !follow.isEmpty {
                            let fItem = QueuedPromptItem(
                                text: follow,
                                slashDirective: nil,
                                attachedContexts: [],
                                quotedDiffSnippets: []
                            )
                            followUpItem = fItem
                            if useServerQueue {
                                _ = core.enqueuePrompt(
                                    hostId: hid,
                                    agentId: aid,
                                    prompt: follow,
                                    displayPrompt: follow,
                                    badges: [],
                                    queueId: fItem.id,
                                    commandInvocation: nil
                                )
                            }
                        }
                        return (plan, compactPreview, followUpItem, nil)
                    } else if plan.kind != "send_prompt" && plan.kind != "not_slash" {
                        return (plan, nil, nil, nil)
                    } else if plan.kind == "send_prompt" {
                        commandInv = supportsV2Snap ? plan.commandInvocation : nil
                        leadingCmd = plan.leadingCommand
                        let inferredDir: FfiSlashDirective? = draftDirective?.ffiValue ?? {
                            switch plan.leadingCommand {
                            case "/goal": return .goal
                            case "/plan": return .plan
                            case "/review": return .review
                            default: return nil
                            }
                        }()
                        preview = FfiComposedPrompt(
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
                    } else {
                        preview = core.composePrompt(
                            req: FfiComposePromptRequest(
                                provider: providerSnap,
                                rawText: draftText,
                                explicitDirective: draftDirective?.ffiValue,
                                hostId: hid,
                                cwd: cwdSnap,
                                contexts: inputs.contexts,
                                quotes: inputs.quotes,
                                pastes: inputs.pastes
                            )
                        )
                    }
                } else {
                    preview = core.composePrompt(
                        req: FfiComposePromptRequest(
                            provider: providerSnap,
                            rawText: draftText,
                            explicitDirective: draftDirective?.ffiValue,
                            hostId: hid,
                            cwd: cwdSnap,
                            contexts: inputs.contexts,
                            quotes: inputs.quotes,
                            pastes: inputs.pastes
                        )
                    )
                }
                if preview.isFork || preview.isCompact || preview.fastModeAction != nil {
                    return (resolvedPlan, nil, nil, nil)
                }
                guard !preview.isEmpty, !preview.isBtw else {
                    return (resolvedPlan, preview, nil, nil)
                }
                var startedGoal: FfiGoalRunRecord? = nil
                if preview.effectiveDirective == .goal && (skipGoalReplaceConfirm || !supportsV2Snap || leadingCmd != "/goal") {
                    let obj = preview.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !obj.isEmpty {
                        startedGoal = try? core.startGoal(
                            req: StartGoalRunRequest(
                                hostId: hid,
                                agentId: aid,
                                objective: obj,
                                criteria: [],
                                verifyCommand: nil,
                                maxIterations: nil,
                                maxDurationSecs: nil,
                                replaceExisting: skipGoalReplaceConfirm,
                                dispatchInitialPrompt: false
                            )
                        )
                    }
                }
                if useServerQueue {
                    _ = core.enqueuePrompt(
                        hostId: hid,
                        agentId: aid,
                        prompt: preview.wirePrompt,
                        displayPrompt: preview.displayPrompt,
                        badges: preview.badges,
                        queueId: item.id,
                        commandInvocation: commandInv
                    )
                }
                return (resolvedPlan, preview, nil, startedGoal)
            }
            guard let self, self.core === core else { return }
            guard let preview = outcome.preview else {
                self.removeQueuedPrompt(item, inKey: key)
                self.dispatchPromptInputs(
                    hostId: hid,
                    agentId: aid,
                    rawInput: draftText,
                    explicitDirective: draftDirective,
                    contexts: draftBaseContexts,
                    quotes: draftQuotes,
                    replaceExistingGoal: skipGoalReplaceConfirm
                )
                return
            }
            if outcome.plan?.kind == "compact" {
                let compactFocus = (outcome.plan?.focus ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if var list = self.queuedPromptsByAgent[key],
                   let idx = list.firstIndex(where: { $0.id == item.id }) {
                    list[idx].text = compactFocus
                    list[idx].slashDirective = .compact
                    list[idx].attachedContexts = []
                    list[idx].quotedDiffSnippets = []
                    list[idx].badges = preview.badges
                    if let followItem = outcome.followUpQueuedItem {
                        list.insert(followItem, at: idx + 1)
                    }
                    self.queuedPromptsByAgent[key] = list
                } else if let followItem = outcome.followUpQueuedItem {
                    var list = self.queuedPromptsByAgent[key] ?? []
                    list.append(followItem)
                    self.queuedPromptsByAgent[key] = list
                }
                let isSameActive = self.hostSelectionEpoch == hostEpoch
                    && self.selectedHostId == hid
                    && self.selectedAgentId == aid
                    && self.stageSelectionGeneration == selectionGen
                if isSameActive {
                    if self.attachedContexts.isEmpty && !draftBaseContexts.isEmpty {
                        self.attachedContexts = draftBaseContexts
                    }
                    if self.quotedDiffSnippets.isEmpty && !draftQuotes.isEmpty {
                        self.quotedDiffSnippets = draftQuotes
                    }
                }
                self.showToast(OrbitL10n.tr("Queued next prompt"))
                return
            }
            guard !preview.isEmpty, !preview.isBtw else {
                self.removeQueuedPrompt(item, inKey: key)
                if preview.isBtw {
                    self.showToast(OrbitL10n.tr("Side question (/btw) cannot be queued"))
                }
                return
            }
            if let record = outcome.startedGoal {
                if self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch {
                    self.upsertGoalRecord(record)
                }
                if self.hosts.contains(where: { $0.hostId == hid }) {
                    self.reloadHostDetail(hid)
                }
            }
            self.showToast(OrbitL10n.tr("Queued next prompt"))
        }
    }

    public func editQueuedPrompt(_ item: QueuedPromptItem) {
        guard let hid = selectedHostId, let aid = selectedAgentId, let key = activeAgentQueueKey else { return }
        let useServerQueue = selectedHostDetail?.host.supportsServerQueue == true
        removeQueuedPrompt(item, inKey: key)
        if useServerQueue {
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { list in
                list.removeAll { $0.queueId == item.id }
            }
            if let core = core {
                coreWriteQueue.async {
                    core.removeQueuedPrompt(hostId: hid, agentId: aid, queueId: item.id)
                }
            }
        }
        composerText = item.text
        slashDirective = item.slashDirective
        attachedContexts = item.attachedContexts
        quotedDiffSnippets = item.quotedDiffSnippets
        hapticLight()
    }

    public func removeQueuedPrompt(_ item: QueuedPromptItem) {
        guard let hid = selectedHostId, let aid = selectedAgentId, let key = activeAgentQueueKey else { return }
        let useServerQueue = selectedHostDetail?.host.supportsServerQueue == true
        removeQueuedPrompt(item, inKey: key)
        if useServerQueue {
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { list in
                list.removeAll { $0.queueId == item.id }
            }
            if let core = core {
                coreWriteQueue.async {
                    core.removeQueuedPrompt(hostId: hid, agentId: aid, queueId: item.id)
                }
            }
        }
        hapticLight()
    }

    public func mergeQueuedPromptWithNext(_ item: QueuedPromptItem) {
        let list = activeQueuedPrompts
        guard let idx = list.firstIndex(where: { $0.id == item.id }),
              idx + 1 < list.count,
              let hid = selectedHostId,
              let aid = selectedAgentId,
              let key = activeAgentQueueKey else { return }
        let nextItem = list[idx + 1]
        let mergedText = OrbitComposerLogic.mergeQueuedPrompts(item.text, nextItem.text)
        let mergedContexts = item.attachedContexts + nextItem.attachedContexts.filter { cand in
            !item.attachedContexts.contains(where: { $0.id == cand.id })
        }
        let mergedQuotes = item.quotedDiffSnippets + nextItem.quotedDiffSnippets.filter { cand in
            !item.quotedDiffSnippets.contains(where: { $0.id == cand.id })
        }
        let combined = QueuedPromptItem(
            id: item.id,
            text: mergedText,
            slashDirective: item.slashDirective ?? nextItem.slashDirective,
            attachedContexts: mergedContexts,
            quotedDiffSnippets: mergedQuotes,
            badges: item.badges + nextItem.badges
        )
        var updated = list
        updated[idx] = combined
        updated.remove(at: idx + 1)
        queuedPromptsByAgent[key] = updated

        if selectedHostDetail?.host.supportsServerQueue == true, let core = core {
            let providerSnap = selectedProvider
            let cwdSnap = activeCwd
            let inputs = buildFfiComposerInputs(
                contexts: combined.attachedContexts,
                quotes: combined.quotedDiffSnippets,
                scopedGitRawDiff: activeScopedGitReview?.rawDiff
            )
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { serverList in
                serverList.removeAll { $0.queueId == nextItem.id }
                if let firstIdx = serverList.firstIndex(where: { $0.queueId == item.id }) {
                    serverList[firstIdx] = FfiQueuedPrompt(
                        queueId: combined.id,
                        displayText: combined.text,
                        badges: combined.badges,
                        createdAtRfc3339: serverList[firstIdx].createdAtRfc3339
                    )
                }
            }
            Task { @MainActor [weak self] in
                let composed: FfiComposedPrompt = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    let composed = core.composePrompt(
                        req: FfiComposePromptRequest(
                            provider: providerSnap,
                            rawText: combined.text,
                            explicitDirective: combined.slashDirective?.ffiValue,
                            hostId: hid,
                            cwd: cwdSnap,
                            contexts: inputs.contexts,
                            quotes: inputs.quotes,
                            pastes: inputs.pastes
                        )
                    )
                    core.removeQueuedPrompt(hostId: hid, agentId: aid, queueId: nextItem.id)
                    if !composed.isEmpty {
                        core.removeQueuedPrompt(hostId: hid, agentId: aid, queueId: item.id)
                        _ = core.enqueuePrompt(
                            hostId: hid,
                            agentId: aid,
                            prompt: composed.wirePrompt,
                            displayPrompt: composed.displayPrompt,
                            badges: composed.badges,
                            queueId: combined.id
                        )
                    }
                    return composed
                }
                guard let self, self.core === core, !composed.isEmpty else { return }
                self.mutateOptimisticServerQueue(hostId: hid, agentId: aid) { serverList in
                    if let firstIdx = serverList.firstIndex(where: { $0.queueId == combined.id }) {
                        serverList[firstIdx] = FfiQueuedPrompt(
                            queueId: combined.id,
                            displayText: composed.displayPrompt,
                            badges: composed.badges,
                            createdAtRfc3339: serverList[firstIdx].createdAtRfc3339
                        )
                    }
                }
            }
        }
        hapticLight()
        showToast(OrbitL10n.tr("Merged queued prompts"))
    }

    public func moveQueuedPrompt(fromIndex: Int, toIndex: Int, playHaptic: Bool = true) {
        let current = activeQueuedPrompts
        let currentIds = current.map(\.id)
        let reorderedIds = OrbitComposerLogic.moveQueueIds(currentIds, fromIndex: fromIndex, toIndex: toIndex)
        applyQueuedPromptReorder(current: current, currentIds: currentIds, reorderedIds: reorderedIds, playHaptic: playHaptic)
    }

    public func reorderQueuedPrompts(fromIndex: Int, toOffset: Int) {
        let current = activeQueuedPrompts
        let currentIds = current.map(\.id)
        let reorderedIds = OrbitComposerLogic.reorderQueueIds(currentIds, fromIndex: fromIndex, toOffset: toOffset)
        applyQueuedPromptReorder(current: current, currentIds: currentIds, reorderedIds: reorderedIds, playHaptic: true)
    }

    func applyQueuedPromptReorder(
        current: [QueuedPromptItem],
        currentIds: [String],
        reorderedIds: [String],
        playHaptic: Bool
    ) {
        guard reorderedIds != currentIds,
              let hid = selectedHostId,
              let aid = selectedAgentId,
              let key = activeAgentQueueKey else { return }
        var byId: [String: QueuedPromptItem] = [:]
        for item in current { byId[item.id] = item }
        queuedPromptsByAgent[key] = reorderedIds.compactMap { byId[$0] }
        if selectedHostDetail?.host.supportsServerQueue == true {
            // Update local snapshot synchronously so the dropped row never snaps back
            // before `HostChanged` arrives from the daemon round-trip.
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { serverList in
                var serverById: [String: FfiQueuedPrompt] = [:]
                for entry in serverList { serverById[entry.queueId] = entry }
                var next: [FfiQueuedPrompt] = []
                next.reserveCapacity(serverList.count)
                for qid in reorderedIds {
                    if let matched = serverById.removeValue(forKey: qid) {
                        next.append(matched)
                    }
                }
                if !serverById.isEmpty {
                    let remaining = serverList.filter { serverById[$0.queueId] != nil }
                    next.append(contentsOf: remaining)
                }
                serverList = next
            }
            if let core = core {
                coreWriteQueue.async {
                    core.reorderQueuedPrompts(hostId: hid, agentId: aid, queueIds: reorderedIds)
                }
            }
        }
        if playHaptic {
            hapticLight()
        }
    }

    func mutateOptimisticServerQueue(
        hostId: String,
        agentId: String,
        _ transform: (inout [FfiQueuedPrompt]) -> Void
    ) {
        if var detail = hostDetailsByHostId[hostId],
           let idx = detail.agents.firstIndex(where: { $0.agentId == agentId }) {
            transform(&detail.agents[idx].queuedPrompts)
            hostDetailsByHostId[hostId] = detail
            if selectedHostId == hostId {
                currentHostDetail = detail
            }
        } else if selectedHostId == hostId,
                  var detail = selectedHostDetail,
                  detail.host.hostId == hostId,
                  let idx = detail.agents.firstIndex(where: { $0.agentId == agentId }) {
            transform(&detail.agents[idx].queuedPrompts)
            currentHostDetail = detail
        }
    }

    public func sendQueuedPromptNow(_ item: QueuedPromptItem) {
        let host = selectedHostDetail?.host ?? activeHost
        guard composerState.canSafelyFlushActiveQueuedPrompts(
            isAwaitingDecision: isActiveAgentAwaitingDecision,
            supportsServerQueue: host?.supportsServerQueue == true,
            supportsSafeQueueFlush: host?.supportsSafeQueueFlush ?? false
        ) else {
            hapticWarning()
            return
        }
        guard checkComposerAttachments(item.attachedContexts) else { return }
        guard let hid = selectedHostId, let aid = selectedAgentId else { return }
        let key = "\(hid)::\(aid)"
        let useServerQueue = host?.supportsServerQueue == true
        removeQueuedPrompt(item, inKey: key)
        hapticLight()
        if useServerQueue {
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { list in
                list.removeAll { $0.queueId == item.id }
            }
            if let core = core {
                coreWriteQueue.async {
                    core.flushQueuedPromptNow(hostId: hid, agentId: aid, queueId: item.id)
                }
            }
            return
        }
        lastKnownRunningByAgentKey[key] = true
        dispatchPromptInputs(
            hostId: hid,
            agentId: aid,
            rawInput: item.text,
            explicitDirective: item.slashDirective,
            contexts: item.attachedContexts,
            quotes: item.quotedDiffSnippets
        )
    }

    public func flushAllQueuedPrompts() {
        let host = selectedHostDetail?.host ?? activeHost
        guard composerState.canSafelyFlushActiveQueuedPrompts(
            isAwaitingDecision: isActiveAgentAwaitingDecision,
            supportsServerQueue: host?.supportsServerQueue == true,
            supportsSafeQueueFlush: host?.supportsSafeQueueFlush ?? false
        ) else {
            hapticWarning()
            return
        }
        guard let hid = selectedHostId, let aid = selectedAgentId else { return }
        let items = activeQueuedPrompts
        guard !items.isEmpty, checkComposerAttachments(items.flatMap(\.attachedContexts)) else { return }
        let key = "\(hid)::\(aid)"
        let useServerQueue = host?.supportsServerQueue == true
        queuedPromptsByAgent.removeValue(forKey: key)
        if useServerQueue {
            let flushedIds = Set(items.map(\.id))
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { list in
                list.removeAll { flushedIds.contains($0.queueId) }
            }
            if let core = core {
                coreWriteQueue.async {
                    for item in items {
                        core.flushQueuedPromptNow(hostId: hid, agentId: aid, queueId: item.id)
                    }
                }
            }
        } else {
            let combinedText = items.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
            let firstDir = items.compactMap(\.slashDirective).first
            var allContexts: [ComposerContextItem] = []
            for item in items {
                for ctx in item.attachedContexts where !allContexts.contains(where: { $0.id == ctx.id }) {
                    allContexts.append(ctx)
                }
            }
            var allQuotes: [QuotedDiffSnippet] = []
            for item in items {
                for q in item.quotedDiffSnippets where !allQuotes.contains(where: { $0.id == q.id }) {
                    allQuotes.append(q)
                }
            }
            lastKnownRunningByAgentKey[key] = true
            dispatchPromptInputs(
                hostId: hid,
                agentId: aid,
                rawInput: combinedText,
                explicitDirective: firstDir,
                contexts: allContexts,
                quotes: allQuotes
            )
        }
        hapticMedium()
        showToast(OrbitL10n.tr("Flushed all queued prompts"))
    }

    func removeQueuedPrompt(_ item: QueuedPromptItem, inKey key: String) {
        guard var list = queuedPromptsByAgent[key] else { return }
        list.removeAll(where: { $0.id == item.id })
        if list.isEmpty {
            queuedPromptsByAgent.removeValue(forKey: key)
        } else {
            queuedPromptsByAgent[key] = list
        }
    }

    func evaluateAgentQueueDrain(hostId: String, agentId: String, isBusy: Bool) {
        if hosts.first(where: { $0.hostId == hostId })?.supportsServerQueue == true {
            return
        }
        let key = "\(hostId)::\(agentId)"
        let wasRunning = lastKnownRunningByAgentKey[key] ?? false
        lastKnownRunningByAgentKey[key] = isBusy

        if wasRunning && !isBusy {
            guard var queue = queuedPromptsByAgent[key], !queue.isEmpty else { return }
            guard checkComposerAttachments(queue[0].attachedContexts) else {
                lastKnownRunningByAgentKey[key] = true
                return
            }
            let nextItem = queue.removeFirst()
            if queue.isEmpty {
                queuedPromptsByAgent.removeValue(forKey: key)
            } else {
                queuedPromptsByAgent[key] = queue
            }
            lastKnownRunningByAgentKey[key] = true
            dispatchPromptInputs(
                hostId: hostId,
                agentId: agentId,
                rawInput: nextItem.text,
                explicitDirective: nextItem.slashDirective,
                contexts: nextItem.attachedContexts,
                quotes: nextItem.quotedDiffSnippets
            )
            showToast(OrbitL10n.tr("Sent queued prompt"))
        }
    }
}
