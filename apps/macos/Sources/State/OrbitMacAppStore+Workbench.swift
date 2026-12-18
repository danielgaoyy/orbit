import Foundation

// MARK: - Phase 3 Workbench Store Actions (Editor/LSP/FIM, Git Review, Terminal, Subagent, /btw, Board, Scripts, Artifacts)

public struct OrbitSideQuestionMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let isUser: Bool
    public var text: String

    public init(id: String = UUID().uuidString, isUser: Bool, text: String) {
        self.id = id
        self.isUser = isUser
        self.text = text
    }
}

public enum OrbitFileSaveOutcome: Equatable, Sendable {
    case saved(etag: String)
    case conflict(message: String)
    case failed(message: String)
}

extension OrbitMacAppStore {
    public var desktopBridge: OrbitDesktopCore? {
        session?.desktop
    }

    public var activeWorkspaceId: String? {
        activeAgent?.workspaceId
    }

    // MARK: - Code Editor / LSP / FIM

    public func writeWorkspaceFile(
        path: String,
        content: String,
        expectedEtag: String?
    ) async -> OrbitFileSaveOutcome {
        guard let core = session?.core, let hostId = fleet.selectedHostId else {
            return .failed(message: OrbitL10n.tr("Connect a host first"))
        }
        let cwd = activeCwd
        do {
            let result: FfiWorkspaceFileWriteResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.writeWorkspaceFile(
                    req: FfiWriteWorkspaceFileRequest(
                        hostId: hostId,
                        cwd: cwd,
                        path: path,
                        content: content,
                        expectedEtag: expectedEtag,
                        force: expectedEtag == nil
                    )
                )
            }
            if result.conflict != nil {
                return .conflict(message: OrbitL10n.tr("File changed on disk since last load (ETag mismatch)."))
            }
            showToast("\(OrbitL10n.tr("Saved")) \(OrbitPathLogic.basename(path))")
            return .saved(etag: result.etag)
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }

    public func fetchLspDiagnostics(path: String) async -> [OrbitEditorDiagnostic] {
        guard let desktop = session?.desktop, let hostId = fleet.selectedHostId else { return [] }
        let cwd = activeCwd
        let json: String? = await OrbitCoreExecutor.shared.run(lane: .utility) {
            try? desktop.lspGetDiagnosticsJson(hostId: hostId, cwd: cwd, path: path)
        }
        guard let json else { return [] }
        return OrbitEditorDiagnostic.parse(fromLspJson: json)
    }

    public func requestFimPrediction(
        path: String,
        content: String,
        line: Int,
        column: Int
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = fleet.selectedHostId else { return nil }
        let cwd = activeCwd
        let payload: [String: Any] = [
            "cwd": cwd,
            "path": path,
            "content": content,
            "line": max(0, line - 1),
            "column": max(0, column - 1),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let inputJson = String(data: data, encoding: .utf8) else {
            return nil
        }
        let responseJson: String? = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            try? desktop.predictInlineEditJson(hostId: hostId, inputJson: inputJson)
        }
        guard let responseJson else { return nil }
        return OrbitFimResponseParser.extractCompletionText(fromJson: responseJson)
    }

    // MARK: - Full Git Review (Staged/Unstaged, Stage, Discard, Commit, Stash, Conflicts, PR Patrol)

    public func refreshGitReview(staged: Bool) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let cwd = activeCwd
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchGitStatus(hostId: hostId, cwd: cwd)
            core.fetchGitDiff(hostId: hostId, cwd: cwd, path: nil, staged: staged)
        }
        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReviewForMode(hostId: hostId, cwd: cwd, path: nil, staged: staged)
        }
        if fleet.selectedHostId == hostId {
            activeGitReview = review
        }
    }

    public func refreshGitStashesAndConflicts() async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let cwd = activeCwd
        let stashes: [GitStashEntry] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? core.gitStashList(hostId: hostId, cwd: cwd).entries) ?? []
        }
        let conflicts: [GitConflictFile] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? core.gitConflicts(hostId: hostId, cwd: cwd).files) ?? []
        }
        if fleet.selectedHostId == hostId {
            activeGitStashes = stashes
            activeGitConflicts = conflicts
        }
    }

    public func stageGitPaths(_ paths: [String], all: Bool) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.gitStagePaths(hostId: hostId, cwd: cwd, paths: paths, all: all)
            }
            showToast(all ? OrbitL10n.tr("Staged all changes") : OrbitL10n.tr("Staged file"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func discardGitPaths(_ paths: [String]) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.gitDiscardFiles(hostId: hostId, cwd: cwd, paths: paths, includeUntracked: false)
            }
            showToast(OrbitL10n.tr("Discarded changes"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func generateGitCommitMessage() async -> String? {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return nil }
        let cwd = activeCwd
        do {
            let generated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitGenerateCommitMessage(hostId: hostId, cwd: cwd)
            }
            return generated.message
        } catch {
            showToast(error.localizedDescription)
            return nil
        }
    }

    public func commitStagedChanges(message: String) async -> Bool {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return false }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.gitCommit(hostId: hostId, cwd: cwd, message: message, amend: false)
            }
            showToast(OrbitL10n.tr("Committed staged changes"))
            return true
        } catch {
            showToast(error.localizedDescription)
            return false
        }
    }

    public func popGitStash(_ entry: GitStashEntry) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.gitStashPop(hostId: hostId, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
            }
            showToast("\(OrbitL10n.tr("Popped")) \(entry.stashRef)")
            await refreshGitStashesAndConflicts()
            await refreshGitReview(staged: false)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func runPrPatrolOnActiveRepo() async {
        guard let desktop = session?.desktop, let hostId = fleet.selectedHostId else { return }
        let cwd = activeCwd
        showToast(OrbitL10n.tr("Running Orbit PR Patrol…"))
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.runPrPatrolJson(
                    hostId: hostId,
                    cwd: cwd,
                    baseRef: nil,
                    headRef: nil,
                    prNumber: nil,
                    postGithubComments: false
                )
            }
            showToast(OrbitL10n.tr("PR Patrol completed"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    // MARK: - Detached Terminal Control

    public func startTerminalInActiveWorkspace(slot: UInt8 = 1) {
        guard let core = session?.core, let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
            showToast(OrbitL10n.tr("Connect a host first"))
            return
        }
        let cwd = activeCwd
        activeTerminalId = "slot-\(slot)"
        Task { @MainActor in
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.startTerminalSlot(hostId: hostId, cwd: cwd, cols: 110, rows: 32, slot: slot)
            }
        }
    }

    // MARK: - Subagent & Peer Split Helpers

    public func hydrateAuxStageStore(scope: OrbitSessionScopeKey) async {
        guard let core = session?.core, scope.isValid else { return }
        let store = stagePool.store(for: scope)
        await store.refreshDelta(core: core)
    }

    public func sendDirectMessage(to scope: OrbitSessionScopeKey, prompt: String) async {
        guard let core = session?.core, scope.isValid else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: prompt,
                        displayPrompt: prompt,
                        badges: [],
                        behavior: .steer,
                        messageId: UUID().uuidString
                    )
                )
            }
        } catch {
            showToast(error.localizedDescription)
        }
    }

    // MARK: - `/btw` Side Question

    public func askSideQuestion(_ question: String) {
        guard let core = session?.core,
              let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
            showToast(OrbitL10n.tr("Connect a host first"))
            return
        }
        let agentId = activeScope?.agentId
        let cwd = activeCwd
        let provider = activeAgent?.provider ?? draftProvider
        let model = activeAgent?.model
        let assistantId = UUID().uuidString

        sideQuestionMessages.append(OrbitSideQuestionMessage(isUser: true, text: question))
        sideQuestionMessages.append(OrbitSideQuestionMessage(id: assistantId, isUser: false, text: ""))
        isSideQuestionStreaming = true

        let adapter = OrbitSideQuestionStreamAdapter { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch event {
                case let .delta(_, textDelta):
                    if let idx = self.sideQuestionMessages.firstIndex(where: { $0.id == assistantId }) {
                        self.sideQuestionMessages[idx].text.append(textDelta)
                    }
                case let .done(_, fullText, error, _):
                    if let idx = self.sideQuestionMessages.firstIndex(where: { $0.id == assistantId }) {
                        if let error, !error.isEmpty {
                            self.sideQuestionMessages[idx].text = error
                        } else if !fullText.isEmpty {
                            self.sideQuestionMessages[idx].text = fullText
                        }
                    }
                    self.isSideQuestionStreaming = false
                    self.activeSideQuestionRequestId = nil
                case .rich:
                    break
                }
            }
        }

        Task { @MainActor [weak self] in
            let context: String = await OrbitCoreExecutor.shared.run(lane: .utility) {
                guard let agentId else { return "" }
                return core.buildSideQuestionContext(hostId: hostId, agentId: agentId, maxChars: 6_000)
            }
            do {
                let reqId = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                    try core.askSideQuestion(
                        req: FfiAskSideQuestionRequest(
                            hostId: hostId,
                            agentId: agentId,
                            cwd: cwd,
                            provider: provider,
                            acpAgentId: nil,
                            model: model,
                            effort: nil,
                            fastMode: nil,
                            question: question,
                            contextSummary: context,
                            forceFreshFork: false,
                            entryId: assistantId
                        ),
                        listener: adapter
                    )
                }
                self?.activeSideQuestionRequestId = reqId
            } catch {
                self?.isSideQuestionStreaming = false
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func cancelActiveSideQuestion() {
        guard let core = session?.core,
              let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId,
              let reqId = activeSideQuestionRequestId else { return }
        Task { @MainActor [weak self] in
            _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.cancelSideQuestion(hostId: hostId, requestId: reqId)
            }
            self?.isSideQuestionStreaming = false
            self?.activeSideQuestionRequestId = nil
        }
    }

    public func resetSideQuestion() {
        sideQuestionMessages = []
        isSideQuestionStreaming = false
        guard let core = session?.core,
              let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else { return }
        let agentId = activeScope?.agentId
        let cwd = activeCwd
        Task { @MainActor in
            _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.resetSideQuestionThread(hostId: hostId, agentId: agentId, cwd: cwd, clearHistory: true)
            }
        }
    }

    // MARK: - Workspace Board, Scripts & Artifacts

    public func refreshWorkspaceBoard() async {
        guard let core = session?.core,
              let hostId = fleet.selectedHostId,
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        let snapshot = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        if fleet.selectedHostId == hostId {
            activeWorkspaceBoard = snapshot
        }
    }

    @discardableResult
    public func saveWorkspaceBoardCas(content: String) async -> Bool {
        guard let core = session?.core,
              let hostId = fleet.selectedHostId,
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return false }
        let expectedRev = activeWorkspaceBoard?.revision
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.updateWorkspaceBoardCas(
                    req: FfiUpdateWorkspaceBoardCasRequest(
                        hostId: hostId,
                        workspaceId: workspaceId,
                        content: content,
                        section: nil,
                        expectedRevision: expectedRev,
                        updatedBy: "macos-user"
                    )
                )
            }
            activeWorkspaceBoard = outcome.board
            if outcome.conflict {
                showToast(OrbitL10n.tr("BOARD.md conflict — review changes before retrying"))
                return false
            } else {
                showToast(OrbitL10n.tr("Updated BOARD.md"))
                return true
            }
        } catch {
            showToast(error.localizedDescription)
            return false
        }
    }

    public func refreshWorkspaceScripts() async {
        guard let core = session?.core,
              let hostId = fleet.selectedHostId,
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        let scripts: [FfiWorkspaceScriptInfo] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            (try? core.fetchWorkspaceScriptsConfirmed(hostId: hostId, workspaceId: workspaceId)) ?? []
        }
        if fleet.selectedHostId == hostId {
            activeWorkspaceScripts = scripts
        }
    }

    public func startWorkspaceScript(name: String) {
        guard let core = session?.core,
              let hostId = fleet.selectedHostId,
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                    try core.startWorkspaceScript(hostId: hostId, workspaceId: workspaceId, scriptName: name)
                }
                self?.showToast("\(OrbitL10n.tr("Started")) \(name)")
                await self?.refreshWorkspaceScripts()
            } catch {
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func stopWorkspaceScript(name: String) {
        guard let core = session?.core,
              let hostId = fleet.selectedHostId,
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                    try core.stopWorkspaceScript(hostId: hostId, workspaceId: workspaceId, scriptName: name)
                }
                self?.showToast("\(OrbitL10n.tr("Stopped")) \(name)")
                await self?.refreshWorkspaceScripts()
            } catch {
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func refreshArtifacts() async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let wsId = activeWorkspaceId
        let agId = activeScope?.agentId
        let items: [FfiArtifactSummary] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            (try? core.listArtifacts(hostId: hostId, workspaceId: wsId, agentId: agId)) ?? []
        }
        if fleet.selectedHostId == hostId {
            activeArtifacts = items
        }
    }

    public func loadArtifactDetail(artifactId: String) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let detail: FfiArtifactDetail? = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            try? core.getArtifact(hostId: hostId, artifactId: artifactId, version: nil)
        }
        if fleet.selectedHostId == hostId {
            activeArtifactDetail = detail
        }
    }
}
