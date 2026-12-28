import Foundation
import SwiftUI

// MARK: - Prompt Dispatch, Session Creation, Interrupts & Worktree Handoff

extension OrbitIosStore {

    func buildFfiComposerInputs(
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet],
        scopedGitRawDiff: String? = nil
    ) -> (contexts: [FfiComposerContextInput], quotes: [FfiComposerQuoteInput], pastes: [FfiComposerPasteInput]) {
        var ffiContexts: [FfiComposerContextInput] = []
        var ffiPastes: [FfiComposerPasteInput] = []

        for ctx in contexts {
            switch ctx {
            case let .file(path):
                ffiContexts.append(.workspaceFile(path: path))
            case let .gitDiff(staged, label):
                let diffText: String? = (staged == gitStagedMode) ? scopedGitRawDiff : nil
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

    func composePromptDraftAsync(
        hostId hid: String,
        provider: FfiProviderKind? = nil,
        cwd: String? = nil,
        rawInput: String,
        explicitDirective: OrbitSlashDirective?,
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet]
    ) async -> FfiComposedPrompt? {
        guard let core else { return nil }
        let resolvedProvider = provider ?? selectedProvider
        let resolvedCwd = cwd ?? activeCwd
        let matchingGitDiff: String? = (hid == selectedHostId && OrbitPathLogic.areCanonicalPathsEqual(resolvedCwd, activeCwd))
            ? activeScopedGitReview?.rawDiff
            : nil
        let inputs = buildFfiComposerInputs(
            contexts: contexts,
            quotes: quotes,
            scopedGitRawDiff: matchingGitDiff
        )
        return await runOnCoreRpcQueue(lane: .userInitiated) {
            core.composePrompt(
                req: FfiComposePromptRequest(
                    provider: resolvedProvider,
                    rawText: rawInput,
                    explicitDirective: explicitDirective?.ffiValue,
                    hostId: hid,
                    cwd: resolvedCwd,
                    contexts: inputs.contexts,
                    quotes: inputs.quotes,
                    pastes: inputs.pastes
                )
            )
        }
    }

    func dispatchPromptInputs(
        hostId hid: String,
        agentId: String?,
        rawInput: String,
        explicitDirective: OrbitSlashDirective?,
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet],
        replaceExistingGoal: Bool = false
    ) {
        guard let core else { return }
        let capturedHostEpoch = hostSelectionEpoch
        let capturedSelectionGen = stageSelectionGeneration
        let capturedDraftScopeKey = currentComposerScopeKey()

        // Resolve target agent card strictly from `detail(forHostId: hid)` so background
        // cross-host queue drains never leak the active host's `selectedProvider`, `activeCwd`,
        // or `activeScopedGitReview`.
        let targetCard: FfiAgentCard? = agentId.flatMap { aid in
            detail(forHostId: hid)?.agents.first(where: { $0.agentId == aid })
                ?? (hid == selectedHostId && aid == selectedAgentId ? activeAgent : nil)
        }
        let providerSnap: FfiProviderKind = {
            if let card = targetCard {
                return card.provider
            }
            if hid == selectedHostId {
                return selectedProvider
            }
            return hostDefaultComposerSelection(forHostId: hid).provider
        }()
        let cwdSnap: String = {
            if let card = targetCard, !card.cwd.isEmpty {
                return card.cwd
            }
            if hid == selectedHostId {
                return activeCwd
            }
            return defaultDraftCwd(forHostId: hid)
        }()
        let matchesSelectedHostAndCwd = (hid == selectedHostId)
            && OrbitPathLogic.areCanonicalPathsEqual(cwdSnap, activeCwd)
        let scopedReviewSnap: FfiGitReview? = matchesSelectedHostAndCwd ? activeScopedGitReview : nil
        let stagedModeSnap = gitStagedMode
        let shouldRefreshGitDiff = scopedReviewSnap == nil
            || !OrbitPathLogic.areCanonicalPathsEqual(scopedReviewSnap?.cwd ?? "", cwdSnap)
        let inputs = buildFfiComposerInputs(
            contexts: contexts,
            quotes: quotes,
            scopedGitRawDiff: scopedReviewSnap?.rawDiff
        )
        let hostDetailSnap = detail(forHostId: hid)
        let supportsV2Snap = hostDetailSnap?.host.supportsCommandKernelV2 ?? false
        let managedSkillsSnap = hostDetailSnap?.managedSkills ?? []
        let schedulesSnap = hostDetailSnap?.schedules ?? []
        let goalRunsSnap = hostDetailSnap?.goalRuns ?? []
        let trimmedRaw = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSlashCandidate = explicitDirective != nil || trimmedRaw.hasPrefix("/")
        let needsGitDiff = (!supportsV2Snap && (explicitDirective == .review
            || OrbitComposerLogic.matchesLeadingSlashCommand(rawInput, command: "/review")))
            || contexts.contains {
                if case .gitDiff = $0 { return true }
                return false
            }

        let extraDirsSnap = (hid == selectedHostId) ? activeExtraDirs : []
        let modelSnap = (hid == selectedHostId) ? selectedModel : hostDefaultComposerSelection(forHostId: hid).modelId
        let effortSnap = (hid == selectedHostId) ? selectedEffort : hostDefaultComposerSelection(forHostId: hid).effort
        let fastModeSnap = (hid == selectedHostId) ? fastModeEnabled : false
        let modeSnap = (hid == selectedHostId) ? selectedMode : defaultPermissionMode
        let useWorktreeSnap = (hid == selectedHostId) ? draftUseWorktree : false
        let isGitRepoSnap = isActiveFolderGitRepo(hostId: hid, cwd: cwdSnap)
        let worktreeRepoPathSnap = (hid == selectedHostId) ? draftWorktreeRepoPath : nil
        let targetWsId = (hid == selectedHostId) ? draftWorkspaceId : nil

        coreWriteQueue.async { [weak self] in
            var refreshedGitReview: FfiGitReview? = nil
            if needsGitDiff && shouldRefreshGitDiff {
                core.fetchGitStatus(hostId: hid, cwd: cwdSnap)
                core.fetchGitDiff(hostId: hid, cwd: cwdSnap, path: nil, staged: stagedModeSnap)
                refreshedGitReview = core.gitReview(hostId: hid, cwd: cwdSnap, path: nil)
            }

            let resolvedPlan: FfiResolvedSlashPlan? = isSlashCandidate ? {
                let slashRaw: String = {
                    if let dir = explicitDirective {
                        return trimmedRaw.isEmpty ? "/\(dir.rawValue)" : "/\(dir.rawValue) \(rawInput)"
                    }
                    return rawInput
                }()
                return core.resolveSlashInput(
                    req: FfiResolveSlashInputRequest(
                        hostId: hid,
                        cwd: cwdSnap,
                        agentId: agentId,
                        acpAgentId: targetCard?.acpAgentId,
                        rawText: slashRaw,
                        contexts: inputs.contexts,
                        quotes: inputs.quotes,
                        pastes: inputs.pastes,
                        platform: .ios,
                        isDraftSession: agentId == nil,
                        isFromHuman: true,
                        provider: providerSnap,
                        activeMode: targetCard?.mode ?? modeSnap,
                        fastModeEnabled: targetCard?.fastMode ?? fastModeSnap,
                        supportsCommandKernelV2: supportsV2Snap,
                        managedSkills: managedSkillsSnap
                    )
                )
            }() : nil

            let composed: FfiComposedPrompt = {
                if let plan = resolvedPlan, plan.kind == "send_prompt" {
                    let inferredDir: FfiSlashDirective? = explicitDirective?.ffiValue ?? {
                        switch plan.leadingCommand {
                        case "/goal": return .goal
                        case "/plan": return .plan
                        case "/review": return .review
                        default: return nil
                        }
                    }()
                    return FfiComposedPrompt(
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
                }
                return core.composePrompt(
                    req: FfiComposePromptRequest(
                        provider: providerSnap,
                        rawText: rawInput,
                        explicitDirective: explicitDirective?.ffiValue,
                        hostId: hid,
                        cwd: cwdSnap,
                        contexts: inputs.contexts,
                        quotes: inputs.quotes,
                        pastes: inputs.pastes
                    )
                )
            }()

            Task { @MainActor [weak self] in
                guard let self, self.core === core else { return }
                let isSameActiveSession = self.hostSelectionEpoch == capturedHostEpoch
                    && self.selectedHostId == hid
                    && self.selectedAgentId == agentId
                    && self.stageSelectionGeneration == capturedSelectionGen
                if let refreshedGitReview,
                   self.selectedHostId == hid,
                   OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwdSnap) {
                    self.gitReview = refreshedGitReview
                }

                @MainActor
                func restoreDraftOnLocalOutcome(includeTextAndDirective: Bool) {
                    guard isSameActiveSession else { return }
                    if includeTextAndDirective {
                        if self.composerText.isEmpty { self.composerText = rawInput }
                        if self.slashDirective == nil { self.slashDirective = explicitDirective }
                    }
                    if self.attachedContexts.isEmpty && !contexts.isEmpty {
                        self.attachedContexts = contexts
                    }
                    if self.quotedDiffSnippets.isEmpty && !quotes.isEmpty {
                        self.quotedDiffSnippets = quotes
                    }
                }

                if let plan = resolvedPlan, plan.kind != "send_prompt" && plan.kind != "not_slash" {
                    switch plan.kind {
                    case "error":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: true)
                        if isSameActiveSession {
                            self.hapticWarning()
                            self.showToast(plan.errorMessage ?? OrbitL10n.tr("Invalid slash command"), isWarning: true)
                        }
                    case "set_mode":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        if let m = plan.targetMode {
                            if let aid = agentId {
                                if isSameActiveSession {
                                    self.applySessionMode(m)
                                } else {
                                    self.coreWriteQueue.async {
                                        core.setSessionMode(hostId: hid, agentId: aid, mode: m)
                                    }
                                }
                            } else if isSameActiveSession {
                                self.applySessionMode(m)
                            }
                        } else if isSameActiveSession {
                            self.presentSheetSafely(.settings)
                        }
                    case "set_model":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        let desired = (plan.targetModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if desired.isEmpty {
                            if isSameActiveSession { self.presentSheetSafely(.settings) }
                        } else if let aid = agentId {
                            let eff = targetCard?.effort ?? effortSnap
                            let fm: Bool? = targetCard?.fastMode ?? (fastModeSnap ? true : nil)
                            self.coreWriteQueue.async { [weak self] in
                                core.setAgentConfigWithFastMode(
                                    hostId: hid,
                                    agentId: aid,
                                    model: desired == "default" ? nil : desired,
                                    effort: eff,
                                    fastMode: fm
                                )
                                Task { @MainActor [weak self] in
                                    self?.reloadHostDetail(hid)
                                }
                            }
                            if isSameActiveSession {
                                self.selectedModel = desired == "default" ? nil : desired
                                self.showToast(OrbitL10n.fmt("Switched model to %@", desired))
                            }
                        } else if isSameActiveSession {
                            self.selectedModel = desired == "default" ? nil : desired
                            self.showToast(OrbitL10n.fmt("Switched model to %@", desired))
                        }
                    case "set_effort":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        if let targetEff = plan.targetEffort {
                            if let aid = agentId {
                                let mod = targetCard?.model ?? modelSnap
                                let fm: Bool? = targetCard?.fastMode ?? (fastModeSnap ? true : nil)
                                self.coreWriteQueue.async { [weak self] in
                                    core.setAgentConfigWithFastMode(
                                        hostId: hid,
                                        agentId: aid,
                                        model: mod,
                                        effort: targetEff,
                                        fastMode: fm
                                    )
                                    Task { @MainActor [weak self] in
                                        self?.reloadHostDetail(hid)
                                    }
                                }
                            }
                            if isSameActiveSession {
                                self.selectedEffort = targetEff
                                self.showToast(OrbitL10n.tr("Updated reasoning effort"))
                            }
                        } else if isSameActiveSession {
                            self.presentSheetSafely(.settings)
                        }
                    case "set_fast_mode":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        let nextFast = plan.fastModeEnabled ?? !(targetCard?.fastMode ?? self.fastModeEnabled)
                        if let aid = agentId, !isSameActiveSession {
                            self.coreWriteQueue.async {
                                core.setAgentFastMode(hostId: hid, agentId: aid, fastMode: nextFast)
                            }
                        } else if isSameActiveSession {
                            self.setFastMode(nextFast)
                        }
                    case "ask_btw":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        guard isSameActiveSession else { return }
                        let q = plan.argumentText.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.openSideQuestion(prefillAndSubmit: q.isEmpty ? nil : q)
                    case "compact":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        guard let aid = agentId else {
                            if isSameActiveSession {
                                self.hapticWarning()
                                self.showToast(OrbitL10n.tr("Start a session first to compact context"), isWarning: true)
                            }
                            return
                        }
                        self.coreWriteQueue.async { [weak self] in
                            if plan.focus != nil || plan.followUpPrompt != nil {
                                try? core.compactAgentContextWithOptions(
                                    hostId: hid,
                                    agentId: aid,
                                    focus: plan.focus,
                                    followUpPrompt: plan.followUpPrompt
                                )
                            } else {
                                try? core.compactAgentContext(hostId: hid, agentId: aid)
                            }
                            Task { @MainActor [weak self] in
                                guard let self, self.core === core else { return }
                                if self.selectedHostId == hid && aid == self.selectedAgentId {
                                    self.reloadAgentStage(hostId: hid, agentId: aid)
                                }
                            }
                        }
                    case "fork":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        guard let aid = agentId else {
                            if isSameActiveSession {
                                self.showToast(OrbitL10n.tr("Start an active session first to fork"), isWarning: true)
                            }
                            return
                        }
                        self.coreWriteQueue.async { [weak self] in
                            let forked = try? core.forkAgentRequest(
                                req: FfiForkAgentRequest(
                                    hostId: hid,
                                    sourceAgentId: aid,
                                    upToSeq: nil,
                                    worktree: plan.forkWorktree,
                                    branch: plan.forkBranch,
                                    baseRef: nil,
                                    title: nil,
                                    initialPrompt: plan.followUpPrompt
                                )
                            )
                            Task { @MainActor [weak self] in
                                guard let self, self.core === core else { return }
                                self.reloadHostDetail(hid)
                                self.refreshSidebar()
                                if let newId = forked?.agent.agentId, isSameActiveSession {
                                    self.selectedAgentId = newId
                                    self.reloadAgentStage(hostId: hid, agentId: newId)
                                }
                            }
                        }
                    case "rewind":
                        guard let aid = agentId else {
                            restoreDraftOnLocalOutcome(includeTextAndDirective: true)
                            return
                        }
                        let steps = Int(max(1, plan.rewindSteps ?? 1))
                        self.coreWriteQueue.async { [weak self] in
                            let turns = core.agentStage(hostId: hid, agentId: aid).turns
                            guard !turns.isEmpty else { return }
                            let anchor = turns[max(0, turns.count - steps)].anchorSeq
                            _ = try? core.rewindAgentRequest(
                                req: FfiRewindAgentRequest(
                                    hostId: hid,
                                    agentId: aid,
                                    toBeforeSeq: anchor,
                                    restoreFiles: true,
                                    restorePaths: nil
                                )
                            )
                            Task { @MainActor [weak self] in
                                guard let self, self.core === core else { return }
                                self.reloadHostDetail(hid)
                                self.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        }
                    case "new_session":
                        if isSameActiveSession {
                            self.startNewSessionDraft()
                        }
                    case "loop_action":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        guard let aid = agentId else { return }
                        let sub = plan.subaction ?? "create"
                        if sub == "list" {
                            if isSameActiveSession { self.presentSheetSafely(.automations) }
                            return
                        }
                        let loops = schedulesSnap.filter { $0.targetAgentId == aid }
                        self.coreWriteQueue.async { [weak self] in
                            if sub == "create", let cron = plan.cronExpr, let lp = plan.loopPrompt {
                                let label = plan.intervalLabel ?? cron
                                core.createAgentHeartbeatSchedule(
                                    hostId: hid,
                                    agentId: aid,
                                    name: "Loop (\(label))",
                                    cronExpr: cron,
                                    prompt: lp,
                                    maxRuns: plan.maxRuns
                                )
                            } else {
                                for sc in loops {
                                    if sub == "pause" {
                                        core.pauseSchedule(hostId: hid, scheduleId: sc.scheduleId)
                                    } else if sub == "resume" {
                                        core.resumeSchedule(hostId: hid, scheduleId: sc.scheduleId)
                                    } else if sub == "stop" {
                                        core.deleteSchedule(hostId: hid, scheduleId: sc.scheduleId)
                                    }
                                }
                            }
                            Task { @MainActor [weak self] in
                                self?.reloadHostDetail(hid)
                            }
                        }
                    case "monitor_action":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        guard let aid = agentId else { return }
                        let sub = plan.subaction ?? "create"
                        self.coreWriteQueue.async { [weak self] in
                            if sub == "create", let dur = plan.durationSecs, let note = plan.monitorNote {
                                _ = try? core.createTimer(
                                    hostId: hid,
                                    agentId: aid,
                                    durationSeconds: dur,
                                    prompt: note,
                                    condition: .never
                                )
                            } else if let timers = try? core.listConditionalTimers(
                                hostId: hid,
                                agentId: aid,
                                includeResolved: false
                            ) {
                                for tm in timers {
                                    _ = try? core.cancelConditionalTimer(hostId: hid, timerId: tm.timerId)
                                }
                            }
                            Task { @MainActor [weak self] in
                                self?.reloadHostDetail(hid)
                            }
                        }
                    case "open_goal_panel":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        let sub = plan.subaction ?? "open"
                        let scopedGoal = agentId.flatMap { aid in
                            goalRunsSnap.first {
                                $0.agentId == aid && ($0.status == .running || $0.status == .paused || $0.status == .verifying)
                            }
                        }
                        if let active = scopedGoal {
                            let actionOpt: FfiGoalControlAction? = {
                                switch sub {
                                case "stop": return .cancel
                                case "pause": return .pause
                                case "resume": return .resume
                                default: return nil
                                }
                            }()
                            if let act = actionOpt {
                                self.coreWriteQueue.async { [weak self] in
                                    _ = try? core.controlGoalRun(hostId: hid, goalId: active.goalId, action: act)
                                    Task { @MainActor [weak self] in
                                        self?.reloadHostDetail(hid)
                                    }
                                }
                            } else if isSameActiveSession {
                                self.requestEditActiveGoal()
                            }
                        } else if isSameActiveSession {
                            self.showToast(OrbitL10n.tr("No active goal on this session"), isWarning: true)
                        }
                    case "open_panel":
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                        guard isSameActiveSession else { return }
                        switch plan.panel ?? "settings" {
                        case "diff": self.openGitDiff()
                        case "files": self.openWorkspaceFiles()
                        case "terminal": self.openTerminal()
                        case "schedule", "arena": self.presentSheetSafely(.automations)
                        case "context": self.presentSheetSafely(.sessionOverview)
                        case "export":
                            if let aid = agentId {
                                self.presentSheetSafely(.transcriptExport(hostId: hid, agentId: aid))
                            }
                        default:
                            self.presentSheetSafely(.settings)
                        }
                    default:
                        restoreDraftOnLocalOutcome(includeTextAndDirective: false)
                    }
                    return
                }

                guard !composed.isEmpty else { return }

                if composed.isBtw {
                    guard isSameActiveSession else { return }
                    let q = (composed.btwQuestion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    self.openSideQuestion(prefillAndSubmit: q.isEmpty ? nil : q)
                    return
                }

                if composed.isCompact {
                    guard let aid = agentId else {
                        if isSameActiveSession {
                            self.hapticWarning()
                            self.showToast(OrbitL10n.tr("Start a session first to compact context"))
                        }
                        return
                    }
                    self.coreWriteQueue.async { [weak self] in
                        try? core.compactAgentContext(hostId: hid, agentId: aid)
                        Task { @MainActor [weak self] in
                            guard let self, self.core === core else { return }
                            if self.selectedHostId == hid && aid == self.selectedAgentId {
                                self.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        }
                    }
                    return
                }

                let commandInvocation = resolvedPlan?.commandInvocation
                let modeOverride = resolvedPlan?.effectiveModeOverride

                if let aid = agentId {
                    self.lastKnownRunningByAgentKey["\(hid)::\(aid)"] = true
                    self.appendOptimisticUserPromptIfNeeded(
                        hostId: hid,
                        agentId: aid,
                        text: composed.displayPrompt,
                        badges: composed.badges
                    )
                    let shouldStartGoalOnClient = composed.effectiveDirective == .goal
                        && (replaceExistingGoal || !supportsV2Snap || resolvedPlan?.leadingCommand != "/goal")
                    let goalObjectiveToStart: String? = shouldStartGoalOnClient
                        ? composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                        : nil
                    self.coreWriteQueue.async { [weak self] in
                        var startedGoal: FfiGoalRunRecord? = nil
                        if let obj = goalObjectiveToStart, !obj.isEmpty {
                            startedGoal = try? core.startGoal(
                                req: StartGoalRunRequest(
                                    hostId: hid,
                                    agentId: aid,
                                    objective: obj,
                                    criteria: [],
                                    verifyCommand: nil,
                                    maxIterations: nil,
                                    maxDurationSecs: nil,
                                    replaceExisting: replaceExistingGoal,
                                    dispatchInitialPrompt: false
                                )
                            )
                        }
                        core.sendPromptRequest(
                            req: FfiSendPromptRequest(
                                hostId: hid,
                                agentId: aid,
                                prompt: composed.wirePrompt,
                                displayPrompt: composed.displayPrompt,
                                badges: composed.badges,
                                commandInvocation: commandInvocation
                            )
                        )
                        Task { @MainActor [weak self] in
                            guard let self, self.core === core else { return }
                            if let record = startedGoal {
                                if self.selectedHostId == hid && self.hostSelectionEpoch == capturedHostEpoch {
                                    self.upsertGoalRecord(record)
                                }
                                if self.hosts.contains(where: { $0.hostId == hid }) {
                                    self.reloadHostDetail(hid)
                                }
                            }
                            if self.selectedHostId == hid && aid == self.selectedAgentId {
                                self.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        }
                    }
                } else {
                    let canWorktree = OrbitComposerLogic.canCreateWorktreeSession(
                        isWorktreeMode: useWorktreeSnap,
                        isGitRepo: isGitRepoSnap
                    )
                    if useWorktreeSnap && !canWorktree && isSameActiveSession {
                        self.showToast(OrbitL10n.tr("Git repository required for Worktree mode — using local folder"))
                        self.draftUseWorktree = false
                    }
                    let effectiveCwd = (canWorktree && useWorktreeSnap && (worktreeRepoPathSnap?.isEmpty == false))
                        ? (worktreeRepoPathSnap ?? cwdSnap)
                        : cwdSnap
                    let req = FfiCreateSessionRequest(
                        hostId: hid,
                        cwd: effectiveCwd,
                        extraDirs: extraDirsSnap,
                        provider: providerSnap,
                        acpAgentId: nil,
                        model: modelSnap,
                        effort: effortSnap,
                        fastMode: fastModeSnap ? true : nil,
                        mode: (!supportsV2Snap ? modeOverride : nil) ?? modeSnap,
                        initialPrompt: composed.wirePrompt,
                        initialDisplayPrompt: composed.displayPrompt,
                        initialBadges: composed.badges,
                        worktreeBranch: (canWorktree && useWorktreeSnap) ? "auto" : nil,
                        commandInvocation: supportsV2Snap ? commandInvocation : nil
                    )
                    if isSameActiveSession {
                        self.isStageHydrating = true
                    }
                    self.coreWriteQueue.async { [weak self] in
                        let createdId = core.createSessionInWorkspace(
                            req: req,
                            workspaceId: targetWsId,
                            handle: nil,
                            autoCluster: false
                        )
                        Task { @MainActor [weak self] in
                            guard let self, self.core === core else { return }
                            let newId = createdId
                            let stillOnDraftSession = self.hostSelectionEpoch == capturedHostEpoch
                                && self.selectedHostId == hid
                                && self.selectedAgentId == nil
                            if !newId.isEmpty {
                                self.lastKnownRunningByAgentKey["\(hid)::\(newId)"] = true
                                if stillOnDraftSession {
                                    let prevScope = self.activeComposerScopeKey
                                    self.draftWorkspaceId = nil
                                    self.draftWorktreeRepoPath = nil
                                    self.selectedAgentId = newId
                                    let nextScope = self.currentComposerScopeKey()
                                    if !prevScope.isEmpty && prevScope != nextScope,
                                       let pendingDraft = self.composerDraftsByScope.removeValue(forKey: prevScope) {
                                        if self.composerDraftsByScope[nextScope] == nil {
                                            self.composerDraftsByScope[nextScope] = pendingDraft
                                        }
                                    }
                                    self.activeComposerScopeKey = nextScope
                                    self.saveCurrentComposerDraft()
                                    self.flushPersistedComposerDraftsNow()
                                    self.composerState.activateSqliteDraftScope(
                                        hostId: hid,
                                        agentId: newId,
                                        draftWorkspaceId: nil,
                                        draftCwd: self.activeCwd,
                                        store: self
                                    )
                                    self.sidePanelScopeStore.setActiveScope(hostId: hid, agentId: newId)
                                    UserDefaults.standard.set(newId, forKey: Self.lastSelectedAgentIdDefaultsKey)
                                    self.isStageFetchInFlight = false
                                    self.hasPendingStageFetch = false
                                    self.pendingFullStageFetch = false
                                    self.stageFetchEpoch &+= 1
                                    self.appendOptimisticUserPromptIfNeeded(
                                        hostId: hid,
                                        agentId: newId,
                                        text: composed.displayPrompt,
                                        badges: composed.badges
                                    )
                                    self.coreWriteQueue.async {
                                        core.openAgentTimeline(hostId: hid, agentId: newId)
                                    }
                                    self.reloadHostDetail(hid)
                                    self.reloadAgentStage(hostId: hid, agentId: newId)
                                } else if self.hosts.contains(where: { $0.hostId == hid }) {
                                    self.reloadHostDetail(hid)
                                    self.refreshSidebar()
                                }
                            } else {
                                if stillOnDraftSession {
                                    self.isStageHydrating = false
                                    // Restore cleared draft when session creation fails so the prompt is never lost.
                                    if self.composerText.isEmpty {
                                        self.composerText = rawInput
                                        self.slashDirective = explicitDirective
                                        self.attachedContexts = contexts
                                        self.quotedDiffSnippets = quotes
                                        self.saveCurrentComposerDraft()
                                        self.flushPersistedComposerDraftsNow()
                                    }
                                    self.hapticWarning()
                                    self.showToast(OrbitL10n.tr("Could not start session — check host connection"), isWarning: true)
                                } else if !capturedDraftScopeKey.isEmpty {
                                    // User switched away while session creation failed: save draft back into original scope.
                                    if self.composerDraftsByScope[capturedDraftScopeKey] == nil {
                                        self.composerDraftsByScope[capturedDraftScopeKey] = OrbitScopeComposerDraft(
                                            text: rawInput,
                                            slashDirective: explicitDirective,
                                            attachedContexts: contexts,
                                            quotedDiffSnippets: quotes,
                                            registeredInlineMentions: [],
                                            isFromRemote: false
                                        )
                                        self.flushPersistedComposerDraftsNow()
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func appendOptimisticUserPromptIfNeeded(
        hostId: String,
        agentId: String,
        text: String,
        badges: [FfiPromptBadge]
    ) {
        guard hostId == selectedHostId, agentId == selectedAgentId else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let optSeq = (agentStage?.latestSeq ?? 0) + 1
        let turnIdx = UInt32(agentStage?.turns.count ?? 0)
        let promptItem = FfiTimelineItem.userPrompt(
            seq: optSeq,
            messageId: "opt-\(UUID().uuidString)",
            text: text,
            displayText: text,
            slashDirective: nil,
            badges: badges,
            inferredBadges: [],
            blocks: [],
            timestampMs: nowMs
        )
        let optTurn = FfiStageTurn(
            key: "opt-turn-\(optSeq)",
            turnIndex: turnIdx,
            anchorSeq: optSeq,
            userPrompt: promptItem,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: FfiTurnWorkCounts(
                editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
                searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
                thoughtCount: 0, narrationCount: 0, actionSteps: 0, totalSteps: 0,
                failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
            ),
            workSummaryLabel: "",
            workSummaryLiveLabel: "Thinking",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: nil,
            terminalReply: nil,
            lastAssistantReply: nil,
            notices: [],
            compactions: [],
            liveSegments: [],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: true,
            startedAtMs: nowMs,
            completedAtMs: nil,
            latestActivityMs: nowMs,
            latestVisibleProgressMs: nowMs
        )
        if var cur = agentStage, cur.hostId == hostId, cur.agent?.agentId == agentId {
            cur.turns.append(optTurn)
            cur.latestSeq = optSeq
            agentStage = cur
        } else {
            agentStage = FfiAgentStage(
                revision: 0,
                hostId: hostId,
                agent: activeAgent,
                turns: [optTurn],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
                latestSeq: optSeq
            )
        }
        agentStageHostId = hostId
        agentStageScopeKey = OrbitAgentLogic.stageScopeKey(hostId: hostId, agentId: agentId)
        isStageHydrating = false
    }

    public func interruptActiveAgent() {
        interruptAgent()
    }

    public func interruptAgent() {
        guard let hid = selectedHostId, let aid = selectedAgentId else { return }
        interruptAgent(agentId: aid, hostId: hid)
    }

    public func interruptAgent(agentId: String, hostId: String? = nil) {
        guard let hid = hostId ?? selectedHostId, let core else { return }
        coreWriteQueue.async {
            core.interruptAgent(hostId: hid, agentId: agentId)
        }
        hapticRigid()
    }

    public func previewWorktreeHandoff(
        workspaceId: String,
        sourceAgentId: String? = nil,
        direction: FfiWorktreeHandoffDirection,
        includeCommitted: Bool
    ) async throws -> FfiWorktreeHandoffPreview {
        guard let core, let hid = selectedHostId else {
            throw OrbitStorageError.applicationSupportUnavailable
        }
        let req = FfiPreviewWorktreeHandoffRequest(
            hostId: hid,
            workspaceId: workspaceId,
            sourceAgentId: sourceAgentId,
            direction: direction,
            targetWorkspaceId: nil,
            includeCommitted: includeCommitted
        )
        return try await runOnCoreRpcQueue(lane: .userInitiated) {
            try core.previewWorktreeHandoff(req: req)
        }
    }

    public func executeWorktreeHandoff(
        workspaceId: String,
        sourceAgentId: String? = nil,
        direction: FfiWorktreeHandoffDirection,
        mode: FfiWorktreeHandoffMode,
        includeCommitted: Bool,
        branch: String? = nil,
        allowThreeWayConflicts: Bool = false
    ) async throws -> FfiWorktreeHandoffOutcome {
        guard let core, let hid = selectedHostId else {
            throw OrbitStorageError.applicationSupportUnavailable
        }
        let cleanBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = FfiExecuteWorktreeHandoffRequest(
            hostId: hid,
            workspaceId: workspaceId,
            sourceAgentId: sourceAgentId,
            direction: direction,
            mode: mode,
            targetWorkspaceId: nil,
            includeCommitted: includeCommitted,
            branch: (cleanBranch?.isEmpty == false) ? cleanBranch : nil,
            allowThreeWayConflicts: allowThreeWayConflicts
        )
        let outcome: FfiWorktreeHandoffOutcome = try await runOnCoreRpcQueue(lane: .userInitiated) {
            try core.executeWorktreeHandoff(req: req)
        }
        if self.core === core && self.selectedHostId == hid {
            hapticSuccess()
            showToast(outcome.summary.isEmpty ? OrbitL10n.tr("Handoff completed") : outcome.summary)
            refreshGitReview()
        }
        return outcome
    }

    public func interruptAgentAndContinue(hostId: String? = nil, agentId: String? = nil) {
        let resolvedHost = (hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? hostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        let resolvedAgent = (agentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? agentId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedAgentId
        guard let hid = resolvedHost, let aid = resolvedAgent, let core else { return }
        coreWriteQueue.async {
            core.interruptAgentAndContinue(hostId: hid, agentId: aid)
        }
        hapticRigid()
    }
}
