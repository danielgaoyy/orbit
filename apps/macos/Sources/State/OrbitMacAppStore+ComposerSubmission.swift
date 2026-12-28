import Foundation

// MARK: - Race-Free Prompt Composition & Scoped Submission Pipeline (`P2-STATE-01`)

extension OrbitMacAppStore {
    /// Synchronously captures an immutable `SubmissionTarget` BEFORE any suspension point (`await`)
    /// so user session switches mid-flight can never misdeliver a prompt across sessions.
    public func captureCurrentSubmissionTarget(draftKey explicitDraftKey: String? = nil) -> SubmissionTarget {
        let resolvedDraftKey = (explicitDraftKey?.isEmpty == false)
            ? explicitDraftKey!
            : effectiveActiveComposerDraftKey

        if isDraftNewSession || activeScope == nil {
            let hostId = activeComposerHostId
            let baseCwd = draftCwd.isEmpty ? "~" : draftCwd
            let normCwd = OrbitProjectMatcher.normalizeProjectPath(baseCwd)
            let inspection = hostId.flatMap { hid in
                composerParity.gitReposCache["\(hid)::\(normCwd)"]
                    ?? fleet.hostDetailsById[hid]?.gitReposByCwd[normCwd]
            }
            let sidebarProject = hostId.flatMap { hid in
                fleet.sidebar?.projects.first(where: { proj in
                    proj.hostId == hid && (
                        OrbitProjectMatcher.normalizeProjectPath(proj.primaryCwd) == normCwd
                            || proj.directories.contains(where: { OrbitProjectMatcher.normalizeProjectPath($0) == normCwd })
                    )
                })
            }
            let isDirectGit = inspection?.isGitRepo ?? sidebarProject?.isGitRepo ?? false
            let provider = draftProvider
            let draftAccount = hostId.map { hid in
                self.resolvedDraftAccount(
                    hostId: hid,
                    cwd: baseCwd,
                    provider: provider,
                    model: draftModel
                )
            }
            let snapshot = DraftSubmissionSnapshot(
                hostId: hostId,
                cwd: baseCwd,
                workspaceId: composerParity.draftWorkspaceId,
                provider: provider,
                acpAgentId: provider == .acp ? draftAcpAgentId : nil,
                model: draftModel,
                effort: effectiveComposerEffort,
                fastMode: effectiveComposerSupportsFastMode ? effectiveComposerFastMode : nil,
                mode: OrbitMacComposerLogic.normalizePermissionMode(draftMode),
                profileId: composerParity.draftProfileId,
                useWorktree: effectiveDraftUseWorktree,
                worktreeBranch: composerParity.draftWorktreeBranch,
                worktreeRepoPath: composerParity.draftWorktreeRepoPath,
                worktreeBranchPrefix: windowPreferences?.worktreeBranchPrefix ?? "auto",
                isDirectGit: isDirectGit,
                draftKey: resolvedDraftKey,
                accountSlotId: draftAccount?.explicitRequestSlotId
            )
            return .newDraft(snapshot)
        }

        let scope = resolvedCanonicalScope(for: activeScope!)
        let detail = fleet.hostDetailsById[scope.hostId]
        let agent = detail?.agents.first(where: { $0.agentId == scope.agentId })
            ?? stagePool.existingStoreUntracked(for: scope)?.agentCard
        let host = detail?.host ?? fleet.hosts.first(where: { $0.hostId == scope.hostId })

        let isAwaiting = (agent?.isAwaitingPermission == true)
            || (agent?.activityState == .awaitingPermission)
            || composer.isAwaitingDecision
        let isBusy = agent?.isForegroundRunning ?? activeAgentBusy
        let isPersonalRouter = (agent?.isPersonalRouter == true) || isActiveSessionPersonalRouter
        let supportsQueue = host?.supportsServerQueue ?? false
        let cwd = (agent?.cwd.isEmpty == false ? agent?.cwd : nil) ?? activeCwd

        return .existingSession(
            scope: scope,
            cwd: cwd,
            draftKey: resolvedDraftKey,
            provider: agent?.provider ?? effectiveComposerProvider,
            isBusy: isBusy,
            isAwaitingDecision: isAwaiting,
            isPersonalRouter: isPersonalRouter,
            supportsServerQueue: supportsQueue,
            deliveryBehavior: composer.deliveryMode.ffiSendBehavior
        )
    }

    // MARK: - Full Local Command Dispatch + `core.composePrompt` Submission Pipeline

    struct SubmittedComposerDraftSnapshot {
        let draftKey: String
        let text: String
        let slashDirective: OrbitSlashDirectiveKind?
        let inlineMentions: [OrbitComposerInlineMentionRecord]
        let richAttachments: [OrbitMacRichAttachment]
        let legacyAttachments: [OrbitMacComposerAttachment]
        let failedUploadSourceURLs: [String: URL]
    }

    private enum PreparedComposerSubmission {
        case done
        case cancelGoal(hostId: String, goalId: String)
        case compact(scope: OrbitSessionScopeKey, core: OrbitMobileCore)
        case startGoal(scope: OrbitSessionScopeKey, objective: String)
        case composeAndDispatch(
            target: SubmissionTarget,
            inspectorScope: OrbitSessionScopeKey?,
            rawText: String,
            trimmed: String,
            effectiveDirective: OrbitSlashDirectiveKind?,
            inlineMentions: [OrbitComposerInlineMentionRecord],
            attachments: [OrbitMacRichAttachment],
            steerOverride: Bool?,
            draftSnapshot: SubmittedComposerDraftSnapshot,
            core: OrbitMobileCore
        )
    }

    /// Synchronously captures and optimistically clears the active Composer draft inside the
    /// initiating `keyDown` / button action (0ms clear latency, matching Tauri Desktop & iOS),
    /// then runs the async FFI composition and daemon dispatch in the returned `Task`.
    @discardableResult
    public func beginComposerSubmission(
        directive: OrbitSlashDirectiveKind?,
        steerOverride: Bool?
    ) -> Task<Void, Never> {
        let prepared = prepareComposerSubmission(directive: directive, steerOverride: steerOverride)
        return Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executePreparedComposerSubmission(prepared)
        }
    }

    public func submitComposerWithDirective(
        directive: OrbitSlashDirectiveKind?,
        steerOverride: Bool?
    ) async {
        let prepared = prepareComposerSubmission(directive: directive, steerOverride: steerOverride)
        await executePreparedComposerSubmission(prepared)
    }

    private func prepareComposerSubmission(
        directive: OrbitSlashDirectiveKind?,
        steerOverride: Bool?
    ) -> PreparedComposerSubmission {
        let draftKey = composer.activeDraftKey
        guard !draftKey.isEmpty,
              let core = session?.core,
              !composerParity.inFlightSubmitKeys.contains(draftKey) else {
            return .done
        }

        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: draftKey)
        let currentAttachments = richAttachments(forDraftKey: draftKey)
        if currentAttachments.contains(where: \.isUploading) {
            showToast(OrbitL10n.tr("Waiting for attachments to finish uploading…"), style: .info)
            return .done
        }
        if let failedAttachment = currentAttachments.first(where: { $0.errorMessage != nil }) {
            showToast(
                OrbitL10n.fmt("Remove or retry failed attachment %@", failedAttachment.displayName),
                style: .warning
            )
            return .done
        }

        // Capture immutable submission target & draft payload synchronously BEFORE any suspension point!
        let capturedTarget = captureCurrentSubmissionTarget(draftKey: draftKey)
        let capturedInspectorScope = activeInspectorScope
        let rawText = composer.text
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeDirective = directive ?? activeComposerSlashDirective
        let inlineMentions = OrbitComposerInlineMentionRecord.decodeArray(from: composer.inlineMentionsJson)

        // 1. Standalone immediate local UI & mode slash commands (when no directive chip is active).
        if activeDirective == nil,
           let parsedCmd = OrbitMacComposerParityLogic.parseSlashStandaloneCommand(trimmed),
           let localPrepared = handleLocalStandaloneSlashCommandSync(
               command: parsedCmd.command,
               arguments: parsedCmd.arguments,
               target: capturedTarget,
               inspectorScope: capturedInspectorScope,
               core: core
           ) {
            return localPrepared
        }

        // 2. Inline directive submission resolution (`/btw`, `/goal inspect|clear|edit`, etc.).
        let resolution = OrbitSlashCommandLogic.resolveComposerSubmission(
            directive: activeDirective,
            draft: rawText
        )
        switch resolution {
        case let .btw(question):
            clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
            let threadKey = question.isEmpty ? "default" : "btw-\(UUID().uuidString.prefix(8).lowercased())"
            if let panelScope = capturedInspectorScope ?? activeInspectorScope {
                openInspectorTab(
                    .sideQuestion,
                    title: OrbitL10n.tr("Side Question"),
                    threadKey: threadKey,
                    explicitHostId: capturedTarget.hostId,
                    explicitCwd: capturedTarget.cwd,
                    in: panelScope
                )
            }
            if !question.isEmpty {
                composer.recordSubmittedPrompt("/btw \(question)")
                if let hostId = capturedTarget.hostId, !hostId.isEmpty {
                    let aid = capturedTarget.existingScope?.agentId ?? ""
                    Task { @MainActor [weak self] in
                        await self?.askSideQuestionScoped(
                            hostId: hostId,
                            agentId: aid,
                            threadKey: threadKey,
                            question: question
                        )
                    }
                }
            } else if (capturedInspectorScope ?? activeInspectorScope) == nil {
                showToast(OrbitL10n.tr("Type a question after /btw"), style: .info)
            }
            return .done

        case .goalInspect:
            clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
            if let scope = capturedTarget.existingScope.map(resolvedCanonicalScope(for:)),
               let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                ui.openOverviewSectionRequest = .goals
                if let prefs = windowPreferences {
                    toggleOverviewPanel(preferences: prefs, openOverride: true)
                }
                showToast(OrbitL10n.fmt("Active goal: %@", existingGoal.objective), style: .info)
            } else {
                showToast(OrbitL10n.tr("No active autonomous goal — type /goal <objective> to start one"), style: .info)
            }
            return .done

        case .goalClear:
            clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
            if let scope = capturedTarget.existingScope.map(resolvedCanonicalScope(for:)),
               let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                return .cancelGoal(hostId: scope.hostId, goalId: existingGoal.goalId)
            }
            showToast(OrbitL10n.tr("No active autonomous goal to cancel"), style: .info)
            return .done

        case .goalEdit:
            clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
            if let scope = capturedTarget.existingScope.map(resolvedCanonicalScope(for:)),
               let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                ui.editGoalRequest = OrbitMacEditGoalRequest(hostId: scope.hostId, goal: existingGoal)
            } else {
                showToast(OrbitL10n.tr("No active autonomous goal to edit"), style: .info)
            }
            return .done

        case let .prompt(resolvedDirective):
            if resolvedDirective == .compact && trimmed.isEmpty && currentAttachments.isEmpty {
                return prepareCompactCommand(target: capturedTarget, core: core)
            }
            if resolvedDirective == .goal || (resolvedDirective == nil && trimmed.lowercased().hasPrefix("/goal ")) {
                let objectiveText: String = {
                    if resolvedDirective == .goal {
                        return trimmed
                    }
                    return String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                }()
                if objectiveText.isEmpty && currentAttachments.isEmpty {
                    showToast(OrbitL10n.tr("Enter an objective after /goal"), style: .warning)
                    return .done
                }
                let goalControlSubcommands: Set<String> = [
                    "pause", "resume", "status", "stop", "cancel", "clear", "edit", "open", "inspect",
                ]
                if !goalControlSubcommands.contains(objectiveText.lowercased()),
                   let scope = capturedTarget.existingScope.map(resolvedCanonicalScope(for:)),
                   let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                    composerParity.pendingReplaceGoalRequest = OrbitMacReplaceGoalRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        currentGoal: existingGoal,
                        newObjective: objectiveText
                    )
                    return .done
                }
            }

            // 3. Full Rust `CommandKernel.resolveSlashInput` / `core.composePrompt` pipeline routed strictly to `capturedTarget`.
            let effectiveDirective = resolvedDirective
            let canSendEmpty = effectiveDirective?.allowsEmptySubmission == true || trimmed.hasPrefix("/")
            guard !trimmed.isEmpty || !currentAttachments.isEmpty || canSendEmpty else {
                return .done
            }
            if case let .newDraft(snapshot) = capturedTarget,
               (snapshot.hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                showToast(OrbitL10n.tr("Connect or pair a host first"), style: .warning)
                return .done
            }

            // Capture complete per-scope draft snapshot & clear IMMEDIATELY (0ms optimistic UX,
            // matching Tauri Desktop & iOS). Any early rejection or RPC error restores all slices
            // losslessly and merges any new input the user typed while the send was in flight.
            let draftSnapshot = captureSubmittedDraftSnapshot(
                forDraftKey: capturedTarget.draftKey,
                rawText: rawText,
                activeDirective: activeDirective,
                inlineMentions: inlineMentions,
                richAttachments: currentAttachments
            )
            composerParity.inFlightSubmitKeys.insert(capturedTarget.draftKey)
            clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)

            if case let .existingSession(scope, _, _, _, _, _, _, _, _) = capturedTarget {
                let canonical = resolvedCanonicalScope(for: scope)
                if activeScope == canonical,
                   resolvePromptDispatchMode(for: canonical, steerOverride: steerOverride) != .enqueueServer {
                    stageScrollToBottomNonce &+= 1
                }
            }

            return .composeAndDispatch(
                target: capturedTarget,
                inspectorScope: capturedInspectorScope,
                rawText: rawText,
                trimmed: trimmed,
                effectiveDirective: effectiveDirective,
                inlineMentions: inlineMentions,
                attachments: currentAttachments,
                steerOverride: steerOverride,
                draftSnapshot: draftSnapshot,
                core: core
            )
        }
    }

    private func executePreparedComposerSubmission(_ prepared: PreparedComposerSubmission) async {
        switch prepared {
        case .done:
            return

        case let .cancelGoal(hostId, goalId):
            await cancelGoal(hostId: hostId, goalId: goalId)

        case let .compact(scope, core):
            await runCompactCommand(scope: scope, core: core)

        case let .startGoal(scope, objective):
            await startAutonomousGoal(
                hostId: scope.hostId,
                agentId: scope.agentId,
                objective: objective,
                verifyCommand: nil,
                maxIterations: 25,
                maxDurationSecs: 3_600,
                criteria: [],
                replaceExisting: false
            )

        case let .composeAndDispatch(
            capturedTarget,
            capturedInspectorScope,
            rawText,
            trimmed,
            effectiveDirective,
            inlineMentions,
            currentAttachments,
            steerOverride,
            draftSnapshot,
            core
        ):
            defer {
                composerParity.inFlightSubmitKeys.remove(capturedTarget.draftKey)
                if let existing = capturedTarget.existingScope {
                    let canonical = resolvedCanonicalScope(for: existing)
                    composerParity.inFlightSubmitKeys.remove(
                        OrbitComposerDomainStore.draftKey(hostId: canonical.hostId, agentId: canonical.agentId)
                    )
                }
            }

            func resolveRestoreDraftKey() -> String {
                if let existing = capturedTarget.existingScope {
                    let canonical = resolvedCanonicalScope(for: existing)
                    return OrbitComposerDomainStore.draftKey(
                        hostId: canonical.hostId,
                        agentId: canonical.agentId
                    )
                }
                return draftSnapshot.draftKey
            }

            func rollbackDraftIfNeeded() {
                restoreSubmittedDraftSnapshot(draftSnapshot, toDraftKey: resolveRestoreDraftKey(), core: core)
            }

            func restoreDraftAttachmentsOnly() {
                guard !draftSnapshot.richAttachments.isEmpty || !draftSnapshot.legacyAttachments.isEmpty else {
                    return
                }
                let attachmentsOnlySnapshot = SubmittedComposerDraftSnapshot(
                    draftKey: draftSnapshot.draftKey,
                    text: "",
                    slashDirective: nil,
                    inlineMentions: [],
                    richAttachments: draftSnapshot.richAttachments,
                    legacyAttachments: draftSnapshot.legacyAttachments,
                    failedUploadSourceURLs: draftSnapshot.failedUploadSourceURLs
                )
                restoreSubmittedDraftSnapshot(attachmentsOnlySnapshot, toDraftKey: resolveRestoreDraftKey(), core: core)
            }

            let targetHostId = capturedTarget.hostId
            let targetCwd = capturedTarget.cwd
            let targetProvider = capturedTarget.provider

            let resolvedWorkspaceFiles = await resolveWorkspaceFilesForInlineMentions(
                inlineMentions,
                rawText: rawText,
                hostId: targetHostId,
                cwd: targetCwd,
                core: core
            )
            guard session != nil else { return }
            let resolvedTerminals = await resolveTerminalOutputForInlineMentions(
                inlineMentions,
                rawText: rawText,
                hostId: targetHostId,
                core: core
            )
            guard session != nil else { return }
            let mapped = buildComposeInputs(
                from: currentAttachments,
                inlineMentions: inlineMentions,
                rawText: rawText,
                hostId: targetHostId,
                cwd: targetCwd,
                workspaceFiles: resolvedWorkspaceFiles,
                terminalOutputs: resolvedTerminals
            )

            let hostDetail = targetHostId.flatMap { fleet.hostDetailsById[$0] }
            let supportsV2 = hostDetail?.host.supportsCommandKernelV2 ?? false
            let managedSkills = hostDetail?.managedSkills ?? []
            let existingScope = capturedTarget.existingScope.map(resolvedCanonicalScope(for:))
            let existingAgentCard = existingScope.flatMap { sc in
                hostDetail?.agents.first(where: { $0.agentId == sc.agentId })
                    ?? stagePool.existingStoreUntracked(for: sc)?.agentCard
            }
            let currentMode: FfiSessionMode = existingAgentCard?.mode ?? draftMode
            let currentFastMode: Bool = existingAgentCard?.fastMode ?? effectiveComposerFastMode
            let isSlashCandidate = effectiveDirective != nil || trimmed.hasPrefix("/")

            var resolvedCommandInvocation: FfiSlashCommandInvocation? = nil
            var effectiveModeOverride: FfiSessionMode? = nil
            var forceQueueIfBusyNonPlan = false
            var resolvedLeadingCommand: String? = nil

            let composed: FfiComposedPrompt
            if isSlashCandidate {
                let slashRawText: String = {
                    if let dir = effectiveDirective {
                        return trimmed.isEmpty ? "/\(dir.rawValue)" : "/\(dir.rawValue) \(rawText)"
                    }
                    return rawText
                }()
                let resolveReq = FfiResolveSlashInputRequest(
                    hostId: targetHostId,
                    cwd: targetCwd.isEmpty ? nil : targetCwd,
                    agentId: existingScope?.agentId,
                    acpAgentId: existingAgentCard?.acpAgentId ?? (targetProvider == .acp ? draftAcpAgentId : nil),
                    rawText: slashRawText,
                    contexts: mapped.contexts,
                    quotes: mapped.quotes,
                    pastes: mapped.pastes,
                    platform: .desktop,
                    isDraftSession: existingScope == nil,
                    isFromHuman: true,
                    provider: targetProvider,
                    activeMode: currentMode,
                    fastModeEnabled: currentFastMode,
                    supportsCommandKernelV2: supportsV2,
                    managedSkills: managedSkills
                )
                let plan: FfiResolvedSlashPlan = await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                    core.resolveSlashInput(req: resolveReq)
                }
                guard session != nil else { return }

                switch plan.kind {
                case "error":
                    rollbackDraftIfNeeded()
                    showToast(plan.errorMessage ?? OrbitL10n.tr("Invalid slash command"), style: .warning)
                    return

                case "open_goal_panel":
                    let sub = plan.subaction ?? "open"
                    if let scope = existingScope,
                       let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                        restoreDraftAttachmentsOnly()
                        switch sub {
                        case "stop":
                            await cancelGoal(hostId: scope.hostId, goalId: existingGoal.goalId)
                        case "pause":
                            await controlGoalRun(hostId: scope.hostId, goalId: existingGoal.goalId, action: .pause)
                        case "resume":
                            await controlGoalRun(hostId: scope.hostId, goalId: existingGoal.goalId, action: .resume)
                        case "edit":
                            ui.editGoalRequest = OrbitMacEditGoalRequest(hostId: scope.hostId, goal: existingGoal)
                        default:
                            ui.openOverviewSectionRequest = .goals
                            if let prefs = windowPreferences {
                                toggleOverviewPanel(preferences: prefs, openOverride: true)
                            }
                        }
                    } else {
                        rollbackDraftIfNeeded()
                        showToast(OrbitL10n.tr("No active autonomous goal — type /goal <objective> to start one"), style: .info)
                    }
                    return

                case "set_mode":
                    restoreDraftAttachmentsOnly()
                    if let nextMode = plan.targetMode {
                        applySlashTargetMode(nextMode, existingScope: existingScope, core: core)
                        showToast(
                            OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(nextMode)),
                            style: .info
                        )
                    } else {
                        requestedSettingsSection = .sandbox
                        onOpenSettingsRequested?(.sandbox)
                    }
                    return

                case "set_model":
                    restoreDraftAttachmentsOnly()
                    let desired = (plan.targetModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if desired.isEmpty {
                        requestedSettingsSection = .providers
                        onOpenSettingsRequested?(.providers)
                    } else if let scope = existingScope {
                        selectComposerModelAndEffort(
                            provider: existingAgentCard?.provider,
                            modelId: desired,
                            effort: existingAgentCard?.effort,
                            fastMode: nil,
                            targetScope: scope
                        )
                        showToast(OrbitL10n.fmt("Switched model to %@", desired), style: .info)
                    } else {
                        selectComposerModel(desired)
                        showToast(OrbitL10n.fmt("Switched model to %@", desired), style: .info)
                    }
                    return

                case "set_effort":
                    restoreDraftAttachmentsOnly()
                    if let targetEffort = plan.targetEffort {
                        if let scope = existingScope {
                            selectComposerModelAndEffort(
                                provider: existingAgentCard?.provider,
                                modelId: existingAgentCard?.model ?? "default",
                                effort: targetEffort,
                                fastMode: nil,
                                targetScope: scope
                            )
                        } else {
                            selectComposerEffort(targetEffort)
                        }
                        showToast(OrbitL10n.tr("Updated reasoning effort"), style: .info)
                    } else {
                        requestedSettingsSection = .providers
                        onOpenSettingsRequested?(.providers)
                    }
                    return

                case "set_fast_mode":
                    restoreDraftAttachmentsOnly()
                    let act: FfiFastModeSlashAction = {
                        guard let enabled = plan.fastModeEnabled else { return .toggle }
                        return enabled ? .enable : .disable
                    }()
                    applyFastModeSlashAction(act, targetScope: capturedTarget)
                    return

                case "ask_btw":
                    restoreDraftAttachmentsOnly()
                    let q = plan.argumentText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let threadKey = q.isEmpty ? "default" : "btw-\(UUID().uuidString.prefix(8).lowercased())"
                    if let panelScope = capturedInspectorScope ?? activeInspectorScope {
                        openInspectorTab(
                            .sideQuestion,
                            title: OrbitL10n.tr("Side Question"),
                            threadKey: threadKey,
                            explicitHostId: targetHostId,
                            explicitCwd: targetCwd,
                            in: panelScope
                        )
                    }
                    if !q.isEmpty {
                        composer.recordSubmittedPrompt("/btw \(q)")
                        if let hid = targetHostId, !hid.isEmpty {
                            let aid = existingScope?.agentId ?? ""
                            Task { @MainActor [weak self] in
                                await self?.askSideQuestionScoped(
                                    hostId: hid,
                                    agentId: aid,
                                    threadKey: threadKey,
                                    question: q
                                )
                            }
                        }
                    }
                    return

                case "compact":
                    guard let scope = existingScope else {
                        rollbackDraftIfNeeded()
                        showToast(OrbitL10n.tr("Select a conversation to compact"), style: .warning)
                        return
                    }
                    restoreDraftAttachmentsOnly()
                    await runCompactCommand(
                        scope: scope,
                        focus: plan.focus,
                        followUpPrompt: plan.followUpPrompt,
                        core: core
                    )
                    return

                case "fork":
                    guard let scope = existingScope else {
                        rollbackDraftIfNeeded()
                        showToast(OrbitL10n.tr("Select a conversation to fork"), style: .warning)
                        return
                    }
                    restoreDraftAttachmentsOnly()
                    forkScopedSession(
                        scope: scope,
                        upToSeq: nil,
                        worktree: plan.forkWorktree,
                        branch: plan.forkBranch,
                        initialPrompt: plan.followUpPrompt,
                        core: core
                    )
                    return

                case "rewind":
                    guard let scope = existingScope else {
                        rollbackDraftIfNeeded()
                        showToast(OrbitL10n.tr("Select a conversation to rewind"), style: .warning)
                        return
                    }
                    let steps = Int(max(1, plan.rewindSteps ?? 1))
                    do {
                        let anchorSeq: UInt64 = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                            let turns = core.agentStage(hostId: scope.hostId, agentId: scope.agentId).turns
                            guard !turns.isEmpty else {
                                throw NSError(
                                    domain: "Orbit",
                                    code: 404,
                                    userInfo: [NSLocalizedDescriptionKey: "No completed turns available to rewind"]
                                )
                            }
                            let idx = max(0, turns.count - steps)
                            return turns[idx].anchorSeq
                        }
                        let ok = await rewindSessionWithPaths(
                            hostId: scope.hostId,
                            agentId: scope.agentId,
                            toBeforeSeq: anchorSeq,
                            restoreFiles: true,
                            restorePaths: nil
                        )
                        if ok {
                            showToast(OrbitL10n.tr("Rewound conversation"), style: .success)
                        } else {
                            rollbackDraftIfNeeded()
                        }
                    } catch {
                        rollbackDraftIfNeeded()
                        showToast(error.localizedDescription, style: .error)
                    }
                    return

                case "new_session":
                    startNewSessionDraft()
                    return

                case "copy_last_reply":
                    restoreDraftAttachmentsOnly()
                    if let scope = existingScope {
                        openCopyCodeBlocksSheet(hostId: scope.hostId, agentId: scope.agentId)
                    } else {
                        openCopyCodeBlocksSheet()
                    }
                    return

                case "loop_action":
                    guard let scope = existingScope else {
                        rollbackDraftIfNeeded()
                        showToast(OrbitL10n.tr("Start a conversation before scheduling /loop"), style: .warning)
                        return
                    }
                    restoreDraftAttachmentsOnly()
                    let sub = plan.subaction ?? "create"
                    if sub == "create", let cron = plan.cronExpr, let loopPrompt = plan.loopPrompt {
                        let label = plan.intervalLabel ?? cron
                        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                            core.createAgentHeartbeatSchedule(
                                hostId: scope.hostId,
                                agentId: scope.agentId,
                                name: "Loop (\(label))",
                                cronExpr: cron,
                                prompt: loopPrompt,
                                maxRuns: plan.maxRuns
                            )
                        }
                        await refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                        showToast(OrbitL10n.fmt("Started loop (%@)", label), style: .success)
                    } else if sub == "list" {
                        openAutomations()
                    } else {
                        let loops = (hostDetail?.schedules ?? []).filter { sc in
                            sc.targetAgentId == scope.agentId
                        }
                        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                            for sc in loops {
                                if sub == "pause" {
                                    core.pauseSchedule(hostId: scope.hostId, scheduleId: sc.scheduleId)
                                } else if sub == "resume" {
                                    core.resumeSchedule(hostId: scope.hostId, scheduleId: sc.scheduleId)
                                } else if sub == "stop" {
                                    core.deleteSchedule(hostId: scope.hostId, scheduleId: sc.scheduleId)
                                }
                            }
                        }
                        await refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                        showToast(OrbitL10n.tr("Updated session loop"), style: .info)
                    }
                    return

                case "monitor_action":
                    guard let scope = existingScope else {
                        rollbackDraftIfNeeded()
                        showToast(OrbitL10n.tr("Start a conversation before arming /monitor"), style: .warning)
                        return
                    }
                    restoreDraftAttachmentsOnly()
                    let sub = plan.subaction ?? "create"
                    do {
                        if sub == "create", let dur = plan.durationSecs, let note = plan.monitorNote {
                            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                                try core.createTimer(
                                    hostId: scope.hostId,
                                    agentId: scope.agentId,
                                    durationSeconds: dur,
                                    prompt: note,
                                    condition: .never
                                )
                            }
                            await refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                            showToast(OrbitL10n.tr("Armed session monitor"), style: .success)
                        } else {
                            let timers = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                                try core.listConditionalTimers(
                                    hostId: scope.hostId,
                                    agentId: scope.agentId,
                                    includeResolved: false
                                )
                            }
                            for tm in timers {
                                _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                                    try core.cancelConditionalTimer(hostId: scope.hostId, timerId: tm.timerId)
                                }
                            }
                            await refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                            showToast(OrbitL10n.tr("Canceled session monitor"), style: .info)
                        }
                    } catch {
                        rollbackDraftIfNeeded()
                        showToast(error.localizedDescription, style: .error)
                    }
                    return

                case "open_panel":
                    restoreDraftAttachmentsOnly()
                    let hasInspector = (capturedInspectorScope ?? activeInspectorScope) != nil
                    switch plan.panel ?? "settings" {
                    case "diff":
                        if hasInspector { toggleOrOpenInspectorTab(.review) }
                    case "files":
                        if hasInspector { openInspectorTab(.files) }
                    case "browser":
                        if hasInspector {
                            if let url = plan.browserUrl, !url.isEmpty {
                                openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: url)
                            } else {
                                openInspectorTab(.browser)
                            }
                        }
                    case "terminal":
                        if let cmd = plan.terminalCommand, !cmd.isEmpty {
                            runCodeBlockInTerminal(
                                code: cmd,
                                execute: true,
                                hostId: targetHostId,
                                cwd: targetCwd.isEmpty ? nil : targetCwd
                            )
                        } else if hasInspector {
                            openInspectorTab(.terminal)
                            startTerminalInActiveWorkspace()
                        }
                    case "export":
                        if let scope = existingScope {
                            openExportTranscriptSheet(hostId: scope.hostId, agentId: scope.agentId)
                        } else {
                            openExportTranscriptSheet()
                        }
                    case "skills", "learn":
                        requestedSettingsSection = .skills
                        onOpenSettingsRequested?(.skills)
                    case "mcp":
                        requestedSettingsSection = .plugins
                        onOpenSettingsRequested?(.plugins)
                    case "doctor":
                        requestedSettingsSection = .hosts
                        onOpenSettingsRequested?(.hosts)
                    case "context":
                        requestedSettingsSection = .quotas
                        onOpenSettingsRequested?(.quotas)
                    case "schedule", "arena":
                        openAutomations()
                    default:
                        requestedSettingsSection = .general
                        onOpenSettingsRequested?(.general)
                    }
                    return

                case "send_prompt":
                    resolvedCommandInvocation = plan.commandInvocation
                    effectiveModeOverride = plan.effectiveModeOverride
                    forceQueueIfBusyNonPlan = plan.forceQueueIfBusyNonPlan
                    resolvedLeadingCommand = plan.leadingCommand
                    let inferredDir: FfiSlashDirective? = effectiveDirective?.ffiDirective ?? {
                        switch plan.leadingCommand {
                        case "/goal": return .goal
                        case "/plan": return .plan
                        case "/review": return .review
                        default: return nil
                        }
                    }()
                    composed = FfiComposedPrompt(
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

                default:
                    let composeReq = FfiComposePromptRequest(
                        provider: targetProvider,
                        rawText: rawText,
                        explicitDirective: effectiveDirective?.ffiDirective,
                        hostId: targetHostId,
                        cwd: targetCwd.isEmpty ? nil : targetCwd,
                        contexts: mapped.contexts,
                        quotes: mapped.quotes,
                        pastes: mapped.pastes
                    )
                    composed = await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                        core.composePrompt(req: composeReq)
                    }
                    guard session != nil else { return }
                }
            } else {
                let composeReq = FfiComposePromptRequest(
                    provider: targetProvider,
                    rawText: rawText,
                    explicitDirective: effectiveDirective?.ffiDirective,
                    hostId: targetHostId,
                    cwd: targetCwd.isEmpty ? nil : targetCwd,
                    contexts: mapped.contexts,
                    quotes: mapped.quotes,
                    pastes: mapped.pastes
                )
                // `core.composePrompt` is pure in-memory Rust (zero network/disk); run on `.userInteractive`
                // so prompt dispatch never queues behind slow `.userInitiated` git/file RPCs.
                composed = await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                    core.composePrompt(req: composeReq)
                }
                guard session != nil else { return }
            }

            if composed.isCompact {
                guard let scope = existingScope else {
                    rollbackDraftIfNeeded()
                    showToast(OrbitL10n.tr("Select a conversation to compact"), style: .warning)
                    return
                }
                await runCompactCommand(scope: scope, core: core)
                return
            }
            if composed.isBtw {
                let q = composed.btwQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let threadKey = q.isEmpty ? "default" : "btw-\(UUID().uuidString.prefix(8).lowercased())"
                if let panelScope = capturedInspectorScope ?? activeInspectorScope {
                    openInspectorTab(
                        .sideQuestion,
                        title: OrbitL10n.tr("Side Question"),
                        threadKey: threadKey,
                        explicitHostId: targetHostId,
                        explicitCwd: targetCwd,
                        in: panelScope
                    )
                }
                if !q.isEmpty {
                    composer.recordSubmittedPrompt("/btw \(q)")
                    if let hid = targetHostId, !hid.isEmpty {
                        let aid = existingScope?.agentId ?? ""
                        Task { @MainActor [weak self] in
                            await self?.askSideQuestionScoped(
                                hostId: hid,
                                agentId: aid,
                                threadKey: threadKey,
                                question: q
                            )
                        }
                    }
                }
                return
            }
            if composed.isFork {
                guard let scope = existingScope else {
                    rollbackDraftIfNeeded()
                    showToast(OrbitL10n.tr("Select a conversation to fork"), style: .warning)
                    return
                }
                forkScopedSession(
                    scope: scope,
                    upToSeq: nil,
                    worktree: composed.forkWorktree,
                    branch: composed.forkBranch,
                    initialPrompt: composed.forkPrompt,
                    core: core
                )
                return
            }
            if let fastAction = composed.fastModeAction {
                applyFastModeSlashAction(fastAction, targetScope: capturedTarget)
                return
            }

            var attachedServerSkillIds: [String] = []
            var unmappedSkillSlugs: [String] = []
            for slug in mapped.skillSlugs {
                if supportsV2,
                   let matched = managedSkills.first(where: {
                       $0.enabled && !$0.isCommand && $0.slug.caseInsensitiveCompare(slug) == .orderedSame
                   }) {
                    if !attachedServerSkillIds.contains(matched.id) {
                        attachedServerSkillIds.append(matched.id)
                    }
                } else {
                    unmappedSkillSlugs.append(slug)
                }
            }
            if !attachedServerSkillIds.isEmpty {
                if var inv = resolvedCommandInvocation {
                    for sid in attachedServerSkillIds where !inv.skillIds.contains(sid) {
                        inv.skillIds.append(sid)
                    }
                    resolvedCommandInvocation = inv
                } else {
                    resolvedCommandInvocation = FfiSlashCommandInvocation(
                        commandSkillId: nil,
                        commandArgs: "",
                        skillIds: attachedServerSkillIds,
                        reviewScopeKind: nil,
                        reviewScopeTarget: nil
                    )
                }
            }

            let skillPrefix = unmappedSkillSlugs.isEmpty
                ? ""
                : unmappedSkillSlugs.map { "Use skill /\($0)." }.joined(separator: "\n")
            let wirePrompt: String = {
                if skillPrefix.isEmpty { return composed.wirePrompt }
                return composed.wirePrompt.isEmpty ? skillPrefix : "\(skillPrefix)\n\n\(composed.wirePrompt)"
            }()
            var finalBadges = composed.badges
            for sb in mapped.skillBadges {
                if !finalBadges.contains(where: { $0.kind == sb.kind && $0.label.caseInsensitiveCompare(sb.label) == .orderedSame }) {
                    finalBadges.append(sb)
                }
            }
            let displayPrompt = composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !composed.isEmpty || !skillPrefix.isEmpty || !finalBadges.isEmpty || resolvedCommandInvocation != nil else {
                rollbackDraftIfNeeded()
                return
            }

            let historyEntry = displayPrompt.isEmpty ? trimmed : displayPrompt
            if !historyEntry.isEmpty {
                composer.recordSubmittedPrompt(historyEntry)
            }

            // Strictly dispatch to the synchronously captured `SubmissionTarget`!
            switch capturedTarget {
            case let .newDraft(snapshot):
                let created = await submitNewDraftSession(
                    core: core,
                    snapshot: snapshot,
                    wirePrompt: wirePrompt,
                    displayPrompt: displayPrompt.isEmpty ? nil : displayPrompt,
                    badges: finalBadges,
                    effectiveDirective: effectiveDirective,
                    modeOverride: !supportsV2 ? effectiveModeOverride : nil,
                    commandInvocation: supportsV2 ? resolvedCommandInvocation : nil
                )
                if !created, session != nil {
                    rollbackDraftIfNeeded()
                }

            case let .existingSession(scope, _, _, _, isBusy, isAwaitingDecision, isPersonalRouter, supportsServerQueue, deliveryBehavior):
                let canonicalScope = resolvedCanonicalScope(for: scope)
                if composed.effectiveDirective == .goal && (!supportsV2 || resolvedLeadingCommand != "/goal") {
                    let goalObj = displayPrompt.isEmpty ? trimmed : displayPrompt
                    if !goalObj.isEmpty {
                        _ = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                            try? core.startGoal(
                                req: StartGoalRunRequest(
                                    hostId: canonicalScope.hostId,
                                    agentId: canonicalScope.agentId,
                                    objective: goalObj,
                                    criteria: [],
                                    verifyCommand: nil,
                                    maxIterations: nil,
                                    maxDurationSecs: nil,
                                    replaceExisting: false,
                                    dispatchInitialPrompt: false
                                )
                            )
                        }
                    }
                }
                let effectiveSteerOverride: Bool? = (forceQueueIfBusyNonPlan && existingAgentCard?.mode != .plan)
                    ? false
                    : steerOverride
                do {
                    _ = try await dispatchPromptToCapturedSession(
                        scope: canonicalScope,
                        prompt: wirePrompt,
                        displayPrompt: displayPrompt.isEmpty ? nil : displayPrompt,
                        badges: finalBadges,
                        commandInvocation: resolvedCommandInvocation,
                        isBusy: isBusy,
                        isAwaitingDecision: isAwaitingDecision,
                        isPersonalRouter: isPersonalRouter,
                        supportsServerQueue: supportsServerQueue,
                        deliveryBehavior: deliveryBehavior,
                        steerOverride: effectiveSteerOverride,
                        core: core
                    )
                } catch {
                    if session != nil {
                        rollbackDraftIfNeeded()
                    }
                    lastActionError = error.localizedDescription
                    showToast(error.localizedDescription, style: .error)
                }
            }
        }
    }

    // MARK: - Unified Active-Turn Prompt Dispatch

    func resolvePromptDispatchMode(
        for scope: OrbitSessionScopeKey,
        steerOverride: Bool? = nil
    ) -> OrbitMacComposerLogic.OrbitPromptDispatchMode {
        let detail = fleet.hostDetailsById[scope.hostId]
        let agent = detail?.agents.first(where: { $0.agentId == scope.agentId })
            ?? stagePool.existingStoreUntracked(for: scope)?.agentCard
        let host = detail?.host ?? fleet.hosts.first(where: { $0.hostId == scope.hostId })

        let isActiveScope = activeScope == scope
        let isAwaitingPermission = (agent?.isAwaitingPermission == true)
            || (agent?.activityState == .awaitingPermission)
            || (isActiveScope && composer.isAwaitingDecision)
        let isForegroundRunning = agent?.isForegroundRunning
            ?? (isActiveScope && activeAgentBusy)
        let isPersonalRouter = (agent?.isPersonalRouter == true)
            || (isActiveScope && isActiveSessionPersonalRouter)
        let supportsServerQueue = host?.supportsServerQueue ?? false
        let wantsSteer = steerOverride ?? (composer.deliveryMode == .steer)

        return OrbitMacComposerLogic.resolvePromptDispatchMode(
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            isPersonalRouter: isPersonalRouter,
            supportsServerQueue: supportsServerQueue,
            wantsSteer: wantsSteer
        )
    }

    @discardableResult
    func dispatchPromptToCapturedSession(
        scope: OrbitSessionScopeKey,
        prompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge] = [],
        commandInvocation: FfiSlashCommandInvocation? = nil,
        isBusy: Bool,
        isAwaitingDecision: Bool,
        isPersonalRouter: Bool,
        supportsServerQueue: Bool,
        deliveryBehavior: FfiActiveTurnSendBehavior,
        steerOverride: Bool?,
        core: OrbitMobileCore
    ) async throws -> OrbitMacComposerLogic.OrbitPromptDispatchMode {
        let detail = fleet.hostDetailsById[scope.hostId]
        let liveAgent = detail?.agents.first(where: { $0.agentId == scope.agentId })
            ?? stagePool.existingStoreUntracked(for: scope)?.agentCard
        let liveHost = detail?.host ?? fleet.hosts.first(where: { $0.hostId == scope.hostId })
        let effectiveBusy = liveAgent?.isForegroundRunning ?? isBusy
        let effectiveAwaiting = (liveAgent?.isAwaitingPermission == true)
            || (liveAgent?.activityState == .awaitingPermission)
            || (liveAgent == nil && isAwaitingDecision)
        let effectivePersonal = (liveAgent?.isPersonalRouter == true) || isPersonalRouter
        let effectiveQueueSupport = liveHost?.supportsServerQueue ?? supportsServerQueue
        let wantsSteer = steerOverride ?? (deliveryBehavior == .steer)

        let mode = OrbitMacComposerLogic.resolvePromptDispatchMode(
            isForegroundRunning: effectiveBusy,
            isAwaitingPermission: effectiveAwaiting,
            isPersonalRouter: effectivePersonal,
            supportsServerQueue: effectiveQueueSupport,
            wantsSteer: wantsSteer
        )
        return try await executePromptDispatch(
            mode: mode,
            to: scope,
            prompt: prompt,
            displayPrompt: displayPrompt,
            badges: badges,
            commandInvocation: commandInvocation,
            core: core
        )
    }

    @discardableResult
    func dispatchPromptRespectingActiveTurnBehavior(
        to scope: OrbitSessionScopeKey,
        prompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge] = [],
        commandInvocation: FfiSlashCommandInvocation? = nil,
        steerOverride: Bool? = nil,
        core: OrbitMobileCore
    ) async throws -> OrbitMacComposerLogic.OrbitPromptDispatchMode {
        let canonical = resolvedCanonicalScope(for: scope)
        let mode = resolvePromptDispatchMode(for: canonical, steerOverride: steerOverride)
        return try await executePromptDispatch(
            mode: mode,
            to: canonical,
            prompt: prompt,
            displayPrompt: displayPrompt,
            badges: badges,
            commandInvocation: commandInvocation,
            core: core
        )
    }

    private func executePromptDispatch(
        mode: OrbitMacComposerLogic.OrbitPromptDispatchMode,
        to scope: OrbitSessionScopeKey,
        prompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge],
        commandInvocation: FfiSlashCommandInvocation? = nil,
        core: OrbitMobileCore
    ) async throws -> OrbitMacComposerLogic.OrbitPromptDispatchMode {
        switch mode {
        case .enqueueServer:
            _ = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.enqueuePrompt(
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    prompt: prompt,
                    displayPrompt: displayPrompt,
                    badges: badges,
                    queueId: nil,
                    commandInvocation: commandInvocation
                )
            }
            if session != nil {
                await refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                syncDerivedActiveState()
            }
            return .enqueueServer

        case .steer:
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: prompt,
                        displayPrompt: displayPrompt,
                        badges: badges,
                        behavior: .steer,
                        messageId: UUID().uuidString,
                        commandInvocation: commandInvocation
                    )
                )
            }
            return .steer

        case .sendIdle, .sendQueueFallback:
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: prompt,
                        displayPrompt: displayPrompt,
                        badges: badges,
                        behavior: .queue,
                        messageId: UUID().uuidString,
                        commandInvocation: commandInvocation
                    )
                )
            }
            return mode
        }
    }

    // MARK: - Standalone Slash Commands & New-Draft Creation Helpers

    private func applySlashTargetMode(
        _ nextMode: FfiSessionMode,
        existingScope: OrbitSessionScopeKey?,
        core: OrbitMobileCore
    ) {
        if nextMode == .plan {
            if let scope = existingScope {
                Task { @MainActor [weak self] in
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.setSessionMode(hostId: scope.hostId, agentId: scope.agentId, mode: .plan)
                    }
                    guard let self, self.session != nil else { return }
                    await self.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                    if let stage = self.stagePool.existingStore(for: scope) {
                        await stage.refreshDelta(core: core)
                    }
                    self.syncDerivedActiveState()
                }
            } else {
                draftMode = .plan
                hasHydratedLiveDraftConfig = true
                syncDraftConfigToPeersAndPreferences(modeChanged: true)
            }
        } else {
            selectComposerMode(nextMode, targetScope: existingScope)
        }
    }

    private func clearSubmittedDraftTextOnly(draftKey: String, core: OrbitMobileCore) {
        if composer.activeDraftKey == draftKey {
            composerParity.activeSlashDirective = nil
            composer.text = ""
            composer.schedulePersist(core: core)
        } else if var rec = composer.cachedDraftRecord(forKey: draftKey) {
            rec.text = ""
            rec.slashDirectiveRaw = nil
            composer.restoreDraft(forKey: draftKey, record: rec, core: core)
        }
        publishLiveComposerDraft(forDraftKey: draftKey, text: "", immediate: true)
    }

    private func handleLocalStandaloneSlashCommandSync(
        command: String,
        arguments: String,
        target: SubmissionTarget,
        inspectorScope: OrbitSessionScopeKey?,
        core: OrbitMobileCore
    ) -> PreparedComposerSubmission? {
        let draftKey = target.draftKey
        let hasInspector = (inspectorScope ?? activeInspectorScope) != nil
        let existingScope = target.existingScope.map(resolvedCanonicalScope(for:))

        switch command {
        case "diff":
            if !arguments.isEmpty { return nil }
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            if hasInspector {
                toggleOrOpenInspectorTab(.review)
            } else {
                showToast(OrbitL10n.tr("Connect a host to view Diff Review"), style: .info)
            }
            return .done

        case "files":
            if !arguments.isEmpty { return nil }
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            if hasInspector {
                openInspectorTab(.files)
            } else {
                showToast(OrbitL10n.tr("Connect a host to browse Files"), style: .info)
            }
            return .done

        case "browser":
            if !arguments.isEmpty { return nil }
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            if hasInspector {
                openInspectorTab(.browser)
            } else {
                showToast(OrbitL10n.tr("Connect a host to open Browser"), style: .info)
            }
            return .done

        case "terminal":
            if !arguments.isEmpty { return nil }
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            if hasInspector {
                openInspectorTab(.terminal)
                startTerminalInActiveWorkspace()
            } else {
                showToast(OrbitL10n.tr("Connect a host to open Terminal"), style: .info)
            }
            return .done

        case "settings":
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            requestedSettingsSection = .general
            onOpenSettingsRequested?(.general)
            return .done

        case "export":
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            if let scope = existingScope {
                openExportTranscriptSheet(hostId: scope.hostId, agentId: scope.agentId)
            } else {
                openExportTranscriptSheet()
            }
            return .done

        case "copy":
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            if let scope = existingScope {
                openCopyCodeBlocksSheet(hostId: scope.hostId, agentId: scope.agentId)
            } else {
                openCopyCodeBlocksSheet()
            }
            return .done

        case "new", "clear":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            startNewSessionDraft()
            return .done

        case "fast":
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            let argLower = arguments.lowercased()
            let action: FfiFastModeSlashAction
            if argLower == "on" || argLower == "enable" || argLower == "true" {
                action = .enable
            } else if argLower == "off" || argLower == "disable" || argLower == "false" {
                action = .disable
            } else {
                action = .toggle
            }
            applyFastModeSlashAction(action, targetScope: target)
            return .done

        case "default", "supervised", "ask":
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            applySlashTargetMode(.default, existingScope: existingScope, core: core)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.default)), style: .info)
            return .done

        case "auto":
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            applySlashTargetMode(.auto, existingScope: existingScope, core: core)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.auto)), style: .info)
            return .done

        case "accept-edits", "accept_edits", "edits":
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            applySlashTargetMode(.acceptEdits, existingScope: existingScope, core: core)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.acceptEdits)), style: .info)
            return .done

        case "bypass", "full", "full-access", "full_access":
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            applySlashTargetMode(.fullAccess, existingScope: existingScope, core: core)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.fullAccess)), style: .info)
            return .done

        case "fork":
            if !arguments.isEmpty {
                return nil
            }
            guard let scope = existingScope else {
                showToast(OrbitL10n.tr("Select a conversation to fork"), style: .warning)
                return .done
            }
            clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
            forkScopedSession(scope: scope, upToSeq: nil, worktree: false, core: core)
            return .done

        case "compact":
            if !arguments.isEmpty {
                return nil
            }
            return prepareCompactCommand(target: target, core: core)

        case "plan":
            if arguments.isEmpty && richAttachments(forDraftKey: draftKey).isEmpty {
                clearSubmittedDraftTextOnly(draftKey: draftKey, core: core)
                applySlashTargetMode(.plan, existingScope: existingScope, core: core)
                showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.plan)), style: .info)
                return .done
            }
            return nil

        default:
            return nil
        }
    }

    private func forkScopedSession(
        scope: OrbitSessionScopeKey,
        upToSeq: UInt64?,
        worktree: Bool,
        branch: String? = nil,
        initialPrompt: String? = nil,
        core: OrbitMobileCore
    ) {
        let shouldSwitch = composer.activeDraftKey == OrbitComposerDomainStore.draftKey(
            hostId: scope.hostId,
            agentId: scope.agentId
        ) || activeScope == scope
        Task { @MainActor [weak self] in
            do {
                let result: FfiForkAgentResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.forkAgentRequest(
                        req: FfiForkAgentRequest(
                            hostId: scope.hostId,
                            sourceAgentId: scope.agentId,
                            upToSeq: upToSeq,
                            worktree: worktree,
                            branch: branch,
                            baseRef: nil,
                            title: nil,
                            initialPrompt: initialPrompt
                        )
                    )
                }
                guard let self, self.session != nil else { return }
                await self.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                await self.fleet.refreshSidebar(core: core)
                if shouldSwitch {
                    self.selectSession(hostId: scope.hostId, agentId: result.agent.agentId)
                }
                self.showToast(OrbitL10n.tr("Forked conversation"))
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    private func prepareCompactCommand(target: SubmissionTarget, core: OrbitMobileCore) -> PreparedComposerSubmission {
        guard let scope = target.existingScope.map(resolvedCanonicalScope(for:)) else {
            showToast(OrbitL10n.tr("Select a conversation to compact"), style: .warning)
            return .done
        }
        clearSubmittedDraft(draftKey: target.draftKey, core: core)
        return .compact(scope: scope, core: core)
    }

    private func runCompactCommand(
        scope: OrbitSessionScopeKey,
        focus: String? = nil,
        followUpPrompt: String? = nil,
        core: OrbitMobileCore
    ) async {
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                if focus != nil || followUpPrompt != nil {
                    try core.compactAgentContextWithOptions(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        focus: focus,
                        followUpPrompt: followUpPrompt
                    )
                } else {
                    try core.compactAgentContext(hostId: scope.hostId, agentId: scope.agentId)
                }
            }
            showToast(OrbitL10n.tr("Compacting conversation context…"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    private func prepareStartGoalFromComposer(
        objective: String,
        target: SubmissionTarget,
        core: OrbitMobileCore,
        draftAlreadyCleared: Bool = false
    ) -> PreparedComposerSubmission {
        let trimmed = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(OrbitL10n.tr("Enter an objective after /goal"), style: .warning)
            return .done
        }
        guard let scope = target.existingScope.map(resolvedCanonicalScope(for:)) else {
            showToast(OrbitL10n.tr("Start a conversation before launching an autonomous goal"), style: .warning)
            return .done
        }
        if let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
            composerParity.pendingReplaceGoalRequest = OrbitMacReplaceGoalRequest(
                hostId: scope.hostId,
                agentId: scope.agentId,
                currentGoal: existingGoal,
                newObjective: trimmed
            )
            return .done
        }
        composer.recordSubmittedPrompt("/goal \(trimmed)")
        if !draftAlreadyCleared {
            clearSubmittedDraft(draftKey: target.draftKey, core: core)
        }
        return .startGoal(scope: scope, objective: trimmed)
    }

    @discardableResult
    private func submitNewDraftSession(
        core: OrbitMobileCore,
        snapshot: DraftSubmissionSnapshot,
        wirePrompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge],
        effectiveDirective: OrbitSlashDirectiveKind?,
        modeOverride: FfiSessionMode? = nil,
        commandInvocation: FfiSlashCommandInvocation? = nil
    ) async -> Bool {
        guard let hostId = snapshot.hostId, !hostId.isEmpty else {
            showToast(OrbitL10n.tr("Connect or pair a host first"), style: .warning)
            return false
        }

        let baseCwd = snapshot.cwd.isEmpty ? "~" : snapshot.cwd
        let chosenNestedRepo = snapshot.worktreeRepoPath
        var effectiveCwd = baseCwd
        var extraDirs: [String] = []
        var worktreeBranch: String? = nil

        if snapshot.useWorktree && (snapshot.isDirectGit || chosenNestedRepo != nil) {
            let manualBranch = snapshot.worktreeBranch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !manualBranch.isEmpty {
                worktreeBranch = manualBranch
            } else {
                let seed = displayPrompt
                    ?? effectiveDirective?.rawValue
                    ?? badges.first?.label
                    ?? "task"
                worktreeBranch = OrbitMacComposerParityLogic.slugifyPrefixedBranch(
                    prefix: snapshot.worktreeBranchPrefix,
                    seed: seed
                )
            }
            if !snapshot.isDirectGit, let nestedPath = chosenNestedRepo, !nestedPath.isEmpty {
                effectiveCwd = nestedPath
                if baseCwd != "~" && baseCwd != nestedPath {
                    extraDirs.append(baseCwd)
                }
            }
        }

        let desktop = session?.desktop
        let req = FfiCreateSessionRequest(
            hostId: hostId,
            cwd: effectiveCwd,
            extraDirs: extraDirs,
            provider: snapshot.provider,
            acpAgentId: snapshot.acpAgentId,
            model: snapshot.model,
            effort: snapshot.effort,
            fastMode: snapshot.fastMode,
            mode: modeOverride ?? snapshot.mode,
            initialPrompt: wirePrompt,
            initialDisplayPrompt: displayPrompt,
            initialBadges: badges,
            worktreeBranch: worktreeBranch,
            workspaceId: snapshot.workspaceId,
            handle: nil,
            autoCluster: nil,
            accountSlotId: snapshot.accountSlotId,
            commandInvocation: commandInvocation
        )

        let createdAgentId: String = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            if let desktop {
                return desktop.createSessionWithProfile(req: req, profileId: snapshot.profileId)
            }
            return core.createSession(req: req)
        }
        guard session != nil else { return false }
        guard !createdAgentId.isEmpty else {
            showToast(OrbitL10n.tr("Failed to start new session"), style: .error)
            return false
        }

        let createdScope = OrbitSessionScopeKey(hostId: hostId, agentId: createdAgentId)
        if let draftOverride = draftAccountSlotId(hostId: hostId, provider: snapshot.provider),
           draftOverride == snapshot.accountSlotId {
            setDraftAccountSlot(hostId: hostId, provider: snapshot.provider, slotId: nil)
        }
        let shouldAutoSelect = composer.activeDraftKey == snapshot.draftKey
        let createdCwd = resolvedConversationCwd(hostId: hostId, agentId: createdAgentId) ?? effectiveCwd
        promoteDraftSidePanelScope(hostId: hostId, toAgentId: createdAgentId, newCwd: createdCwd)
        if shouldAutoSelect {
            selectSession(hostId: hostId, agentId: createdAgentId)
        }
        await fleet.refreshSidebar(core: core)
        guard session != nil else { return true }
        let canonicalCreatedScope = resolvedCanonicalScope(for: createdScope)
        if shouldAutoSelect,
           let currentScope = activeScope,
           (currentScope == createdScope || currentScope == canonicalCreatedScope) {
            revealSessionInSidebar(hostId: canonicalCreatedScope.hostId, agentId: canonicalCreatedScope.agentId)
        }
        return true
    }

    func captureSubmittedDraftSnapshot(
        forDraftKey draftKey: String,
        rawText: String,
        activeDirective: OrbitSlashDirectiveKind?,
        inlineMentions: [OrbitComposerInlineMentionRecord],
        richAttachments: [OrbitMacRichAttachment]
    ) -> SubmittedComposerDraftSnapshot {
        let legacy = attachmentsByDraftKey[draftKey] ?? []
        var failedURLs: [String: URL] = [:]
        for item in richAttachments {
            if let url = composerParity.failedUploadSourceURLById[item.id] {
                failedURLs[item.id] = url
            }
        }
        return SubmittedComposerDraftSnapshot(
            draftKey: draftKey,
            text: rawText,
            slashDirective: activeDirective,
            inlineMentions: inlineMentions,
            richAttachments: richAttachments,
            legacyAttachments: legacy,
            failedUploadSourceURLs: failedURLs
        )
    }

    func restoreSubmittedDraftSnapshot(
        _ snapshot: SubmittedComposerDraftSnapshot,
        toDraftKey explicitDraftKey: String? = nil,
        core: OrbitMobileCore? = nil
    ) {
        let key = (explicitDraftKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? explicitDraftKey!.trimmingCharacters(in: .whitespacesAndNewlines)
            : snapshot.draftKey
        guard !key.isEmpty else { return }

        let isActive = (composer.activeDraftKey == key)
        let existingRecord = isActive ? nil : composer.cachedDraftRecord(forKey: key)

        let currentText = isActive ? composer.text : (existingRecord?.text ?? "")
        let mergedText: String = {
            if snapshot.text.isEmpty { return currentText }
            if currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return snapshot.text
            }
            return "\(snapshot.text)\n\n\(currentText)"
        }()

        let currentDirective: OrbitSlashDirectiveKind? = isActive
            ? activeComposerSlashDirective
            : OrbitSlashDirectiveKind.parse(existingRecord?.slashDirectiveRaw)
        let mergedDirective = currentDirective ?? snapshot.slashDirective

        let currentMentions = OrbitComposerInlineMentionRecord.decodeArray(
            from: isActive ? composer.inlineMentionsJson : existingRecord?.inlineMentionsJson
        )
        var seenMentionTokens = Set<String>()
        var mergedMentions: [OrbitComposerInlineMentionRecord] = []
        for item in snapshot.inlineMentions + currentMentions {
            if seenMentionTokens.insert(item.token).inserted {
                mergedMentions.append(item)
            }
        }
        let mergedMentionsJson = OrbitComposerInlineMentionRecord.encodeArray(mergedMentions)

        let currentRich = richAttachments(forDraftKey: key)
        var seenRichIds = Set<String>()
        var mergedRich: [OrbitMacRichAttachment] = []
        for item in snapshot.richAttachments + currentRich {
            if seenRichIds.insert(item.id).inserted {
                mergedRich.append(item)
            }
        }

        let currentLegacy = attachmentsByDraftKey[key] ?? []
        var seenLegacyIds = Set<String>()
        var mergedLegacy: [OrbitMacComposerAttachment] = []
        for item in snapshot.legacyAttachments + currentLegacy {
            if seenLegacyIds.insert(item.id).inserted {
                mergedLegacy.append(item)
            }
        }

        composerParity.draftEpochByKey[key] = (composerParity.draftEpochByKey[key] ?? 0) &+ 1
        composerParity.dirtyRichAttachmentDraftKeys.remove(key)
        if mergedRich.isEmpty {
            composerParity.richAttachmentsByDraftKey.removeValue(forKey: key)
        } else {
            composerParity.richAttachmentsByDraftKey[key] = mergedRich
        }
        if mergedLegacy.isEmpty {
            attachmentsByDraftKey.removeValue(forKey: key)
        } else {
            attachmentsByDraftKey[key] = mergedLegacy
        }
        for (id, url) in snapshot.failedUploadSourceURLs {
            composerParity.failedUploadSourceURLById[id] = url
        }
        if isActive {
            composerParity.activeSlashDirective = mergedDirective
        }

        let encodedAttachments = encodedRichAttachmentDraftPayloads(from: mergedRich)
        let existingSideQuestion = isActive ? composer.sideQuestionDraft : existingRecord?.sideQuestionDraft
        let restoredRecord = OrbitComposerDraftRecord(
            text: mergedText,
            deliveryMode: composer.deliveryMode,
            slashDirectiveRaw: mergedDirective?.rawValue,
            inlineMentionsJson: mergedMentionsJson,
            pastedAttachmentsJson: encodedAttachments.pastesJson,
            diffQuotesJson: encodedAttachments.quotesJson,
            attachmentsJson: encodedAttachments.attachmentsJson,
            sideQuestionDraft: existingSideQuestion
        )
        composer.restoreDraft(forKey: key, record: restoredRecord, core: core)
        publishLiveComposerDraft(forDraftKey: key, text: mergedText, immediate: true)
    }

    func clearSubmittedDraft(draftKey: String, core: OrbitMobileCore) {
        if composer.activeDraftKey == draftKey {
            composerParity.activeSlashDirective = nil
        }
        clearRichAttachmentsInMemory(forDraftKey: draftKey)
        composerParity.dirtyRichAttachmentDraftKeys.remove(draftKey)
        composer.clearDraft(forKey: draftKey, core: core)
        publishLiveComposerDraft(forDraftKey: draftKey, text: "", immediate: true)
    }
}
