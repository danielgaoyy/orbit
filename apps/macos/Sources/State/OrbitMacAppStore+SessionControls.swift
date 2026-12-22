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
                onSettled?(true)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
                onSettled?(false)
            }
        }
    }

    func computeActiveSubagentMiniSummaries() -> [OrbitActiveSubagentMiniSummary] {
        guard workspacePanel == .conversation,
              !isDraftNewSession,
              let scope = activeScope else {
            return []
        }
        let hostsById = Dictionary(uniqueKeysWithValues: fleet.hosts.map { ($0.hostId, $0) })
        let insightsSubagents = activeStageStore?.insights?.subagents ?? []
        let all = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: scope.hostId,
            parentAgentId: scope.agentId,
            hostDetailsById: fleet.hostDetailsById,
            hostsById: hostsById,
            insightsSubagents: insightsSubagents,
            archivedProviderSubagentKeys: ui.archivedProviderSubagentKeys
        )
        let active = all.filter(\.isActive)
        guard !active.isEmpty else { return [] }
        let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(all)
        return active.map { item in
            OrbitActiveSubagentMiniSummary(
                id: item.id,
                hostId: item.hostId,
                targetAgentId: item.childAgentId ?? item.providerSubagentId ?? item.id,
                title: item.title,
                role: item.role,
                isAwaitingPermission: item.status == .awaitingPermission,
                avatarSeed: item.avatarSeed,
                avatarAsset: avatarsById[item.id],
                avatarStatus: item.avatarStatus
            )
        }
    }

    func applyFastModeSlashAction(
        _ action: FfiFastModeSlashAction,
        targetScope target: SubmissionTarget
    ) {
        switch target {
        case let .existingSession(scope, _, _, provider, _, _, _, _, _):
            let canonical = resolvedCanonicalScope(for: scope)
            let agent = fleet.hostDetailsById[canonical.hostId]?.agents.first(where: { $0.agentId == canonical.agentId })
                ?? stagePool.existingStoreUntracked(for: canonical)?.agentCard
            let effectiveProvider = agent?.provider ?? provider
            let catalog = providerCatalogs(forHostId: canonical.hostId).first(where: { $0.provider == effectiveProvider })
            let spec = OrbitMacComposerLogic.resolveActiveModelSpec(modelId: agent?.model, catalog: catalog)
            guard OrbitMacComposerLogic.modelSupportsFastMode(provider: effectiveProvider, spec: spec) else {
                showToast(OrbitL10n.tr("Fast Mode is not supported by the active model"), style: .info)
                return
            }
            let currentEnabled = agent?.fastMode ?? false
            let nextEnabled: Bool = {
                switch action {
                case .enable: return true
                case .disable: return false
                case .toggle: return !currentEnabled
                }
            }()
            if let core = session?.core {
                Task { @MainActor [weak self] in
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.setAgentFastMode(hostId: canonical.hostId, agentId: canonical.agentId, fastMode: nextEnabled)
                    }
                    guard let self, self.session != nil else { return }
                    await self.refreshAndReconcileHostDetail(hostId: canonical.hostId, core: core)
                    if let stage = self.stagePool.existingStore(for: canonical) {
                        await stage.refreshDelta(core: core)
                    }
                    self.syncDerivedActiveState()
                }
            }
            showToast(
                nextEnabled ? OrbitL10n.tr("Fast Mode enabled") : OrbitL10n.tr("Fast Mode disabled"),
                style: .info
            )

        case let .newDraft(snapshot):
            let catalog = providerCatalogs(forHostId: snapshot.hostId).first(where: { $0.provider == snapshot.provider })
            let spec = OrbitMacComposerLogic.resolveActiveModelSpec(modelId: snapshot.model, catalog: catalog)
            guard OrbitMacComposerLogic.modelSupportsFastMode(provider: snapshot.provider, spec: spec) else {
                showToast(OrbitL10n.tr("Fast Mode is not supported by the active model"), style: .info)
                return
            }
            let currentEnabled = snapshot.fastMode ?? draftFastModeByProvider[snapshot.provider] ?? false
            let nextEnabled: Bool = {
                switch action {
                case .enable: return true
                case .disable: return false
                case .toggle: return !currentEnabled
                }
            }()
            draftFastModeByProvider[snapshot.provider] = nextEnabled
            if draftProvider == snapshot.provider {
                draftFastMode = nextEnabled
            }
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(fastModeChanged: true)
            showToast(
                nextEnabled ? OrbitL10n.tr("Fast Mode enabled") : OrbitL10n.tr("Fast Mode disabled"),
                style: .info
            )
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
            let stageStore = stagePool.existingStore(for: scope)
            Task { @MainActor [weak self, weak stageStore] in
                guard let self else { return }
                await withTaskGroup(of: Void.self) { group in
                    if let stageStore {
                        group.addTask { @MainActor in
                            await stageStore.refreshDelta(core: core, forceFull: true)
                        }
                    }
                    group.addTask { @MainActor in
                        await self.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                    }
                    group.addTask { @MainActor in
                        await self.fleet.refreshSidebar(core: core)
                    }
                }
                guard self.session != nil else { return }
                self.syncDerivedActiveState()
            }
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
