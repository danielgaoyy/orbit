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
                draftKey: resolvedDraftKey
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

    public func submitComposerWithDirective(
        directive: OrbitSlashDirectiveKind?,
        steerOverride: Bool?
    ) async {
        let draftKey = composer.activeDraftKey
        guard !draftKey.isEmpty,
              let core = session?.core,
              !composerParity.inFlightSubmitKeys.contains(draftKey) else {
            return
        }

        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: draftKey)
        let currentAttachments = richAttachments(forDraftKey: draftKey)
        if currentAttachments.contains(where: \.isUploading) {
            showToast(OrbitL10n.tr("Waiting for attachments to finish uploading…"), style: .info)
            return
        }
        if let failedAttachment = currentAttachments.first(where: { $0.errorMessage != nil }) {
            showToast(
                OrbitL10n.fmt("Remove or retry failed attachment %@", failedAttachment.displayName),
                style: .warning
            )
            return
        }

        // Capture immutable submission target & draft payload synchronously BEFORE the first `await`!
        let capturedTarget = captureCurrentSubmissionTarget(draftKey: draftKey)
        let capturedInspectorScope = activeInspectorScope
        let rawText = composer.text
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeDirective = directive ?? activeComposerSlashDirective
        let inlineMentions = OrbitComposerInlineMentionRecord.decodeArray(from: composer.inlineMentionsJson)

        // 1. Standalone immediate local UI & mode slash commands (when no directive chip is active).
        if activeDirective == nil,
           let parsedCmd = OrbitMacComposerParityLogic.parseSlashStandaloneCommand(trimmed) {
            if await handleLocalStandaloneSlashCommand(
                command: parsedCmd.command,
                arguments: parsedCmd.arguments,
                target: capturedTarget,
                inspectorScope: capturedInspectorScope,
                core: core
            ) {
                return
            }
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
            return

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
            return

        case .goalClear:
            clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
            if let scope = capturedTarget.existingScope.map(resolvedCanonicalScope(for:)),
               let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                await cancelGoal(hostId: scope.hostId, goalId: existingGoal.goalId)
            } else {
                showToast(OrbitL10n.tr("No active autonomous goal to cancel"), style: .info)
            }
            return

        case .goalEdit:
            clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
            if let scope = capturedTarget.existingScope.map(resolvedCanonicalScope(for:)),
               let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                ui.editGoalRequest = OrbitMacEditGoalRequest(hostId: scope.hostId, goal: existingGoal)
            } else {
                showToast(OrbitL10n.tr("No active autonomous goal to edit"), style: .info)
            }
            return

        case let .prompt(resolvedDirective):
            if resolvedDirective == .compact {
                await executeCompactCommand(target: capturedTarget, core: core)
                return
            }
            if resolvedDirective == .goal || (resolvedDirective == nil && trimmed.lowercased().hasPrefix("/goal ")) {
                let objectiveText: String = {
                    if resolvedDirective == .goal {
                        return trimmed
                    }
                    return String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                }()
                await handleStartGoalFromComposer(objective: objectiveText, target: capturedTarget, core: core)
                return
            }

            // 3. Full Rust `core.composePrompt` pipeline routed strictly to `capturedTarget`.
            let effectiveDirective = resolvedDirective
            let canSendEmpty = effectiveDirective?.allowsEmptySubmission == true
            guard !trimmed.isEmpty || !currentAttachments.isEmpty || canSendEmpty else {
                return
            }

            composerParity.inFlightSubmitKeys.insert(capturedTarget.draftKey)
            defer {
                composerParity.inFlightSubmitKeys.remove(capturedTarget.draftKey)
                if let existing = capturedTarget.existingScope {
                    let canonical = resolvedCanonicalScope(for: existing)
                    composerParity.inFlightSubmitKeys.remove(
                        OrbitComposerDomainStore.draftKey(hostId: canonical.hostId, agentId: canonical.agentId)
                    )
                }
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

            let composed: FfiComposedPrompt = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.composePrompt(req: composeReq)
            }
            guard session != nil else { return }

            if composed.isCompact {
                await executeCompactCommand(target: capturedTarget, core: core)
                return
            }
            if composed.isBtw {
                let q = composed.btwQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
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
                        let aid = capturedTarget.existingScope.map { resolvedCanonicalScope(for: $0).agentId } ?? ""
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
                guard let scope = capturedTarget.existingScope.map(resolvedCanonicalScope(for:)) else {
                    showToast(OrbitL10n.tr("Select a conversation to fork"), style: .warning)
                    return
                }
                clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
                forkScopedSession(scope: scope, upToSeq: nil, worktree: composed.forkWorktree, core: core)
                return
            }
            if let fastAction = composed.fastModeAction {
                clearSubmittedDraft(draftKey: capturedTarget.draftKey, core: core)
                applyFastModeSlashAction(fastAction, targetScope: capturedTarget)
                return
            }
            if composed.effectiveDirective == .goal {
                let obj = composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                await handleStartGoalFromComposer(objective: obj, target: capturedTarget, core: core)
                return
            }

            let skillPrefix = mapped.skillSlugs.isEmpty
                ? ""
                : mapped.skillSlugs.map { "Use skill /\($0)." }.joined(separator: "\n")
            let wirePrompt: String = {
                if skillPrefix.isEmpty { return composed.wirePrompt }
                return composed.wirePrompt.isEmpty ? skillPrefix : "\(skillPrefix)\n\n\(composed.wirePrompt)"
            }()
            let finalBadges = composed.badges + mapped.skillBadges
            let displayPrompt = composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !composed.isEmpty || !skillPrefix.isEmpty || !finalBadges.isEmpty else {
                return
            }

            let historyEntry = displayPrompt.isEmpty ? trimmed : displayPrompt
            if !historyEntry.isEmpty {
                composer.recordSubmittedPrompt(historyEntry)
            }

            // Strictly dispatch to the synchronously captured `SubmissionTarget`!
            switch capturedTarget {
            case let .newDraft(snapshot):
                await submitNewDraftSession(
                    core: core,
                    snapshot: snapshot,
                    wirePrompt: wirePrompt,
                    displayPrompt: displayPrompt.isEmpty ? nil : displayPrompt,
                    badges: finalBadges,
                    effectiveDirective: effectiveDirective
                )

            case let .existingSession(scope, _, capturedDraftKey, _, isBusy, isAwaitingDecision, isPersonalRouter, supportsServerQueue, deliveryBehavior):
                let canonicalScope = resolvedCanonicalScope(for: scope)
                do {
                    let dispatchMode = try await dispatchPromptToCapturedSession(
                        scope: canonicalScope,
                        prompt: wirePrompt,
                        displayPrompt: displayPrompt.isEmpty ? nil : displayPrompt,
                        badges: finalBadges,
                        isBusy: isBusy,
                        isAwaitingDecision: isAwaitingDecision,
                        isPersonalRouter: isPersonalRouter,
                        supportsServerQueue: supportsServerQueue,
                        deliveryBehavior: deliveryBehavior,
                        steerOverride: steerOverride,
                        core: core
                    )
                    clearSubmittedDraft(draftKey: capturedDraftKey, core: core)
                    if activeScope == canonicalScope && dispatchMode != .enqueueServer {
                        stageScrollToBottomNonce &+= 1
                    }
                } catch {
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
            core: core
        )
    }

    @discardableResult
    func dispatchPromptRespectingActiveTurnBehavior(
        to scope: OrbitSessionScopeKey,
        prompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge] = [],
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
            core: core
        )
    }

    private func executePromptDispatch(
        mode: OrbitMacComposerLogic.OrbitPromptDispatchMode,
        to scope: OrbitSessionScopeKey,
        prompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge],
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
                    queueId: nil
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
                        messageId: UUID().uuidString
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
                        messageId: UUID().uuidString
                    )
                )
            }
            return mode
        }
    }

    // MARK: - Standalone Slash Commands & New-Draft Creation Helpers

    private func handleLocalStandaloneSlashCommand(
        command: String,
        arguments: String,
        target: SubmissionTarget,
        inspectorScope: OrbitSessionScopeKey?,
        core: OrbitMobileCore
    ) async -> Bool {
        let draftKey = target.draftKey
        let hasInspector = (inspectorScope ?? activeInspectorScope) != nil

        switch command {
        case "diff":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if hasInspector {
                toggleOrOpenInspectorTab(.review)
            } else {
                showToast(OrbitL10n.tr("Connect a host to view Diff Review"), style: .info)
            }
            return true

        case "files":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if hasInspector {
                openInspectorTab(.files)
            } else {
                showToast(OrbitL10n.tr("Connect a host to browse Files"), style: .info)
            }
            return true

        case "browser":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if hasInspector {
                openInspectorTab(.browser)
            } else {
                showToast(OrbitL10n.tr("Connect a host to open Browser"), style: .info)
            }
            return true

        case "terminal":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if hasInspector {
                openInspectorTab(.terminal)
                startTerminalInActiveWorkspace()
            } else {
                showToast(OrbitL10n.tr("Connect a host to open Terminal"), style: .info)
            }
            return true

        case "settings":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            requestedSettingsSection = .general
            onOpenSettingsRequested?(.general)
            return true

        case "export":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if let scope = target.existingScope.map(resolvedCanonicalScope(for:)) {
                openExportTranscriptSheet(hostId: scope.hostId, agentId: scope.agentId)
            } else {
                openExportTranscriptSheet()
            }
            return true

        case "copy":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if let scope = target.existingScope.map(resolvedCanonicalScope(for:)) {
                openCopyCodeBlocksSheet(hostId: scope.hostId, agentId: scope.agentId)
            } else {
                openCopyCodeBlocksSheet()
            }
            return true

        case "new":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            startNewSessionDraft()
            return true

        case "fast":
            clearSubmittedDraft(draftKey: draftKey, core: core)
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
            return true

        case "default", "supervised", "ask":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            selectComposerMode(.default)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.default)), style: .info)
            return true

        case "auto":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            selectComposerMode(.auto)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.auto)), style: .info)
            return true

        case "accept-edits", "accept_edits", "edits":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            selectComposerMode(.acceptEdits)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.acceptEdits)), style: .info)
            return true

        case "bypass", "full", "full-access", "full_access":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            selectComposerMode(.fullAccess)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.fullAccess)), style: .info)
            return true

        case "fork":
            guard let scope = target.existingScope.map(resolvedCanonicalScope(for:)) else {
                showToast(OrbitL10n.tr("Select a conversation to fork"), style: .warning)
                return true
            }
            clearSubmittedDraft(draftKey: draftKey, core: core)
            let wantsWorktree = arguments.lowercased().contains("worktree")
            forkScopedSession(scope: scope, upToSeq: nil, worktree: wantsWorktree, core: core)
            return true

        case "compact":
            await executeCompactCommand(target: target, core: core)
            return true

        case "plan":
            if arguments.isEmpty && richAttachments(forDraftKey: draftKey).isEmpty {
                if composer.activeDraftKey == draftKey {
                    composer.text = ""
                    setComposerSlashDirective(.plan)
                }
                return true
            }
            return false

        default:
            return false
        }
    }

    private func forkScopedSession(
        scope: OrbitSessionScopeKey,
        upToSeq: UInt64?,
        worktree: Bool,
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
                            branch: nil,
                            baseRef: nil,
                            title: nil,
                            initialPrompt: nil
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

    private func executeCompactCommand(target: SubmissionTarget, core: OrbitMobileCore) async {
        guard let scope = target.existingScope.map(resolvedCanonicalScope(for:)) else {
            showToast(OrbitL10n.tr("Select a conversation to compact"), style: .warning)
            return
        }
        clearSubmittedDraft(draftKey: target.draftKey, core: core)
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.compactAgentContext(hostId: scope.hostId, agentId: scope.agentId)
            }
            showToast(OrbitL10n.tr("Compacting conversation context…"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    private func handleStartGoalFromComposer(
        objective: String,
        target: SubmissionTarget,
        core: OrbitMobileCore
    ) async {
        let trimmed = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(OrbitL10n.tr("Enter an objective after /goal"), style: .warning)
            return
        }
        guard let scope = target.existingScope.map(resolvedCanonicalScope(for:)) else {
            showToast(OrbitL10n.tr("Start a conversation before launching an autonomous goal"), style: .warning)
            return
        }
        if let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
            composerParity.pendingReplaceGoalRequest = OrbitMacReplaceGoalRequest(
                hostId: scope.hostId,
                agentId: scope.agentId,
                currentGoal: existingGoal,
                newObjective: trimmed
            )
            return
        }
        composer.recordSubmittedPrompt("/goal \(trimmed)")
        clearSubmittedDraft(draftKey: target.draftKey, core: core)
        await startAutonomousGoal(
            hostId: scope.hostId,
            agentId: scope.agentId,
            objective: trimmed,
            verifyCommand: nil,
            maxIterations: 25,
            maxDurationSecs: 3_600,
            criteria: [],
            replaceExisting: false
        )
    }

    private func submitNewDraftSession(
        core: OrbitMobileCore,
        snapshot: DraftSubmissionSnapshot,
        wirePrompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge],
        effectiveDirective: OrbitSlashDirectiveKind?
    ) async {
        guard let hostId = snapshot.hostId, !hostId.isEmpty else {
            showToast(OrbitL10n.tr("Connect or pair a host first"), style: .warning)
            return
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
            mode: snapshot.mode,
            initialPrompt: wirePrompt,
            initialDisplayPrompt: displayPrompt,
            initialBadges: badges,
            worktreeBranch: worktreeBranch,
            workspaceId: snapshot.workspaceId,
            handle: nil,
            autoCluster: nil,
            accountSlotId: nil
        )

        let createdAgentId: String = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            if let desktop {
                return desktop.createSessionWithProfile(req: req, profileId: snapshot.profileId)
            }
            return core.createSession(req: req)
        }
        guard session != nil else { return }
        guard !createdAgentId.isEmpty else {
            showToast(OrbitL10n.tr("Failed to start new session"), style: .error)
            return
        }

        let createdScope = OrbitSessionScopeKey(hostId: hostId, agentId: createdAgentId)
        let shouldAutoSelect = composer.activeDraftKey == snapshot.draftKey
        clearSubmittedDraft(draftKey: snapshot.draftKey, core: core)
        let createdCwd = resolvedConversationCwd(hostId: hostId, agentId: createdAgentId) ?? effectiveCwd
        promoteDraftSidePanelScope(hostId: hostId, toAgentId: createdAgentId, newCwd: createdCwd)
        if shouldAutoSelect {
            selectSession(hostId: hostId, agentId: createdAgentId)
        }
        await fleet.refreshSidebar(core: core)
        guard session != nil else { return }
        let canonicalCreatedScope = resolvedCanonicalScope(for: createdScope)
        if shouldAutoSelect,
           let currentScope = activeScope,
           (currentScope == createdScope || currentScope == canonicalCreatedScope) {
            revealSessionInSidebar(hostId: canonicalCreatedScope.hostId, agentId: canonicalCreatedScope.agentId)
        }
    }

    func clearSubmittedDraft(draftKey: String, core: OrbitMobileCore) {
        if composer.activeDraftKey == draftKey {
            composerParity.activeSlashDirective = nil
        }
        composer.clearDraft(forKey: draftKey, core: core)
        publishLiveComposerDraft(forDraftKey: draftKey, text: "", immediate: true)
        clearRichAttachments(forDraftKey: draftKey)
        composerParity.dirtyRichAttachmentDraftKeys.remove(draftKey)
    }
}
