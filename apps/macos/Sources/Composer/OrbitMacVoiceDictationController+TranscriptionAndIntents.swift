import Foundation

// MARK: - Dual Transcription Pipeline & Voice Intent Execution

extension OrbitMacVoiceDictationController {
    private func isTranscriptionStillCurrent(
        transcriptionId: UInt64,
        expectedRecordingSessionId: UInt64,
        boundScope: RecordingScope,
        in store: OrbitMacAppStore
    ) -> Bool {
        transcriptionSessionId == transcriptionId
            && recordingSessionId == expectedRecordingSessionId
            && matchesActiveScope(boundScope, in: store)
    }

    public func stopAndTranscribe(
        store: OrbitMacAppStore,
        language: String? = nil
    ) async -> OrbitMacVoiceTranscriptionResult? {
        let boundScope = capturedRecordingScope ?? Self.currentScope(for: store)
        let captured = stopRecording()
        let expectedRecordingSessionId = recordingSessionId
        transcriptionSessionId &+= 1
        let myTranscriptionId = transcriptionSessionId

        lastTranscribedScope = boundScope
        guard isTranscriptionStillCurrent(
            transcriptionId: myTranscriptionId,
            expectedRecordingSessionId: expectedRecordingSessionId,
            boundScope: boundScope,
            in: store
        ) else {
            return nil
        }

        let effectiveLanguage = language ?? preferredLanguage
        let hasAudio = !captured.pcm16LeData.isEmpty
        let hasLocalTranscript = !captured.localTranscript.isEmpty

        guard hasAudio || hasLocalTranscript else {
            let msg = OrbitL10n.tr("No speech detected")
            lastError = msg
            store.showToast(msg, style: .info)
            return nil
        }

        isTranscribing = true
        defer {
            if self.transcriptionSessionId == myTranscriptionId {
                self.isTranscribing = false
            }
        }

        let hostId = boundScope.hostId
        let agentId = boundScope.agentId

        // Path 1: Host Whisper / SenseVoice / OpenAI-compatible STT RPC strictly when host voice is enabled.
        if isVoiceEnabledForHost,
           let desktop = store.session?.desktop,
           let hostId,
           hasAudio {
            let pcmData = captured.pcm16LeData
            let sampleRate = captured.sampleRateHz
            do {
                let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    let pcmBase64 = pcmData.base64EncodedString()
                    return try desktop.transcribeVoiceAudioJson(
                        hostId: hostId,
                        pcm16LeBase64: pcmBase64,
                        sampleRateHz: sampleRate,
                        language: effectiveLanguage,
                        agentId: agentId
                    )
                }
                guard isTranscriptionStillCurrent(
                    transcriptionId: myTranscriptionId,
                    expectedRecordingSessionId: expectedRecordingSessionId,
                    boundScope: boundScope,
                    in: store
                ) else {
                    return nil
                }
                if let data = rawJson.data(using: .utf8) {
                    let result = try JSONDecoder().decode(OrbitMacVoiceTranscriptionResult.self, from: data)
                    let trimmedHostText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedHostText.isEmpty || result.parsedIntent != nil {
                        return result
                    }
                    // Host returned `system_client_fallback` with empty text -> parse local transcript on host.
                    if hasLocalTranscript {
                        let parsed = await parseTranscriptWithHostOrLocalFallback(
                            desktop: desktop,
                            hostId: hostId,
                            agentId: agentId,
                            transcript: captured.localTranscript,
                            language: effectiveLanguage,
                            durationMs: captured.durationMs
                        )
                        guard isTranscriptionStillCurrent(
                            transcriptionId: myTranscriptionId,
                            expectedRecordingSessionId: expectedRecordingSessionId,
                            boundScope: boundScope,
                            in: store
                        ) else {
                            return nil
                        }
                        return parsed
                    }
                }
            } catch {
                guard isTranscriptionStillCurrent(
                    transcriptionId: myTranscriptionId,
                    expectedRecordingSessionId: expectedRecordingSessionId,
                    boundScope: boundScope,
                    in: store
                ) else {
                    return nil
                }
                // If host STT failed, seamlessly degrade to on-device SFSpeechRecognizer
                // transcript when captured; otherwise surface the real host error to the user!
                if hasLocalTranscript {
                    let parsed = await parseTranscriptWithHostOrLocalFallback(
                        desktop: desktop,
                        hostId: hostId,
                        agentId: agentId,
                        transcript: captured.localTranscript,
                        language: effectiveLanguage,
                        durationMs: captured.durationMs
                    )
                    guard isTranscriptionStillCurrent(
                        transcriptionId: myTranscriptionId,
                        expectedRecordingSessionId: expectedRecordingSessionId,
                        boundScope: boundScope,
                        in: store
                    ) else {
                        return nil
                    }
                    return parsed
                }
                let msg = error.localizedDescription
                lastError = msg
                store.showToast(msg, style: .error)
                return nil
            }
        }

        // Path 2: On-device Apple SFSpeechRecognizer transcript (host STT disabled or disconnected).
        if hasLocalTranscript {
            if let desktop = store.session?.desktop, let hostId {
                let parsed = await parseTranscriptWithHostOrLocalFallback(
                    desktop: desktop,
                    hostId: hostId,
                    agentId: agentId,
                    transcript: captured.localTranscript,
                    language: effectiveLanguage,
                    durationMs: captured.durationMs
                )
                guard isTranscriptionStillCurrent(
                    transcriptionId: myTranscriptionId,
                    expectedRecordingSessionId: expectedRecordingSessionId,
                    boundScope: boundScope,
                    in: store
                ) else {
                    return nil
                }
                return parsed
            }
            guard isTranscriptionStillCurrent(
                transcriptionId: myTranscriptionId,
                expectedRecordingSessionId: expectedRecordingSessionId,
                boundScope: boundScope,
                in: store
            ) else {
                return nil
            }
            return OrbitMacVoiceTranscriptionResult(
                text: captured.localTranscript,
                language: effectiveLanguage,
                durationMs: UInt64(max(0, captured.durationMs)),
                backendUsed: "apple_speech",
                parsedIntent: nil,
                approvalSafety: nil
            )
        }

        guard isTranscriptionStillCurrent(
            transcriptionId: myTranscriptionId,
            expectedRecordingSessionId: expectedRecordingSessionId,
            boundScope: boundScope,
            in: store
        ) else {
            return nil
        }
        let msg = OrbitL10n.tr("No speech detected")
        lastError = msg
        store.showToast(msg, style: .info)
        return nil
    }

    /// Executes a daemon-parsed voice intent or appends transcribed text cleanly into the Composer.
    /// Verifies that the active `(hostId, agentId, draftKey)` still matches the bound recording scope
    /// before injecting/submitting text or executing `approvePermission` / `denyPermission`.
    public func executeTranscriptionResult(
        _ result: OrbitMacVoiceTranscriptionResult,
        store: OrbitMacAppStore,
        expectedScope: RecordingScope? = nil,
        onAppendText: (String) -> Void,
        onSubmitPrompt: (_ steerOverride: Bool?) -> Void
    ) async {
        let boundScope = expectedScope ?? lastTranscribedScope
        if let boundScope, !matchesActiveScope(boundScope, in: store) {
            return
        }

        let hostId = boundScope?.hostId
            ?? store.activeScope?.hostId
            ?? store.activeComposerHostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
        let agentId = boundScope?.agentId ?? store.activeScope?.agentId

        guard let intent = result.parsedIntent else {
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                store.showToast(OrbitL10n.tr("No speech detected"), style: .info)
            } else {
                onAppendText(trimmed)
            }
            return
        }

        switch intent {
        case let .sendPrompt(text):
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty else {
                store.showToast(OrbitL10n.tr("No speech detected"), style: .info)
                return
            }
            let currentBlank = !store.composer.hasNonWhitespaceText
            let explicitSend = currentBlank
                && spoken.lowercased() != result.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            onAppendText(spoken)
            if explicitSend {
                onSubmitPrompt(nil)
            }

        case let .switchAgent(query):
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            if let modeAlias = Self.resolveVoiceModeAlias(query) {
                if modeAlias == .fullAccess {
                    store.showToast(
                        OrbitL10n.tr("Full Access mode must be enabled manually"),
                        style: .warning
                    )
                    return
                }
                store.selectComposerMode(modeAlias)
                store.showToast(
                    OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(modeAlias)),
                    style: .success
                )
                return
            }
            let lowered = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let hostId,
               let agents = (store.fleet.hostDetailsById[hostId] ?? store.fleet.activeHostDetail)?.agents,
               let matched = agents.first(where: {
                   $0.title.lowercased().contains(lowered)
                       || $0.providerLabel.lowercased().contains(lowered)
                       || $0.agentId.lowercased() == lowered
               }) {
                store.selectSession(hostId: hostId, agentId: matched.agentId)
                let title = matched.title.isEmpty ? matched.providerLabel : matched.title
                store.showToast(OrbitL10n.fmt("Switched to %@", title), style: .success)
            } else {
                store.showToast(OrbitL10n.fmt("Agent not found: %@", query), style: .warning)
            }

        case .readLastReply:
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            guard let replyText = Self.extractLastAssistantReply(from: store.activeStageStore?.turns ?? []),
                  !replyText.isEmpty else {
                store.showToast(OrbitL10n.tr("No assistant reply to read"), style: .info)
                return
            }
            await speakWithHostFallback(
                replyText,
                store: store,
                language: result.language ?? preferredLanguage,
                voiceId: preferredVoiceId
            )

        case .queueStatus:
            let count = store.activeAgent?.queuedPrompts.count ?? 0
            if count == 0 {
                store.showToast(OrbitL10n.tr("No queued prompts"), style: .info)
            } else {
                store.showToast(OrbitL10n.fmt("%d queued prompts", count), style: .info)
            }

        case let .approvePermission(requestId, confirmed):
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            let trimmedRequestId = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
            let safety = result.approvalSafety ?? "requires_visual_confirmation"
            guard !trimmedRequestId.isEmpty,
                  safety == "allowed",
                  confirmed,
                  let desktop = store.session?.desktop,
                  let hostId,
                  let agentId else {
                store.showToast(
                    OrbitL10n.tr("Visual confirmation required for pending permission request"),
                    style: .warning
                )
                return
            }
            do {
                let rawSafety = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.approveVoicePermissionJson(
                        hostId: hostId,
                        agentId: agentId,
                        permissionRequestId: trimmedRequestId,
                        confirmed: true
                    )
                }
                if Self.isVoiceApprovalAllowed(rawJson: rawSafety) {
                    if let core = store.session?.core {
                        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
                        if let stageStore = store.stagePool.existingStore(for: scope) {
                            await stageStore.refreshDelta(core: core)
                        }
                        await store.fleet.refreshHostDetail(hostId: hostId, core: core)
                        store.syncDerivedActiveState()
                    }
                    store.showToast(OrbitL10n.tr("Permission approved by voice"), style: .success)
                } else {
                    store.showToast(
                        OrbitL10n.tr("Visual confirmation required for pending permission request"),
                        style: .warning
                    )
                }
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }

        case let .denyPermission(requestId):
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            let trimmedRequestId = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRequestId.isEmpty,
                  let hostId,
                  let agentId,
                  store.activeScope == OrbitSessionScopeKey(hostId: hostId, agentId: agentId) else {
                return
            }
            let scopedStageStore = store.stagePool.existingStore(
                for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            )
            let pendingAllowedDecisions: [String] = {
                guard let pending = scopedStageStore?.pendingPermissions else { return [] }
                for item in pending {
                    if case let .permissionRequest(_, reqId, _, _, _, allowedDecisions, _, _, _, _, _) = item,
                       reqId == trimmedRequestId {
                        return allowedDecisions
                    }
                }
                return []
            }()
            guard !pendingAllowedDecisions.isEmpty || (scopedStageStore?.pendingPermissions.contains {
                if case let .permissionRequest(_, reqId, _, _, _, _, _, _, _, _, _) = $0 {
                    return reqId == trimmedRequestId
                }
                return false
            } == true) else {
                return
            }
            let denyToken = OrbitMacAppStore.resolveWireDenyDecision(from: pendingAllowedDecisions) ?? "deny"
            store.resolvePermission(requestId: trimmedRequestId, decision: denyToken)
            store.showToast(OrbitL10n.tr("Permission denied by voice"), style: .info)

        case .cancel:
            if let boundScope, !matchesActiveScope(boundScope, in: store) {
                return
            }
            if store.activeAgentBusy {
                store.stopActiveAgent()
                store.showToast(OrbitL10n.tr("Stopped active agent"), style: .info)
            } else {
                store.showToast(OrbitL10n.tr("Voice command canceled"), style: .info)
            }
        }
    }

    private func parseTranscriptWithHostOrLocalFallback(
        desktop: OrbitDesktopCore,
        hostId: String,
        agentId: String?,
        transcript: String,
        language: String?,
        durationMs: Int64
    ) async -> OrbitMacVoiceTranscriptionResult {
        do {
            let parsedJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.parseVoiceTranscriptJson(
                    hostId: hostId,
                    text: transcript,
                    language: language,
                    agentId: agentId
                )
            }
            if let data = parsedJson.data(using: .utf8) {
                return try JSONDecoder().decode(OrbitMacVoiceTranscriptionResult.self, from: data)
            }
        } catch {
            // Fall back cleanly to the captured local transcript if host intent parsing is unavailable.
        }
        return OrbitMacVoiceTranscriptionResult(
            text: transcript,
            language: language,
            durationMs: UInt64(max(0, durationMs)),
            backendUsed: "apple_speech",
            parsedIntent: nil,
            approvalSafety: nil
        )
    }

    private static func isVoiceApprovalAllowed(rawJson: String) -> Bool {
        guard let data = rawJson.data(using: .utf8) else { return false }
        if let decodedString = try? JSONDecoder().decode(String.self, from: data) {
            return decodedString == "allowed"
        }
        struct SafetyEnvelope: Decodable {
            let approvalSafety: String?
            let safety: String?

            private enum CodingKeys: String, CodingKey {
                case approvalSafety = "approval_safety"
                case safety
            }
        }
        if let envelope = try? JSONDecoder().decode(SafetyEnvelope.self, from: data) {
            return envelope.approvalSafety == "allowed" || envelope.safety == "allowed"
        }
        return false
    }

    private static func resolveVoiceModeAlias(_ query: String) -> FfiSessionMode? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch q {
        case "supervised", "always ask", "default", "监督", "始终询问", "確認":
            return .default
        case "auto", "自动", "自動":
            return .auto
        case "edits", "accept edits", "接受编辑", "編集を許可":
            return .acceptEdits
        case "full", "full access", "full-access", "full_access", "yolo", "bypass", "完全访问", "フルアクセス":
            return .fullAccess
        default:
            return nil
        }
    }

    private static func extractLastAssistantReply(from turns: [FfiStageTurn]) -> String? {
        for turn in turns.reversed() {
            if let terminal = turn.terminalReply,
               case let .assistantMessage(_, _, text, _, _, _) = terminal {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let last = turn.lastAssistantReply,
               case let .assistantMessage(_, _, text, _, _, _) = last {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}
