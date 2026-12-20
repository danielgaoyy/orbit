import AppKit
import Foundation

// MARK: - Composer Draft Persistence, Attachments, Submit, Stop & Active Session Decisions

extension OrbitMacAppStore {
    public func scheduleComposerDraftPersist() {
        guard let core = session?.core else { return }
        composer.schedulePersist(core: core)
        publishLiveComposerDraft(immediate: composer.text.isEmpty)
    }

    public func addDroppedFileAttachments(_ urls: [URL]) {
        let key = composer.activeDraftKey
        guard !key.isEmpty else { return }
        var list = attachmentsByDraftKey[key] ?? []
        for url in urls {
            let path = url.path
            guard !list.contains(where: { $0.referencePath == path }) else { continue }
            list.append(
                OrbitMacComposerAttachment(
                    displayName: OrbitPathLogic.basename(path),
                    referencePath: path,
                    isImage: false
                )
            )
        }
        attachmentsByDraftKey[key] = list
        pruneAttachmentsCacheIfNeeded(keeping: key)
    }

    private func pruneAttachmentsCacheIfNeeded(keeping activeKey: String) {
        guard attachmentsByDraftKey.count > 32 else { return }
        attachmentsByDraftKey = attachmentsByDraftKey.filter { $0.key == activeKey || !$0.value.isEmpty }
        if attachmentsByDraftKey.count > 32 {
            for key in attachmentsByDraftKey.keys where key != activeKey {
                attachmentsByDraftKey.removeValue(forKey: key)
                if attachmentsByDraftKey.count <= 32 { break }
            }
        }
    }

    public func removeAttachment(id: String) {
        let key = composer.activeDraftKey
        guard !key.isEmpty else { return }
        attachmentsByDraftKey[key]?.removeAll { $0.id == id }
    }

    public func attachLatestScreenshotAsync() {
        let targetDraftKey = composer.activeDraftKey
        Task { @MainActor [weak self] in
            let found: (url: URL, data: Data)? = await Task.detached(priority: .userInitiated) {
                guard let url = OrbitMacContextCaptureService.latestScreenshotURL(),
                      let data = try? Data(contentsOf: url) else {
                    return nil
                }
                return (url, data)
            }.value
            guard let self else { return }
            guard let found else {
                self.showToast(OrbitL10n.tr("No recent screenshot found"))
                return
            }
            self.stageClipboardImageAttachment(
                pngData: found.data,
                filename: found.url.lastPathComponent,
                expectedDraftKey: targetDraftKey
            )
        }
    }

    public func stageClipboardTiffImageAttachment(
        tiffData: Data,
        filename: String,
        showFailureToast: Bool = false,
        onSettled: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        let targetDraftKey = composer.activeDraftKey
        Task { @MainActor [weak self] in
            let png: Data? = await Task.detached(priority: .userInitiated) {
                if let direct = NSBitmapImageRep(data: tiffData)?.representation(using: .png, properties: [:]) {
                    return direct
                }
                if let nsImage = NSImage(data: tiffData),
                   let tiff = nsImage.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff) {
                    return rep.representation(using: .png, properties: [:])
                }
                return nil
            }.value
            guard let self else {
                onSettled?(false)
                return
            }
            if let png {
                self.stageClipboardImageAttachment(
                    pngData: png,
                    filename: filename,
                    expectedDraftKey: targetDraftKey,
                    onSettled: onSettled
                )
            } else {
                if showFailureToast {
                    self.showToast(OrbitL10n.tr("No image found on clipboard"))
                }
                onSettled?(false)
            }
        }
    }

    public func stageClipboardImageAttachment(
        pngData: Data,
        filename: String,
        expectedDraftKey: String? = nil,
        onSettled: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        let fallbackHostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        let resolvedDraftKey: String = {
            if let expectedDraftKey, !expectedDraftKey.isEmpty { return expectedDraftKey }
            if !composer.activeDraftKey.isEmpty { return composer.activeDraftKey }
            return OrbitComposerDomainStore.draftKey(hostId: fallbackHostId, agentId: activeScope?.agentId)
        }()
        let targetHostId: String? = {
            if let wire = OrbitComposerDomainStore.wireTarget(forLocalDraftKey: resolvedDraftKey) {
                return wire.hostId
            }
            if resolvedDraftKey.hasPrefix("draft::") {
                let hid = String(resolvedDraftKey.dropFirst("draft::".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !hid.isEmpty { return hid }
            }
            if let sep = resolvedDraftKey.range(of: "::") {
                let hid = String(resolvedDraftKey[..<sep.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !hid.isEmpty { return hid }
            }
            return fallbackHostId
        }()
        guard let desktop = session?.desktop,
              let hostId = targetHostId,
              !hostId.isEmpty else {
            showToast(OrbitL10n.tr("Connect a host before pasting images"))
            onSettled?(false)
            return
        }
        guard !resolvedDraftKey.isEmpty else {
            onSettled?(false)
            return
        }
        let expectedEpoch = composerParity.draftEpochByKey[resolvedDraftKey] ?? 0
        Task { @MainActor [weak self] in
            do {
                async let thumbTask: (image: NSImage?, jpegData: Data?) = Task.detached(priority: .utility) {
                    let img = OrbitMacComposerThumbnailCache.downsampleThumbnail(from: pngData)
                    let data = img?.tiffRepresentation
                        .flatMap { NSBitmapImageRep(data: $0) }?
                        .representation(using: .jpeg, properties: [.compressionFactor: 0.82])
                    return (img, data)
                }.value

                let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.stageHostAttachmentBytes(hostId: hostId, filename: filename, bytes: pngData)
                }
                let thumbResult = await thumbTask
                if let thumbImg = thumbResult.image {
                    OrbitMacComposerThumbnailCache.shared.store(thumbImg, forKey: "\(hostId)::\(staged.path)")
                }
                guard let self, self.session != nil else {
                    onSettled?(false)
                    return
                }
                guard (self.composerParity.draftEpochByKey[resolvedDraftKey] ?? 0) == expectedEpoch else {
                    onSettled?(false)
                    return
                }
                let rich = OrbitMacRichAttachment(
                    kind: .image(thumbnailData: thumbResult.jpegData),
                    displayName: filename,
                    referencePath: staged.path,
                    sizeBytes: staged.sizeBytes,
                    wasStagedToHost: true,
                    isUploading: false
                )
                self.addRichAttachment(rich, forDraftKey: resolvedDraftKey)
                if self.composer.activeDraftKey == resolvedDraftKey {
                    self.showToast(OrbitL10n.fmt("Attached %@", filename))
                }
                onSettled?(true)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
                onSettled?(false)
            }
        }
    }

    public func submitComposerPrompt() async {
        let rawText = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftKey = composer.activeDraftKey
        let attachments = attachmentsByDraftKey[draftKey] ?? []
        guard (!rawText.isEmpty || !attachments.isEmpty),
              let core = session?.core,
              !inFlightSubmitKeys.contains(draftKey) else { return }

        // Capture target synchronously BEFORE the first `await` so session switches mid-flight
        // never misdeliver prompts across sessions.
        let capturedTarget = captureCurrentSubmissionTarget(draftKey: draftKey)

        inFlightSubmitKeys.insert(draftKey)
        defer { inFlightSubmitKeys.remove(draftKey) }

        let composedPrompt: String = {
            guard !attachments.isEmpty else { return rawText }
            let refs = attachments.map { item -> String in
                let escaped = item.referencePath.contains(" ") ? "\"\(item.referencePath)\"" : item.referencePath
                return "@\(escaped)"
            }.joined(separator: " ")
            return rawText.isEmpty ? refs : "\(refs)\n\(rawText)"
        }()

        switch capturedTarget {
        case let .newDraft(snapshot):
            guard let hostId = snapshot.hostId, !hostId.isEmpty else {
                showToast(OrbitL10n.tr("Connect or pair a host first"))
                return
            }
            let createdAgentId: String = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.createSession(
                    req: FfiCreateSessionRequest(
                        hostId: hostId,
                        cwd: snapshot.cwd,
                        extraDirs: [],
                        provider: snapshot.provider,
                        acpAgentId: snapshot.acpAgentId,
                        model: snapshot.model,
                        effort: snapshot.effort,
                        fastMode: snapshot.fastMode,
                        mode: snapshot.mode,
                        initialPrompt: composedPrompt,
                        initialDisplayPrompt: rawText.isEmpty ? nil : rawText,
                        initialBadges: [],
                        worktreeBranch: nil
                    )
                )
            }
            guard !createdAgentId.isEmpty else {
                showToast(OrbitL10n.tr("Failed to start new session"))
                return
            }
            if composer.activeDraftKey == snapshot.draftKey {
                composerParity.activeSlashDirective = nil
            }
            composer.clearDraft(forKey: snapshot.draftKey, core: core)
            publishLiveComposerDraft(forDraftKey: snapshot.draftKey, text: "", immediate: true)
            clearRichAttachments(forDraftKey: snapshot.draftKey)
            promoteDraftSidePanelScope(hostId: hostId, toAgentId: createdAgentId)
            if composer.activeDraftKey == snapshot.draftKey {
                selectSession(hostId: hostId, agentId: createdAgentId)
            }
            await fleet.refreshSidebar(core: core)
            if activeScope == OrbitSessionScopeKey(hostId: hostId, agentId: createdAgentId) {
                revealSessionInSidebar(hostId: hostId, agentId: createdAgentId)
            }

        case let .existingSession(scope, _, capturedDraftKey, _, isBusy, isAwaitingDecision, isPersonalRouter, supportsServerQueue, deliveryBehavior):
            let canonicalScope = resolvedCanonicalScope(for: scope)
            do {
                let dispatchMode = try await dispatchPromptToCapturedSession(
                    scope: canonicalScope,
                    prompt: composedPrompt,
                    displayPrompt: rawText.isEmpty ? nil : rawText,
                    badges: [],
                    isBusy: isBusy,
                    isAwaitingDecision: isAwaitingDecision,
                    isPersonalRouter: isPersonalRouter,
                    supportsServerQueue: supportsServerQueue,
                    deliveryBehavior: deliveryBehavior,
                    steerOverride: nil,
                    core: core
                )
                if composer.activeDraftKey == capturedDraftKey {
                    composerParity.activeSlashDirective = nil
                }
                composer.clearDraft(forKey: capturedDraftKey, core: core)
                publishLiveComposerDraft(forDraftKey: capturedDraftKey, text: "", immediate: true)
                clearRichAttachments(forDraftKey: capturedDraftKey)
                if activeScope == canonicalScope && dispatchMode != .enqueueServer {
                    stageScrollToBottomNonce &+= 1
                }
            } catch {
                lastActionError = error.localizedDescription
                showToast(error.localizedDescription)
            }
        }
    }

    public func stopActiveAgent() {
        guard let core = session?.core, let scope = activeScope else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: scope.hostId, agentId: scope.agentId)
            }
        }
    }

    public func resolvePermission(requestId: String, decision: String) {
        guard let core = session?.core, let scope = activeScope else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.resolvePermission(
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    permissionRequestId: requestId,
                    decision: decision
                )
            }
            guard let self, self.session != nil else { return }
            if let store = self.stagePool.existingStore(for: scope) {
                await store.refreshDelta(core: core)
                if self.activeScope == scope {
                    self.syncDerivedActiveState()
                }
            }
        }
    }

    public func answerPendingQuestion(requestId: String, answers: [[String]]) {
        guard let core = session?.core, let scope = activeScope else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.answerQuestion(
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    questionRequestId: requestId,
                    answers: answers
                )
            }
            guard let self, self.session != nil else { return }
            if let store = self.stagePool.existingStore(for: scope) {
                await store.refreshDelta(core: core)
                if self.activeScope == scope {
                    self.syncDerivedActiveState()
                }
            }
        }
    }

    public func resolvePendingPlanApproval(
        requestId: String,
        action: PlanApprovalAction,
        feedback: String?
    ) {
        guard let core = session?.core, let scope = activeScope else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.resolvePlanApproval(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        permissionRequestId: requestId,
                        action: action,
                        editedPlanMarkdown: nil,
                        feedback: feedback,
                        targetMode: action == .approveAndBuild ? .acceptEdits : nil
                    )
                }
                guard let self, self.session != nil else { return }
                if let store = self.stagePool.existingStore(for: scope) {
                    await store.refreshDelta(core: core)
                    if self.activeScope == scope {
                        self.syncDerivedActiveState()
                    }
                }
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func forkActiveSession(upToSeq: UInt64?, worktree: Bool) {
        guard let core = session?.core, let scope = activeScope else { return }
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
                self.selectSession(hostId: scope.hostId, agentId: result.agent.agentId)
                self.showToast(OrbitL10n.tr("Forked conversation"))
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func previewRewindActiveSession(toSeq: UInt64) async -> FfiRewindPreview? {
        guard let core = session?.core, let scope = activeScope else { return nil }
        return await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            try? core.previewRewindAgent(hostId: scope.hostId, agentId: scope.agentId, toSeq: toSeq)
        }
    }

    public func rewindActiveSession(toBeforeSeq: UInt64, restoreFiles: Bool) async -> Bool {
        guard let core = session?.core, let scope = activeScope else { return false }
        do {
            let result: FfiRewindAgentResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.rewindAgentRequest(
                    req: FfiRewindAgentRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        toBeforeSeq: toBeforeSeq,
                        restoreFiles: restoreFiles,
                        restorePaths: nil
                    )
                )
            }
            if activeScope == scope,
               let restoredPrompt = result.restoredPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
               !restoredPrompt.isEmpty,
               composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                composer.text = restoredPrompt
                composer.schedulePersist(core: core)
                publishLiveComposerDraft(immediate: true)
            }
            if let stageStore = stagePool.existingStore(for: scope) {
                await stageStore.refreshDelta(core: core, forceFull: true)
            }
            await refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
            await fleet.refreshSidebar(core: core)
            syncDerivedActiveState()
            if result.restoredFiles > 0 {
                showToast(OrbitL10n.fmt("Rewound turn and restored %d file(s)", result.restoredFiles))
            } else {
                showToast(OrbitL10n.tr("Rewound conversation"))
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription)
            return false
        }
    }
}
