import Foundation
import SwiftUI

// MARK: - Workspace File Viewer, Checkpoint Rewind & Side Question (/btw) Streaming

extension OrbitIosStore {

    // MARK: - Workspace File Viewer & Quote

    public func loadWorkspaceFile(path: String, forceRefresh: Bool = false) {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let cwd = activeCwd
        let cacheKey = "\(hid)::\(cwd)::\(path)"
        activeWorkspaceFilePath = path
        if !forceRefresh, workspaceFileCache[cacheKey] != nil {
            workspaceFileLoadingPath = nil
            workspaceFileError = nil
            return
        }
        workspaceFileLoadEpoch &+= 1
        let capturedLoadEpoch = workspaceFileLoadEpoch
        let capturedHostEpoch = hostSelectionEpoch
        workspaceFileLoadingPath = path
        workspaceFileError = nil
        Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                let file: FfiWorkspaceFile = try await self.runOnCoreRpcQueue {
                    try coreRef.readWorkspaceFile(hostId: hid, cwd: cwd, path: path)
                }
                guard self.core === coreRef,
                      self.hosts.contains(where: { $0.hostId == hid }) else {
                    return
                }
                if self.workspaceFileCache.count >= 30,
                   !self.workspaceFileCacheOrder.isEmpty {
                    let evicted = self.workspaceFileCacheOrder.removeFirst()
                    if evicted != cacheKey {
                        self.workspaceFileCache.removeValue(forKey: evicted)
                    }
                }
                self.workspaceFileCacheOrder.removeAll(where: { $0 == cacheKey })
                self.workspaceFileCacheOrder.append(cacheKey)
                self.workspaceFileCache[cacheKey] = file
                guard self.hostSelectionEpoch == capturedHostEpoch,
                      self.workspaceFileLoadEpoch == capturedLoadEpoch,
                      self.selectedHostId == hid,
                      OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd),
                      self.activeWorkspaceFilePath == path else {
                    return
                }
                if self.workspaceFileLoadingPath == path {
                    self.workspaceFileLoadingPath = nil
                }
            } catch {
                guard let self,
                      self.core === coreRef,
                      self.hostSelectionEpoch == capturedHostEpoch,
                      self.workspaceFileLoadEpoch == capturedLoadEpoch,
                      self.selectedHostId == hid,
                      OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd),
                      self.activeWorkspaceFilePath == path else {
                    return
                }
                if self.workspaceFileLoadingPath == path {
                    self.workspaceFileLoadingPath = nil
                }
                if case let FfiOrbitError.Core(detail) = error {
                    self.workspaceFileError = detail
                } else {
                    self.workspaceFileError = OrbitErrorFormatter.humanize(error)
                }
            }
        }
    }

    public func cachedWorkspaceFile(path: String) -> FfiWorkspaceFile? {
        guard let hid = selectedHostId else { return nil }
        return workspaceFileCache["\(hid)::\(activeCwd)::\(path)"]
    }

    public func quoteFileLine(path: String, lineNumber: UInt32, content: String) {
        let snippetId = "\(path):\(lineNumber):\(content.hashValue)"
        guard !quotedDiffSnippets.contains(where: { $0.id == snippetId }) else {
            showToast(OrbitL10n.tr("Line already quoted"))
            return
        }
        let snippet = QuotedDiffSnippet(
            id: snippetId,
            path: path,
            lineNumber: lineNumber,
            kind: .context,
            content: content
        )
        quotedDiffSnippets.append(snippet)
        hapticLight()
        showToast(OrbitL10n.fmt("Quoted %@", snippet.chipLabel))
    }

    public func attachWorkspaceFileToComposer(_ path: String) {
        let item = ComposerContextItem.file(path: path)
        if !attachedContexts.contains(item) {
            attachedContexts.append(item)
        }
        hapticLight()
        showToast(OrbitL10n.fmt("Attached @%@", OrbitFormatters.shortPath(path)))
    }

    // MARK: - Checkpoint Rewind

    public func rewindAgent(
        toBeforeSeq seq: UInt64,
        restoreFiles: Bool,
        hostId: String? = nil,
        agentId: String? = nil
    ) {
        let explicitHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitAgent = agentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hid = (explicitHost?.isEmpty == false ? explicitHost : selectedHostId),
              let aid = (explicitAgent?.isEmpty == false ? explicitAgent : selectedAgentId),
              let coreRef = core,
              let requestScope = captureHostScope(hostId: hid) else {
            return
        }
        let targetedActiveSession = (hid == selectedHostId && aid == selectedAgentId)
        let capturedSelectionGen = stageSelectionGeneration
        hapticMedium()
        showToast(restoreFiles ? OrbitL10n.tr("Rewinding conversation & files…") : OrbitL10n.tr("Rewinding conversation…"))
        Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                let result: FfiRewindAgentResult = try await self.runOnCoreRpcQueue {
                    try coreRef.rewindAgent(
                        hostId: hid,
                        agentId: aid,
                        toBeforeSeq: seq,
                        restoreFiles: restoreFiles
                    )
                }
                guard self.core === coreRef else { return }
                if self.hosts.contains(where: { $0.hostId == hid }) {
                    self.reloadHostDetail(hid)
                }
                guard self.isScopeCurrent(requestScope) else { return }
                let isStillActiveSession = self.selectedHostId == hid
                    && self.selectedAgentId == aid
                    && (!targetedActiveSession || self.stageSelectionGeneration == capturedSelectionGen)
                if isStillActiveSession {
                    if let prompt = result.restoredPrompt, !prompt.isEmpty, self.composerText.isEmpty {
                        self.composerText = prompt
                    }
                    self.reloadAgentStage(hostId: hid, agentId: aid)
                    self.refreshGitReview()
                }
                self.hapticSuccess()
                let msg = result.restoredFiles > 0
                    ? "Rewound (\(result.restoredFiles) files restored)"
                    : (result.notice ?? "Rewound conversation")
                self.showToast(msg)
            } catch {
                guard let self,
                      self.core === coreRef,
                      self.isScopeCurrent(requestScope) else {
                    return
                }
                let isStillActiveSession = self.selectedHostId == hid
                    && self.selectedAgentId == aid
                    && (!targetedActiveSession || self.stageSelectionGeneration == capturedSelectionGen)
                guard !targetedActiveSession || isStillActiveSession else { return }
                if case let FfiOrbitError.Core(detail) = error {
                    self.lastError = detail
                } else {
                    self.lastError = OrbitErrorFormatter.humanize(error)
                }
                self.hapticWarning()
            }
        }
    }

    // MARK: - Side Question (/btw) Streaming

    public var activeSideQuestionScopeKey: String {
        let hid = selectedHostId ?? "none"
        let scope = selectedAgentId ?? "draft::\(activeCwd)"
        return "\(hid)::\(scope)"
    }

    public var activeSideQuestions: [SideQuestionEntry] {
        sideQuestionsByScope[activeSideQuestionScopeKey] ?? []
    }

    public func sideQuestionDraft(for scopeKey: String) -> String {
        sideQuestionDraftsByScope[scopeKey] ?? ""
    }

    public func setSideQuestionDraft(_ text: String, for scopeKey: String) {
        sideQuestionDraftsByScope[scopeKey] = text
    }

    public func submitSideQuestion(_ rawQuestion: String) {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        let entry = SideQuestionEntry(question: question, isStreaming: true)
        var list = sideQuestionsByScope[scopeKey] ?? []
        list.append(entry)
        sideQuestionsByScope[scopeKey] = list
        sideQuestionDraftsByScope[scopeKey] = ""

        let listener = WeakSideQuestionListenerBridge(owner: self, scopeKey: scopeKey, entryId: entry.id)
        activeSideQuestionListeners[entry.id] = listener

        let req = FfiAskSideQuestionRequest(
            hostId: hid,
            agentId: selectedAgentId,
            cwd: activeCwd,
            provider: selectedProvider,
            acpAgentId: activeAgent?.acpAgentId,
            model: selectedModel,
            effort: selectedEffort,
            fastMode: activeAgent?.fastMode ?? fastModeEnabled,
            question: question,
            contextSummary: "",
            forceFreshFork: false,
            entryId: entry.id
        )
        hapticLight()

        Task { @MainActor [weak self] in
            do {
                let reqId: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try coreRef.askSideQuestion(req: req, listener: listener)
                }
                guard let self,
                      self.core === coreRef,
                      self.hosts.contains(where: { $0.hostId == hid }) else { return }
                if self.cancelledSideQuestionEntryIds.remove(entry.id) != nil {
                    if !reqId.isEmpty {
                        Task {
                            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                                _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
                            }
                        }
                    }
                    return
                }
                if var items = self.sideQuestionsByScope[scopeKey],
                   let idx = items.firstIndex(where: { $0.id == entry.id }) {
                    items[idx].requestId = reqId
                    if items[idx].isStreaming { self.activeSideQuestionRequestIds.insert(reqId) }
                    self.sideQuestionsByScope[scopeKey] = items
                }
            } catch {
                guard let self,
                      self.core === coreRef,
                      self.hosts.contains(where: { $0.hostId == hid }) else { return }
                let detail: String
                if case let FfiOrbitError.Core(msg) = error {
                    detail = msg
                } else {
                    detail = OrbitErrorFormatter.humanize(error)
                }
                if var items = self.sideQuestionsByScope[scopeKey],
                   let idx = items.firstIndex(where: { $0.id == entry.id }) {
                    items[idx].isStreaming = false
                    items[idx].error = detail
                    self.sideQuestionsByScope[scopeKey] = items
                }
                self.activeSideQuestionListeners.removeValue(forKey: entry.id)
            }
        }
    }

    nonisolated static func wireProviderSlug(_ provider: FfiProviderKind) -> String {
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

    nonisolated static func wireEffortSlug(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off: return "off"
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .xhigh: return "xhigh"
        case .max: return "max"
        case .ultra: return "ultra"
        }
    }

    nonisolated static func providerKindFromWireSlug(_ raw: String) -> FfiProviderKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "antigravity", "agy": return .antigravity
        case "codex": return .codex
        case "claude_code", "claude-code", "claude": return .claudeCode
        case "opencode", "open_code": return .openCode
        case "gemini_cli", "gemini-cli", "gemini": return .geminiCli
        case "cursor_agent", "cursor-agent", "cursor": return .cursorAgent
        case "copilot": return .copilot
        case "goose": return .goose
        case "pi": return .pi
        case "kimi": return .kimi
        case "cline": return .cline
        case "mistral_vibe", "mistral-vibe": return .mistralVibe
        case "augment": return .augment
        case "dsh", "deepseek", "deepseek-harness", "deepseek_harness": return .dsh
        case "acp": return .acp
        default: return nil
        }
    }

    nonisolated static func reasoningEffortFromWireSlug(_ raw: String?) -> FfiReasoningEffort? {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !clean.isEmpty else {
            return nil
        }
        switch clean {
        case "off": return .off
        case "low": return .low
        case "medium": return .medium
        case "high": return .high
        case "xhigh", "extra_high": return .xhigh
        case "max": return .max
        case "ultra": return .ultra
        default: return nil
        }
    }

    public func hydrateAndWarmSideQuestion() {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        let hydrationToken = UUID()
        sideQuestionHydrationTokens[scopeKey] = hydrationToken
        let aid = selectedAgentId
        let cwd = activeCwd
        let providerSlug = Self.wireProviderSlug(selectedProvider)
        let acpAgentId = activeAgent?.acpAgentId
        let model = selectedModel
        let effortSlug = selectedEffort.map(Self.wireEffortSlug)
        let fastMode = activeAgent?.fastMode ?? fastModeEnabled

        Task { @MainActor [weak self] in
            guard let self else { return }
            let entries: [SideQuestionEntry]? = await self.runOnCoreRpcQueue(lane: .utility) {
                guard let raw = try? coreRef.getSideQuestionThreadJson(hostId: hid, agentId: aid, cwd: cwd),
                      let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawEntries = obj["entries"] as? [[String: Any]] else { return nil }
                var parsed: [SideQuestionEntry] = []
                for item in rawEntries {
                    guard let entryId = item["entry_id"] as? String,
                          let question = item["question"] as? String else { continue }
                    let answer = item["answer"] as? String ?? ""
                    let status = item["status"] as? String ?? "done"
                    let err = item["error"] as? String
                    let strat = item["strategy"] as? String
                    let createdMs = (item["created_at_ms"] as? NSNumber)?.doubleValue ?? 0
                    let createdAt = createdMs > 0 ? Date(timeIntervalSince1970: createdMs / 1000.0) : Date()
                    var steps: [SideQuestionStepItem] = []
                    if let rawSteps = item["steps"] as? [[String: Any]] {
                        for st in rawSteps {
                            if let sid = st["step_id"] as? String, let lbl = st["label"] as? String {
                                steps.append(SideQuestionStepItem(
                                    id: sid,
                                    label: lbl,
                                    status: st["status"] as? String ?? "completed"
                                ))
                            }
                        }
                    }
                    var blocks: [String] = []
                    if let rawBlocks = item["write_blocks"] as? [[String: Any]] {
                        for wb in rawBlocks {
                            if let tn = wb["tool_name"] as? String, let r = wb["reason"] as? String {
                                blocks.append("\(tn): \(r)")
                            }
                        }
                    }
                    parsed.append(SideQuestionEntry(
                        id: entryId,
                        requestId: "",
                        question: question,
                        answer: answer,
                        error: err,
                        isStreaming: status == "streaming",
                        isCancelled: status == "cancelled",
                        steps: steps,
                        writeBlocks: blocks,
                        strategy: strat,
                        createdAt: createdAt,
                        blocks: (item["blocks"] as? [[String: Any]])?.compactMap(OrbitSideQuestionPayload.decodeBlock)
                    ))
                }
                return parsed
            }
            guard self.core === coreRef,
                  self.sideQuestionHydrationTokens[scopeKey] == hydrationToken else { return }
            self.sideQuestionHydrationTokens.removeValue(forKey: scopeKey)
            if let parsed = entries {
                let local = self.sideQuestionsByScope[scopeKey] ?? []
                let localById = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let parsedIds = Set(parsed.map(\.id))
                let merged = parsed.map { entry in
                    if let current = localById[entry.id], current.isStreaming || current.createdAt > entry.createdAt {
                        return current
                    }
                    return entry
                } + local.filter { !parsedIds.contains($0.id) }
                if local != merged { self.sideQuestionsByScope[scopeKey] = merged }
            }

            var warmBody: [String: Any] = [
                "host_id": hid,
                "cwd": cwd,
                "provider": providerSlug,
                "fast_mode": fastMode,
            ]
            if let aid { warmBody["agent_id"] = aid }
            if let acpAgentId { warmBody["acp_agent_id"] = acpAgentId }
            if let model { warmBody["model"] = model }
            if let effortSlug { warmBody["effort"] = effortSlug }
            if let payload = try? JSONSerialization.data(withJSONObject: warmBody),
               let json = String(data: payload, encoding: .utf8) {
                _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try coreRef.warmSideSessionJson(reqJson: json)
                }
            }
        }
    }

    public func cancelSideQuestion() {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        guard var items = sideQuestionsByScope[scopeKey] else { return }
        var toCancel: [String] = []
        for idx in items.indices where items[idx].isStreaming {
            items[idx].isStreaming = false
            items[idx].isCancelled = true
            let reqId = items[idx].requestId
            if !reqId.isEmpty {
                toCancel.append(reqId)
                activeSideQuestionRequestIds.remove(reqId)
            } else {
                cancelledSideQuestionEntryIds.insert(items[idx].id)
            }
            activeSideQuestionListeners.removeValue(forKey: items[idx].id)
        }
        sideQuestionsByScope[scopeKey] = items
        hapticLight()
        for reqId in toCancel {
            Task {
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
                }
            }
        }
    }

    public func promoteSideQuestionToSession(worktree: Bool = false) {
        guard !isPromotingSideQuestion, let hid = selectedHostId, let coreRef = core else { return }
        isPromotingSideQuestion = true
        let aid = selectedAgentId
        let cwd = activeCwd
        var payload: [String: Any] = [
            "host_id": hid,
            "cwd": cwd,
            "target": worktree ? ["kind": "new_worktree"] : ["kind": "same_directory"],
        ]
        if let aid { payload["agent_id"] = aid }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            isPromotingSideQuestion = false
            return
        }
        let hostEpoch = hostSelectionEpoch
        hapticMedium()
        Task { @MainActor [weak self] in
            defer { self?.isPromotingSideQuestion = false }
            do {
                let resultJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try coreRef.promoteSideQuestionToSessionJson(reqJson: json)
                }
                guard let self,
                      self.core === coreRef,
                      self.hosts.contains(where: { $0.hostId == hid }) else { return }
                if let rData = resultJson.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: rData) as? [String: Any],
                   let agentObj = obj["agent"] as? [String: Any],
                   let newAgentId = agentObj["agent_id"] as? String {
                    self.reloadHostDetail(hid)
                    if self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch {
                        self.activeSheet = nil
                        self.selectAgent(hostId: hid, agentId: newAgentId)
                    }
                    self.showToast(worktree ? OrbitL10n.tr("Promoted in new Git worktree") : OrbitL10n.tr("Promoted to session"))
                }
            } catch {
                guard let self,
                      self.core === coreRef,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.showToast(OrbitErrorFormatter.humanize(error), isWarning: true)
            }
        }
    }

    public func sideQuestions(hostId: String, agentId: String) -> [SideQuestionEntry] {
        sideQuestionState.sideQuestions(hostId: hostId, agentId: agentId)
    }

    func handleSideQuestionEvent(scopeKey: String, entryId: String, event: OrbitSideQuestionPayload) {
        if case let .delta(requestId, text) = event {
            sideQuestionState.appendDelta(scope: scopeKey, entryId: entryId, requestId: requestId, text: text)
            return
        }
        guard var items = sideQuestionsByScope[scopeKey],
              let idx = items.firstIndex(where: { $0.id == entryId }) else { return }
        let previous = items[idx]
        switch event {
        case .delta:
            return
        case let .rich(requestId, content):
            guard previous.isStreaming, !previous.isCancelled,
                  previous.requestId.isEmpty || previous.requestId == requestId else { return }
            switch content {
            case let .strategy(strategy): items[idx].strategy = strategy
            case let .step(step):
                if let existing = items[idx].steps.firstIndex(where: { $0.id == step.id }) {
                    items[idx].steps[existing] = step
                } else {
                    items[idx].steps.append(step)
                }
            case let .writeBlocked(text):
                if !items[idx].writeBlocks.contains(text) { items[idx].writeBlocks.append(text) }
            case let .blocks(blocks): items[idx].blocks = blocks
            case .ignored: return
            }
        case let .done(requestId, fullText, error, cancelled, blocks):
            guard previous.requestId.isEmpty || previous.requestId == requestId else { return }
            if !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items[idx].answer = fullText
                items[idx].blocks = blocks
            }
            items[idx].isCancelled = cancelled || previous.isCancelled
            items[idx].error = items[idx].isCancelled ? nil : error
            items[idx].isStreaming = false
            cancelledSideQuestionEntryIds.remove(entryId)
            activeSideQuestionListeners.removeValue(forKey: entryId)
            activeSideQuestionRequestIds.remove(requestId)
        }
        if items[idx] != previous { sideQuestionsByScope[scopeKey] = items }
    }

    public func clearSideQuestions() {
        let key = activeSideQuestionScopeKey
        let hid = selectedHostId
        let aid = selectedAgentId
        let cwd = activeCwd
        let coreRef = core
        sideQuestionHydrationTokens.removeValue(forKey: key)
        if let existing = sideQuestionsByScope.removeValue(forKey: key) {
            for entry in existing {
                activeSideQuestionListeners.removeValue(forKey: entry.id)
                if !entry.requestId.isEmpty {
                    activeSideQuestionRequestIds.remove(entry.requestId)
                    if let hid, let coreRef, entry.isStreaming {
                        let reqId = entry.requestId
                        Task {
                            await OrbitCoreExecutor.shared.run(lane: .utility) {
                                _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
                            }
                        }
                    }
                } else if entry.isStreaming {
                    cancelledSideQuestionEntryIds.insert(entry.id)
                }
            }
        }
        if let hid, let coreRef {
            Task {
                await OrbitCoreExecutor.shared.run(lane: .utility) {
                    _ = try? coreRef.resetSideQuestionThread(hostId: hid, agentId: aid, cwd: cwd, clearHistory: true)
                }
            }
        }
        hapticLight()
    }

    public func promoteSideQuestionToComposer(_ entry: SideQuestionEntry) {
        let excerpt = entry.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = entry.question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !excerpt.isEmpty {
            quoteAssistantReply(turnKey: "btw-\(entry.id)", text: "Q: \(prefix)\n\n\(excerpt)")
        } else if !prefix.isEmpty {
            composerText = composerText.isEmpty ? prefix : "\(composerText)\n\(prefix)"
        }
        activeSheet = nil
        requestComposerFocus()
    }
}
