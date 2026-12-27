import Foundation

// MARK: - Scope-Isolated Multi-Thread `/btw` Side Question (`BTW-01..04`)

extension OrbitMacAppStore {
    public static func normalizedSideQuestionWireAgentId(_ agentId: String?) -> String? {
        guard let raw = agentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw != OrbitSessionScopeKey.draftAgentId else {
            return nil
        }
        return raw
    }

    public func sideQuestionStorageKey(hostId: String, agentId: String, threadKey: String) -> String {
        let cleanAgent = Self.normalizedSideQuestionWireAgentId(agentId) ?? ""
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(hostId)::\(cleanAgent)::\(cleanThread.isEmpty ? "default" : cleanThread)"
    }

    private func scheduleSideQuestionDeltaFlushIfNeeded(storageKey: String) {
        guard workbench.sideQuestionFlushTaskByThreadKey[storageKey] == nil else { return }
        let token = (workbench.sideQuestionFlushTokenByThreadKey[storageKey] ?? 0) &+ 1
        workbench.sideQuestionFlushTokenByThreadKey[storageKey] = token
        workbench.sideQuestionFlushTaskByThreadKey[storageKey] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 32_000_000)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.workbench.sideQuestionFlushTokenByThreadKey[storageKey] == token else { return }
            self.workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: storageKey)
            self.flushPendingScopedSideQuestionDeltas(storageKey: storageKey)
        }
    }

    private func flushPendingScopedSideQuestionDeltas(storageKey: String) {
        let pendingText = workbench.sideQuestionDeltaPendingByThreadKey.removeValue(forKey: storageKey)
        let pendingThinking = workbench.sideQuestionThinkingPendingByThreadKey.removeValue(forKey: storageKey)

        var didMutate = false
        if let pendingThinking, !pendingThinking.isEmpty {
            for (entryId, chunk) in pendingThinking where !chunk.isEmpty {
                var steps = ui.sideQuestionStepsByEntryId[entryId] ?? []
                let thinkingStepId = "\(entryId)::thinking"
                if let idx = steps.firstIndex(where: { $0.id == thinkingStepId || $0.id == "thinking" }) {
                    let prev = steps[idx]
                    steps[idx] = OrbitSideQuestionTraceStep(
                        id: prev.id,
                        kind: "thinking",
                        label: OrbitL10n.tr("Thinking"),
                        detail: (prev.detail ?? "") + chunk,
                        isRunning: true,
                        isError: false
                    )
                } else {
                    steps.append(
                        OrbitSideQuestionTraceStep(
                            id: thinkingStepId,
                            kind: "thinking",
                            label: OrbitL10n.tr("Thinking"),
                            detail: chunk,
                            isRunning: true,
                            isError: false
                        )
                    )
                }
                updateSideQuestionEntrySteps(steps, entryId: entryId, storageKey: storageKey)
                didMutate = true
            }
        }

        if let pendingText, !pendingText.isEmpty {
            var list = ui.sideQuestionsByThreadKey[storageKey] ?? []
            var listChanged = false
            for (id, chunk) in pendingText {
                if let idx = list.firstIndex(where: { $0.id == id }) {
                    list[idx].text.append(chunk)
                    listChanged = true
                }
            }
            if listChanged {
                ui.sideQuestionsByThreadKey[storageKey] = list
                didMutate = true
            }
        }

        if didMutate {
            mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
        }
    }

    func syncLegacySideQuestionMirrorForActiveScope() {
        let activeHost = resolvedWorkbenchHostId() ?? ""
        let activeAgent = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        let defaultKey = sideQuestionStorageKey(hostId: activeHost, agentId: activeAgent, threadKey: "default")
        let msgs = ui.sideQuestionsByThreadKey[defaultKey] ?? []
        if sideQuestionMessages != msgs {
            sideQuestionMessages = msgs
        }
        let streaming = ui.sideQuestionStreamingByThreadKey[defaultKey] ?? false
        if isSideQuestionStreaming != streaming {
            isSideQuestionStreaming = streaming
        }
        let reqId = ui.sideQuestionRequestIdByThreadKey[defaultKey]
        if activeSideQuestionRequestId != reqId {
            activeSideQuestionRequestId = reqId
        }
    }

    private func mirrorActiveLegacySideQuestionIfNeeded(storageKey: String) {
        let activeHost = resolvedWorkbenchHostId() ?? ""
        let activeAgent = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        let defaultKey = sideQuestionStorageKey(hostId: activeHost, agentId: activeAgent, threadKey: "default")
        guard storageKey == defaultKey else { return }
        syncLegacySideQuestionMirrorForActiveScope()
    }

    public func sideQuestionSteps(
        forEntryId entryId: String,
        threadStorageKey: String? = nil
    ) -> [OrbitSideQuestionTraceStep] {
        if let steps = ui.sideQuestionStepsByEntryId[entryId] {
            return steps
        }
        if let threadStorageKey,
           let msg = ui.sideQuestionsByThreadKey[threadStorageKey]?.first(where: { $0.id == entryId || $0.entryId == entryId }),
           !msg.steps.isEmpty {
            return msg.steps
        }
        return []
    }

    private func updateSideQuestionEntrySteps(
        _ steps: [OrbitSideQuestionTraceStep],
        entryId: String,
        storageKey: String
    ) {
        ui.sideQuestionStepsByEntryId[entryId] = steps
        ui.sideQuestionStepsByThreadKey[storageKey] = steps
        if var list = ui.sideQuestionsByThreadKey[storageKey],
           let idx = list.firstIndex(where: { $0.id == entryId }) {
            if list[idx].steps != steps {
                list[idx].steps = steps
                ui.sideQuestionsByThreadKey[storageKey] = list
            }
        }
    }

    private func resolveStagedSideQuestionAttachments(
        _ items: [OrbitSideQuestionAttachmentDraft],
        hostId: String,
        desktop: OrbitDesktopCore
    ) async throws -> [[String: Any]] {
        guard !items.isEmpty else { return [] }
        let isRemoteHost = !isHostLocal(hostId)
        var attachmentObjects: [[String: Any]] = []
        attachmentObjects.reserveCapacity(items.count)

        for item in items {
            if item.isWorkspaceFile {
                var obj: [String: Any] = [
                    "display_name": item.displayName,
                    "kind": "workspace_file",
                ]
                if let p = item.path, !p.isEmpty { obj["path"] = p }
                if let mime = item.mimeType, !mime.isEmpty { obj["mime_type"] = mime }
                attachmentObjects.append(obj)
                continue
            }

            if let inlineBytes = item.inlineBytes, !inlineBytes.isEmpty {
                guard inlineBytes.count <= OrbitMacComposerParityLogic.maxAttachmentUploadBytes else {
                    throw OrbitWorkbenchFileError.operationFailed("Attachment exceeds 50 MB upload limit")
                }
                let fallbackName = item.displayName.isEmpty ? "attachment.bin" : item.displayName
                let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.stageHostAttachmentBytes(hostId: hostId, filename: fallbackName, bytes: inlineBytes)
                }
                var obj: [String: Any] = [
                    "display_name": fallbackName,
                    "kind": "file",
                    "path": staged.path,
                ]
                if let mime = item.mimeType, !mime.isEmpty { obj["mime_type"] = mime }
                attachmentObjects.append(obj)
                continue
            }

            if let rawPath = item.path, !rawPath.isEmpty {
                let isAlreadyStaged = rawPath.contains("/.orbit/attachments/")
                    || rawPath.contains("/orbit-attachments/")
                let fileURL = URL(fileURLWithPath: rawPath)
                let isImage = OrbitMacComposerParityLogic.isImageURL(fileURL)
                    || (item.mimeType?.lowercased().hasPrefix("image/") == true)
                let needsHostStaging = (isRemoteHost || isImage) && !isAlreadyStaged

                if needsHostStaging {
                    let filename = item.displayName.isEmpty
                        ? (fileURL.lastPathComponent.isEmpty ? OrbitPathLogic.basename(rawPath) : fileURL.lastPathComponent)
                        : item.displayName
                    let localBytes: Data? = try await Task.detached(priority: .userInitiated) {
                        guard FileManager.default.fileExists(atPath: fileURL.path) else {
                            return nil
                        }
                        let values = try fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                        if values.isDirectory == true {
                            throw OrbitWorkbenchFileError.operationFailed("Folders cannot be uploaded as binary attachments")
                        }
                        if let fileSize = values.fileSize,
                           fileSize > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                            throw OrbitWorkbenchFileError.operationFailed("Attachment exceeds 50 MB upload limit")
                        }
                        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
                        if data.count > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                            throw OrbitWorkbenchFileError.operationFailed("Attachment exceeds 50 MB upload limit")
                        }
                        return data
                    }.value

                    if let localBytes {
                        let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                            try desktop.stageHostAttachmentBytes(hostId: hostId, filename: filename, bytes: localBytes)
                        }
                        var obj: [String: Any] = [
                            "display_name": filename,
                            "kind": "file",
                            "path": staged.path,
                        ]
                        if let mime = item.mimeType, !mime.isEmpty { obj["mime_type"] = mime }
                        attachmentObjects.append(obj)
                        continue
                    } else if isRemoteHost {
                        throw OrbitWorkbenchFileError.operationFailed(
                            "Local file not found on Mac for remote staging: \(rawPath)"
                        )
                    }
                }
            }

            var obj: [String: Any] = [
                "display_name": item.displayName,
                "kind": "file",
            ]
            if let p = item.path, !p.isEmpty { obj["path"] = p }
            if let mime = item.mimeType, !mime.isEmpty { obj["mime_type"] = mime }
            attachmentObjects.append(obj)
        }
        return attachmentObjects
    }

    public func askSideQuestionScoped(
        hostId: String,
        agentId: String,
        threadKey: String,
        question: String,
        contextSnippet: String? = nil,
        providerOverride: String? = nil,
        modelOverride: String? = nil,
        attachments: [OrbitSideQuestionAttachmentDraft] = [],
        quotes explicitQuotes: [String] = [],
        forceFreshFork: Bool = false
    ) async {
        let trimmedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuestion.isEmpty else { return }
        guard let desktop = session?.desktop, let core = session?.core else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let rawWireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        let wireAgentId: String? = rawWireAgentId.map {
            resolvedCanonicalScope(for: OrbitSessionScopeKey(hostId: hostId, agentId: $0)).agentId
        }
        let cleanThreadKey = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedThreadKey = cleanThreadKey.isEmpty ? "default" : cleanThreadKey
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: wireAgentId ?? "", threadKey: normalizedThreadKey)
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        let targetAgent = wireAgentId.flatMap { aid in
            fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == aid })
        }
        let savedOverride = workbench.sideQuestionModelOverrideByThreadKey[storageKey]
        let resolvedProviderSlug: String = {
            if let explicit = providerOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let saved = savedOverride?.provider?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
                return saved
            }
            let provider = targetAgent?.provider ?? effectiveComposerProvider
            return OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        }()
        let resolvedModel: String? = {
            if let explicit = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let saved = savedOverride?.model?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
                return saved
            }
            return targetAgent?.model ?? effectiveComposerModelId
        }()
        let effort = targetAgent?.effort ?? effectiveComposerEffort
        let fastMode = targetAgent?.fastMode ?? effectiveComposerFastMode
        let assistantId = UUID().uuidString

        var collectedQuotes: [String] = []
        if let explicit = contextSnippet?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            collectedQuotes.append(explicit)
        }
        for q in explicitQuotes {
            let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !collectedQuotes.contains(clean) {
                collectedQuotes.append(clean)
            }
        }
        if let pending = workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !pending.isEmpty,
           !collectedQuotes.contains(pending) {
            collectedQuotes.append(pending)
        }
        if let pendingMulti = workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey) {
            for q in pendingMulti {
                let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty && !collectedQuotes.contains(clean) {
                    collectedQuotes.append(clean)
                }
            }
        }

        let stagedAttachments: [OrbitSideQuestionAttachmentDraft] = {
            let pending = workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey) ?? []
            return attachments.isEmpty ? pending : (attachments + pending)
        }()

        let nextGen = (workbench.sideQuestionGenerationByThreadKey[storageKey] ?? 0) &+ 1
        workbench.sideQuestionGenerationByThreadKey[storageKey] = nextGen

        var messages = ui.sideQuestionsByThreadKey[storageKey] ?? []
        messages.append(
            OrbitSideQuestionMessage(
                id: "\(assistantId)-q",
                isUser: true,
                text: trimmedQuestion,
                entryId: assistantId
            )
        )
        messages.append(
            OrbitSideQuestionMessage(
                id: assistantId,
                isUser: false,
                text: "",
                entryId: assistantId
            )
        )
        ui.sideQuestionsByThreadKey[storageKey] = messages
        ui.sideQuestionStreamingByThreadKey[storageKey] = true
        ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: assistantId)
        ui.sideQuestionStepsByEntryId[assistantId] = []
        ui.sideQuestionStepsByThreadKey[storageKey] = []
        mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)

        let adapter = OrbitSideQuestionStreamAdapter { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self,
                      self.workbench.sideQuestionGenerationByThreadKey[storageKey] == nextGen else { return }
                self.handleScopedSideQuestionEvent(
                    event,
                    storageKey: storageKey,
                    assistantId: assistantId,
                    generation: nextGen
                )
            }
        }

        do {
            let resolvedAttachmentObjects = try await resolveStagedSideQuestionAttachments(
                stagedAttachments,
                hostId: hostId,
                desktop: desktop
            )
            guard workbench.sideQuestionGenerationByThreadKey[storageKey] == nextGen else { return }

            var payload: [String: Any] = [
                "host_id": hostId,
                "cwd": cwd,
                "provider": resolvedProviderSlug,
                "question": trimmedQuestion,
                "force_fresh_fork": forceFreshFork,
                "entry_id": assistantId,
            ]
            if let wireAgentId {
                payload["agent_id"] = wireAgentId
            }
            if let resolvedModel, !resolvedModel.isEmpty {
                payload["model"] = resolvedModel
            }
            if let effort {
                payload["effort"] = Self.wireEffortKey(effort)
            }
            payload["fast_mode"] = fastMode
            if normalizedThreadKey != "default" {
                payload["thread_key"] = normalizedThreadKey
            }
            if !collectedQuotes.isEmpty {
                payload["quotes"] = collectedQuotes.enumerated().map { idx, snippet in
                    [
                        "label": collectedQuotes.count == 1 ? "Context" : "Quote \(idx + 1)",
                        "content": snippet,
                    ]
                }
            }
            if !resolvedAttachmentObjects.isEmpty {
                payload["attachments"] = resolvedAttachmentObjects
            }

            let jsonData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: jsonData, encoding: .utf8) else {
                throw OrbitWorkbenchFileError.operationFailed("Failed to serialize /btw request")
            }
            let reqId = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.askSideQuestionJson(reqJson: reqJson, listener: adapter)
            }
            if workbench.sideQuestionGenerationByThreadKey[storageKey] != nextGen {
                _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.cancelSideQuestion(hostId: hostId, requestId: reqId)
                }
                return
            }
            ui.sideQuestionRequestIdByThreadKey[storageKey] = reqId
            mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
        } catch {
            if workbench.sideQuestionGenerationByThreadKey[storageKey] == nextGen {
                ui.sideQuestionStreamingByThreadKey[storageKey] = false
                if var list = ui.sideQuestionsByThreadKey[storageKey],
                   let idx = list.firstIndex(where: { $0.id == assistantId }),
                   list[idx].text.isEmpty {
                    list[idx].text = error.localizedDescription
                    ui.sideQuestionsByThreadKey[storageKey] = list
                }
                mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
                lastActionError = error.localizedDescription
                showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func handleScopedSideQuestionEvent(
        _ event: FfiSideQuestionEvent,
        storageKey: String,
        assistantId: String,
        generation: UInt64
    ) {
        switch event {
        case let .delta(_, textDelta):
            guard !textDelta.isEmpty else { return }
            var bucket = workbench.sideQuestionDeltaPendingByThreadKey[storageKey] ?? [:]
            bucket[assistantId, default: ""].append(textDelta)
            workbench.sideQuestionDeltaPendingByThreadKey[storageKey] = bucket
            scheduleSideQuestionDeltaFlushIfNeeded(storageKey: storageKey)

        case let .rich(_, eventJson):
            applySideQuestionRichEvent(
                eventJson: eventJson,
                storageKey: storageKey,
                defaultEntryId: assistantId
            )

        case let .done(_, fullText, error, _):
            let nextToken = (workbench.sideQuestionFlushTokenByThreadKey[storageKey] ?? 0) &+ 1
            workbench.sideQuestionFlushTokenByThreadKey[storageKey] = nextToken
            workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: storageKey)?.cancel()
            flushPendingScopedSideQuestionDeltas(storageKey: storageKey)
            let settledSteps: [OrbitSideQuestionTraceStep] = {
                let existing = ui.sideQuestionStepsByEntryId[assistantId]
                    ?? ui.sideQuestionStepsByThreadKey[storageKey]
                    ?? []
                return existing.map {
                    OrbitSideQuestionTraceStep(
                        id: $0.id,
                        kind: $0.kind,
                        label: $0.label,
                        detail: $0.detail,
                        isRunning: false,
                        isError: $0.isError
                    )
                }
            }()
            if !settledSteps.isEmpty {
                ui.sideQuestionStepsByEntryId[assistantId] = settledSteps
                ui.sideQuestionStepsByThreadKey[storageKey] = settledSteps
            }
            if var list = ui.sideQuestionsByThreadKey[storageKey],
               let idx = list.firstIndex(where: { $0.id == assistantId }) {
                if let error, !error.isEmpty {
                    list[idx].text = error
                } else if !fullText.isEmpty {
                    list[idx].text = fullText
                }
                if !settledSteps.isEmpty {
                    list[idx].steps = settledSteps
                }
                ui.sideQuestionsByThreadKey[storageKey] = list
            }
            ui.sideQuestionStreamingByThreadKey[storageKey] = false
            ui.sideQuestionRequestIdByThreadKey.removeValue(forKey: storageKey)
            if workbench.sideQuestionGenerationByThreadKey[storageKey] == generation {
                mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
            }
        }
    }

    private func applySideQuestionRichEvent(
        eventJson: String,
        storageKey: String,
        defaultEntryId: String
    ) {
        guard let data = eventJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["kind"] as? String else {
            return
        }
        let entryId: String = {
            if let raw = (obj["entry_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return raw
            }
            return defaultEntryId
        }()
        switch kind {
        case "session_meta":
            let strategy = (obj["strategy"] as? String) ?? "context_snapshot"
            let synced = (obj["synced_parent_seq"] as? NSNumber)?.uint64Value ?? 0
            let latest = (obj["parent_latest_seq"] as? NSNumber)?.uint64Value ?? 0
            let warm = (obj["warm_reused"] as? Bool) ?? true
            let provider = obj["effective_provider"] as? String
            let model = obj["effective_model"] as? String
            workbench.sideQuestionMetaByThreadKey[storageKey] = OrbitSideQuestionThreadMeta(
                strategy: strategy,
                syncedParentSeq: synced,
                parentLatestSeq: latest,
                warm: warm,
                effectiveProvider: provider,
                effectiveModel: model
            )

        case "thinking_delta":
            guard let delta = obj["text_delta"] as? String, !delta.isEmpty else { return }
            var bucket = workbench.sideQuestionThinkingPendingByThreadKey[storageKey] ?? [:]
            bucket[entryId, default: ""].append(delta)
            workbench.sideQuestionThinkingPendingByThreadKey[storageKey] = bucket
            scheduleSideQuestionDeltaFlushIfNeeded(storageKey: storageKey)

        case "step_started", "step_updated":
            flushPendingScopedSideQuestionDeltas(storageKey: storageKey)
            guard let stepDict = obj["step"] as? [String: Any],
                  let stepId = stepDict["step_id"] as? String,
                  let label = stepDict["label"] as? String else { return }
            let stepKind = (stepDict["kind"] as? String) ?? "tool"
            let status = ((stepDict["status"] as? String) ?? "running").lowercased()
            let detail = (stepDict["path"] as? String)
                ?? (stepDict["command"] as? String)
                ?? (stepDict["detail"] as? String)
            let updated = OrbitSideQuestionTraceStep(
                id: stepId,
                kind: stepKind,
                label: label,
                detail: detail,
                isRunning: status == "running",
                isError: status == "failed" || status == "blocked"
            )
            var steps = ui.sideQuestionStepsByEntryId[entryId] ?? []
            if let idx = steps.firstIndex(where: { $0.id == stepId }) {
                steps[idx] = updated
            } else {
                steps.append(updated)
            }
            updateSideQuestionEntrySteps(steps, entryId: entryId, storageKey: storageKey)

        case "write_blocked":
            if let notice = obj["notice"] as? [String: Any] {
                let tool = (notice["tool_name"] as? String) ?? "write"
                let reason = (notice["reason"] as? String) ?? OrbitL10n.tr("Write action blocked in read-only /btw mode.")
                let formatted = "\(tool): \(reason)"
                ui.sideQuestionWriteBlockedByThreadKey[storageKey] = formatted
                ui.sideQuestionWriteBlockedByEntryId[entryId] = formatted
                if var list = ui.sideQuestionsByThreadKey[storageKey],
                   let idx = list.firstIndex(where: { $0.id == entryId }) {
                    list[idx].writeBlockedReason = formatted
                    ui.sideQuestionsByThreadKey[storageKey] = list
                }
            }

        default:
            break
        }
    }

    /// Cancels any active `/btw` stream and reclaims all in-memory UI & workbench dictionary entries
    /// for a closed `/btw` tab without wiping persisted daemon thread history.
    public func evictClosedSideQuestionTabState(hostId: String, agentId: String, threadKey: String) {
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId) ?? ""
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedThread = cleanThread.isEmpty ? "default" : cleanThread
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: wireAgentId, threadKey: normalizedThread)

        cancelSideQuestionScoped(hostId: hostId, agentId: wireAgentId, threadKey: normalizedThread)
        workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: storageKey)?.cancel()
        workbench.sideQuestionFlushTokenByThreadKey.removeValue(forKey: storageKey)
        workbench.sideQuestionDeltaPendingByThreadKey.removeValue(forKey: storageKey)
        workbench.sideQuestionThinkingPendingByThreadKey.removeValue(forKey: storageKey)
        workbench.sideQuestionGenerationByThreadKey.removeValue(forKey: storageKey)
        workbench.sideQuestionMetaByThreadKey.removeValue(forKey: storageKey)
        workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
        workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey)
        workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey)
        workbench.sideQuestionModelOverrideByThreadKey.removeValue(forKey: storageKey)
        workbench.sideQuestionDraftByThreadKey.removeValue(forKey: storageKey)

        if let existingMessages = ui.sideQuestionsByThreadKey.removeValue(forKey: storageKey) {
            for msg in existingMessages {
                ui.sideQuestionStepsByEntryId.removeValue(forKey: msg.id)
                ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: msg.id)
                if let eid = msg.entryId {
                    ui.sideQuestionStepsByEntryId.removeValue(forKey: eid)
                    ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: eid)
                }
            }
        }
        ui.sideQuestionStepsByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionStreamingByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionRequestIdByThreadKey.removeValue(forKey: storageKey)
        mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
    }

    public func cancelSideQuestionScoped(hostId: String, agentId: String, threadKey: String) {
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: agentId, threadKey: threadKey)
        workbench.sideQuestionGenerationByThreadKey[storageKey] = (workbench.sideQuestionGenerationByThreadKey[storageKey] ?? 0) &+ 1
        workbench.sideQuestionFlushTokenByThreadKey[storageKey] = (workbench.sideQuestionFlushTokenByThreadKey[storageKey] ?? 0) &+ 1
        workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: storageKey)?.cancel()
        flushPendingScopedSideQuestionDeltas(storageKey: storageKey)
        let reqId = ui.sideQuestionRequestIdByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionStreamingByThreadKey[storageKey] = false
        mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)

        guard let core = session?.core, let reqId else { return }
        Task {
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.cancelSideQuestion(hostId: hostId, requestId: reqId)
                }
            } catch {
                await MainActor.run {
                    self.lastActionError = error.localizedDescription
                }
            }
        }
    }

    public func loadSideQuestionThread(hostId: String, agentId: String, threadKey: String) async {
        guard let desktop = session?.desktop else { return }
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedThread = cleanThread.isEmpty ? "default" : cleanThread
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: wireAgentId ?? "", threadKey: normalizedThread)
        let capturedGeneration = workbench.sideQuestionGenerationByThreadKey[storageKey] ?? 0
        guard ui.sideQuestionStreamingByThreadKey[storageKey] != true else { return }
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        do {
            let rawJson: String? = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getSideQuestionThreadForKeyJson(
                    hostId: hostId,
                    agentId: wireAgentId,
                    cwd: cwd,
                    threadKey: normalizedThread == "default" ? nil : normalizedThread
                )
            }
            guard (workbench.sideQuestionGenerationByThreadKey[storageKey] ?? 0) == capturedGeneration,
                  ui.sideQuestionStreamingByThreadKey[storageKey] != true else {
                return
            }
            guard let rawJson, let data = rawJson.data(using: .utf8) else {
                if ui.sideQuestionsByThreadKey[storageKey] == nil {
                    ui.sideQuestionsByThreadKey[storageKey] = []
                }
                mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
                return
            }
            let decoded = try JSONDecoder().decode(DecodedSideQuestionThreadView.self, from: data)
            workbench.sideQuestionMetaByThreadKey[storageKey] = OrbitSideQuestionThreadMeta(
                strategy: decoded.strategy ?? "context_snapshot",
                syncedParentSeq: decoded.synced_parent_seq ?? 0,
                parentLatestSeq: decoded.parent_latest_seq ?? 0,
                warm: decoded.warm ?? false,
                effectiveProvider: decoded.provider,
                effectiveModel: decoded.model
            )

            var hydrated: [OrbitSideQuestionMessage] = []
            var latestSteps: [OrbitSideQuestionTraceStep] = []
            var latestWriteBlock: String?
            for entry in decoded.entries ?? [] {
                let mappedEntrySteps: [OrbitSideQuestionTraceStep] = (entry.steps ?? []).map { step in
                    let status = (step.status ?? "completed").lowercased()
                    return OrbitSideQuestionTraceStep(
                        id: step.step_id,
                        kind: step.kind ?? "tool",
                        label: step.label,
                        detail: step.path ?? step.command ?? step.detail,
                        isRunning: status == "running",
                        isError: status == "failed" || status == "blocked"
                    )
                }
                let entryWriteBlock = entry.write_blocks?.last.map { "\($0.tool_name): \($0.reason)" }
                if !mappedEntrySteps.isEmpty {
                    ui.sideQuestionStepsByEntryId[entry.entry_id] = mappedEntrySteps
                    latestSteps = mappedEntrySteps
                }
                if let entryWriteBlock {
                    ui.sideQuestionWriteBlockedByEntryId[entry.entry_id] = entryWriteBlock
                    latestWriteBlock = entryWriteBlock
                }
                hydrated.append(
                    OrbitSideQuestionMessage(
                        id: "\(entry.entry_id)-q",
                        isUser: true,
                        text: entry.question,
                        entryId: entry.entry_id
                    )
                )
                let answerText = (entry.error?.isEmpty == false ? entry.error : nil) ?? (entry.answer ?? "")
                hydrated.append(
                    OrbitSideQuestionMessage(
                        id: entry.entry_id,
                        isUser: false,
                        text: answerText,
                        entryId: entry.entry_id,
                        steps: mappedEntrySteps,
                        writeBlockedReason: entryWriteBlock
                    )
                )
            }
            ui.sideQuestionsByThreadKey[storageKey] = hydrated
            if !latestSteps.isEmpty {
                ui.sideQuestionStepsByThreadKey[storageKey] = latestSteps
            }
            if let latestWriteBlock {
                ui.sideQuestionWriteBlockedByThreadKey[storageKey] = latestWriteBlock
            } else {
                ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: storageKey)
            }
            mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func resetSideQuestionThread(hostId: String, agentId: String, threadKey: String) async {
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        cancelSideQuestionScoped(hostId: hostId, agentId: wireAgentId ?? "", threadKey: threadKey)
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedThread = cleanThread.isEmpty ? "default" : cleanThread
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: wireAgentId ?? "", threadKey: normalizedThread)
        if let existingMessages = ui.sideQuestionsByThreadKey[storageKey] {
            for msg in existingMessages {
                ui.sideQuestionStepsByEntryId.removeValue(forKey: msg.id)
                ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: msg.id)
                if let eid = msg.entryId {
                    ui.sideQuestionStepsByEntryId.removeValue(forKey: eid)
                    ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: eid)
                }
            }
        }
        ui.sideQuestionsByThreadKey[storageKey] = []
        ui.sideQuestionStepsByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionStreamingByThreadKey[storageKey] = false
        workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
        mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)

        guard let desktop = session?.desktop else { return }
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.resetSideQuestionThreadForKey(
                    hostId: hostId,
                    agentId: wireAgentId,
                    cwd: cwd,
                    threadKey: normalizedThread == "default" ? nil : normalizedThread,
                    clearHistory: true
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func warmSideQuestionSession(hostId: String, agentId: String) async {
        guard let core = session?.core else { return }
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        let targetAgent = wireAgentId.flatMap { aid in
            fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == aid })
        }
        let provider = targetAgent?.provider ?? effectiveComposerProvider
        var payload: [String: Any] = [
            "host_id": hostId,
            "cwd": cwd,
            "provider": OrbitStageFailoverLogic.wireProviderSlug(for: provider),
        ]
        if let wireAgentId { payload["agent_id"] = wireAgentId }
        if let model = targetAgent?.model ?? effectiveComposerModelId, !model.isEmpty {
            payload["model"] = model
        }
        if let effort = targetAgent?.effort ?? effectiveComposerEffort {
            payload["effort"] = Self.wireEffortKey(effort)
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: data, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.warmSideSessionJson(reqJson: reqJson)
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func promoteSideQuestionToMainSession(
        hostId: String,
        agentId: String,
        threadKey: String,
        text: String
    ) async {
        let promoted = await promoteSideQuestionToSession(
            hostId: hostId,
            agentId: agentId,
            threadKey: threadKey,
            newWorktree: false,
            initialPrompt: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        )
        if !promoted, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sendPromptTextToComposer(text, autoSubmit: false)
        }
    }

    @discardableResult
    public func promoteSideQuestionToSession(
        hostId: String,
        agentId: String,
        threadKey: String,
        newWorktree: Bool,
        initialPrompt: String? = nil
    ) async -> Bool {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        var payload: [String: Any] = [
            "host_id": hostId,
            "cwd": cwd,
            "target": ["kind": newWorktree ? "new_worktree" : "same_directory"],
        ]
        if let wireAgentId { payload["agent_id"] = wireAgentId }
        if !cleanThread.isEmpty && cleanThread != "default" {
            payload["thread_key"] = cleanThread
        }
        if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            payload["initial_prompt"] = prompt
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: data, encoding: .utf8) else { return false }
            let resultJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.promoteSideQuestionToSessionJson(reqJson: reqJson)
            }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            await fleet.refreshSidebar(core: core)
            if let resData = resultJson.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(DecodedPromoteSideQuestionResult.self, from: resData),
               !parsed.agent.agent_id.isEmpty {
                selectSession(hostId: hostId, agentId: parsed.agent.agent_id)
            }
            showToast(
                newWorktree
                    ? OrbitL10n.tr("Promoted /btw thread to new worktree session")
                    : OrbitL10n.tr("Promoted /btw thread to full session"),
                style: .success
            )
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func askSideQuestion(_ question: String) {
        guard let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let agentId = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        Task { @MainActor [weak self] in
            await self?.askSideQuestionScoped(
                hostId: hostId,
                agentId: agentId,
                threadKey: "default",
                question: question,
                contextSnippet: nil
            )
        }
    }

    public func cancelActiveSideQuestion() {
        guard let hostId = resolvedWorkbenchHostId() else { return }
        let agentId = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        cancelSideQuestionScoped(hostId: hostId, agentId: agentId, threadKey: "default")
    }

    public func resetSideQuestion() {
        guard let hostId = resolvedWorkbenchHostId() else { return }
        let agentId = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        Task { @MainActor [weak self] in
            await self?.resetSideQuestionThread(hostId: hostId, agentId: agentId, threadKey: "default")
        }
    }

    public func openSideQuestionWithContext(
        title: String = OrbitL10n.tr("Side Question"),
        contextSnippet: String,
        seedQuestion: String? = nil,
        threadKey explicitThreadKey: String? = nil
    ) {
        guard let scope = activeInspectorScope else { return }
        let threadKey = (explicitThreadKey?.isEmpty == false) ? explicitThreadKey! : "default"
        let normalizedAgentId = Self.normalizedSideQuestionWireAgentId(scope.agentId) ?? ""
        let storageKey = sideQuestionStorageKey(hostId: scope.hostId, agentId: normalizedAgentId, threadKey: threadKey)
        let trimmedContext = contextSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
        let tabId = threadKey == "default"
            ? OrbitSidePanelTabKind.sideQuestion.rawValue
            : "\(OrbitSidePanelTabKind.sideQuestion.rawValue):\(threadKey)"
        let tab = OrbitSidePanelTab(
            id: tabId,
            kind: .sideQuestion,
            title: title,
            targetId: nil,
            threadKey: threadKey,
            hostId: scope.hostId,
            cwd: activeCwd
        )
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
        sidePanel.openTab(tab, in: scope)
        if let seed = seedQuestion?.trimmingCharacters(in: .whitespacesAndNewlines), !seed.isEmpty {
            workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
            Task { @MainActor [weak self] in
                await self?.askSideQuestionScoped(
                    hostId: scope.hostId,
                    agentId: normalizedAgentId,
                    threadKey: threadKey,
                    question: seed,
                    contextSnippet: trimmedContext.isEmpty ? nil : trimmedContext
                )
            }
        } else {
            if !trimmedContext.isEmpty {
                workbench.pendingSideQuestionContextByThreadKey[storageKey] = trimmedContext
                var quotes = workbench.sideQuestionPendingQuotesByThreadKey[storageKey] ?? []
                if !quotes.contains(trimmedContext) {
                    quotes.append(trimmedContext)
                    workbench.sideQuestionPendingQuotesByThreadKey[storageKey] = quotes
                }
            }
            Task { @MainActor [weak self] in
                await self?.warmSideQuestionSession(hostId: scope.hostId, agentId: normalizedAgentId)
            }
            showToast(OrbitL10n.tr("Added context to Side Question"), style: .info)
        }
    }
}
