import Foundation
import SwiftUI
import UIKit

extension OrbitIosStore {
    // MARK: - Model, Provider & Mode Configuration

    public func switchDraftProvider(_ provider: FfiProviderKind) {
        guard OrbitAgentLogic.canSwitchProvider(
            selectedAgentId: selectedAgentId,
            activeAgentExists: activeAgent != nil,
            supportsProviderSwitch: true
        ) else {
            showToast(OrbitL10n.tr("Wait for thread to finish loading before switching provider"))
            return
        }
        if isDraftNewSession, let saved = draftSelectionsByHostProvider[draftModelKey(for: provider)] {
            applyModelSelection(
                provider: provider,
                modelId: saved.modelId,
                effort: saved.effort
            )
            return
        }
        let nextCat = catalog(for: provider)
        let defaultModelId = nextCat.configuredDefaultModel
            ?? nextCat.models.first(where: { $0.isDefault })?.id
            ?? nextCat.models.first?.id
        applyModelSelection(
            provider: provider,
            modelId: defaultModelId,
            effort: nil
        )
    }

    func persistHostDefaultComposerSelections() {
        if hostDefaultComposerSelections.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.hostDefaultComposerSelectionsDefaultsKey)
            return
        }
        if let encoded = try? JSONEncoder().encode(hostDefaultComposerSelections) {
            UserDefaults.standard.set(encoded, forKey: Self.hostDefaultComposerSelectionsDefaultsKey)
        }
    }

    public func hostDefaultComposerSelection(
        forHostId hostId: String,
        fallbackCatalogs: [FfiProviderModelCatalog] = []
    ) -> (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = cleanHost.isEmpty ? (selectedHostId ?? "") : cleanHost
        let detailSnap = detail(forHostId: resolvedHost)
        let cardSnap = hosts.first(where: { $0.hostId == resolvedHost }) ?? (resolvedHost == selectedHostId ? activeHost : nil)
        let liveCatalogs = detailSnap?.providerCatalogs ?? []
        let catalogsSource = liveCatalogs.isEmpty
            ? (fallbackCatalogs.isEmpty ? cachedFallbackCatalogs : fallbackCatalogs)
            : liveCatalogs

        func resolveCatalog(for provider: FfiProviderKind) -> FfiProviderModelCatalog {
            if let matched = catalogsSource.first(where: { $0.provider == provider && !$0.models.isEmpty }) {
                return matched
            }
            if let matched = catalogsSource.first(where: { $0.provider == provider }) {
                return matched
            }
            return catalog(for: provider)
        }

        if !resolvedHost.isEmpty, let saved = hostDefaultComposerSelections[resolvedHost] {
            let cat = resolveCatalog(for: saved.provider)
            let spec = saved.modelId.flatMap { id in
                cat.models.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
            }
                ?? (saved.modelId == nil ? (cat.models.first(where: { $0.isDefault }) ?? cat.models.first) : nil)
            let resolvedModel = spec?.id ?? saved.modelId
            let resolvedEffort = resolveSupportedEffortForModel(
                spec: spec,
                desired: saved.effort,
                catalogDefault: cat.configuredDefaultEffort
            )
            return (saved.provider, resolvedModel, resolvedEffort)
        }

        if !resolvedHost.isEmpty, resolvedHost == selectedHostId, isDraftNewSession {
            return (selectedProvider, selectedModel, selectedEffort)
        }

        let installed = detailSnap?.host.availableProviders ?? cardSnap?.availableProviders ?? []
        let defaultProvider: FfiProviderKind = {
            if installed.contains(selectedProvider) {
                return selectedProvider
            }
            if let firstInstalled = installed.first {
                return firstInstalled
            }
            if let firstCat = catalogsSource.first?.provider {
                return firstCat
            }
            return selectedProvider
        }()
        let cat = resolveCatalog(for: defaultProvider)
        if !resolvedHost.isEmpty,
           let draftSaved = draftSelectionsByHostProvider[draftModelKey(hostId: resolvedHost, for: defaultProvider)] {
            return (defaultProvider, draftSaved.modelId, draftSaved.effort)
        }
        let spec = cat.configuredDefaultModel.flatMap { id in
            cat.models.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
        }
            ?? cat.models.first(where: { $0.isDefault })
            ?? cat.models.first
        let defaultModel = spec?.id ?? cat.configuredDefaultModel
        let defaultEffort = resolveSupportedEffortForModel(
            spec: spec,
            desired: cat.configuredDefaultEffort,
            catalogDefault: cat.configuredDefaultEffort
        )
        return (defaultProvider, defaultModel, defaultEffort)
    }

    /// Update host-scoped Default Composer preferences from Settings without ever mutating
    /// or restarting an open live conversation (and respecting the Settings target `hostId`).
    public func setHostDefaultComposerSelection(
        hostId: String,
        provider: FfiProviderKind,
        modelId: String?,
        effort: FfiReasoningEffort?
    ) {
        let trimmedHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = trimmedHost.isEmpty ? (selectedHostId ?? "") : trimmedHost
        let hostCatalog = detail(forHostId: resolvedHost)?.providerCatalogs
            .first(where: { $0.provider == provider && !$0.models.isEmpty })
            ?? cachedFallbackCatalogs.first(where: { $0.provider == provider && !$0.models.isEmpty })
            ?? catalog(for: provider)
        let spec = modelId.flatMap { id in
            hostCatalog.models.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
        }
            ?? (modelId == nil ? (hostCatalog.models.first(where: { $0.isDefault }) ?? hostCatalog.models.first) : nil)
        let resolvedModel = spec?.id ?? modelId
        let resolvedEffort = resolveSupportedEffortForModel(
            spec: spec,
            desired: effort,
            catalogDefault: hostCatalog.configuredDefaultEffort
        )
        if !resolvedHost.isEmpty {
            hostDefaultComposerSelections[resolvedHost] = OrbitHostDefaultComposerSelection(
                provider: provider,
                modelId: resolvedModel,
                effort: resolvedEffort
            )
            persistHostDefaultComposerSelections()
            draftSelectionsByHostProvider[draftModelKey(hostId: resolvedHost, for: provider)] = (resolvedModel, resolvedEffort)
        }
        if !resolvedHost.isEmpty && resolvedHost == selectedHostId && isDraftNewSession {
            hasUserCustomizedDraftModel = true
            selectedProvider = provider
            selectedModel = resolvedModel
            selectedEffort = resolvedEffort
            scheduleRefreshResolvedModelSelection()
            publishLiveComposerDraft(immediate: true)
        }
        hapticLight()
    }

    public func applyModelSelection(
        provider: FfiProviderKind,
        modelId: String?,
        effort: FfiReasoningEffort?
    ) {
        let providerChanged = selectedProvider != provider
        if providerChanged && !OrbitAgentLogic.canSwitchProvider(
            selectedAgentId: selectedAgentId,
            activeAgentExists: activeAgent != nil,
            supportsProviderSwitch: true
        ) {
            showToast(OrbitL10n.tr("Wait for thread to finish loading before switching provider"))
            return
        }
        selectedProvider = provider
        let cat = catalog(for: provider)
        let spec = modelId.flatMap { id in
            cat.models.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
        }
            ?? cat.models.first(where: { $0.isDefault })
            ?? cat.models.first
        selectedModel = spec?.id ?? modelId
        selectedEffort = resolveSupportedEffortForModel(
            spec: spec,
            desired: effort,
            catalogDefault: cat.configuredDefaultEffort
        )
        scheduleRefreshResolvedModelSelection()

        if isDraftNewSession {
            hasUserCustomizedDraftModel = true
            draftSelectionsByHostProvider[draftModelKey(for: provider)] = (selectedModel, selectedEffort)
            publishLiveComposerDraft(immediate: true)
        }

        if let hid = selectedHostId, let aid = selectedAgentId, let core {
            let nextModel = selectedModel
            let nextEffort = selectedEffort
            coreWriteQueue.async { [weak self] in
                if providerChanged {
                    core.switchAgentProvider(
                        hostId: hid,
                        agentId: aid,
                        provider: provider,
                        model: nextModel,
                        effort: nextEffort,
                        acpAgentId: nil
                    )
                } else {
                    core.setAgentConfig(
                        hostId: hid,
                        agentId: aid,
                        model: nextModel,
                        effort: nextEffort
                    )
                }
                Task { @MainActor [weak self] in
                    self?.reloadAgentStage(hostId: hid, agentId: aid)
                    self?.refreshContextOccupancy(force: true)
                }
            }
        }
        hapticLight()
    }

    public func applySessionMode(_ mode: FfiSessionMode) {
        selectedMode = mode
        if isDraftNewSession || selectedAgentId == nil {
            if mode != .plan {
                setDefaultPermissionMode(mode)
            }
            publishLiveComposerDraft(immediate: true)
            return
        }
        if let hid = selectedHostId, let aid = selectedAgentId, let core {
            coreWriteQueue.async { [weak self] in
                core.setSessionMode(hostId: hid, agentId: aid, mode: mode)
                Task { @MainActor [weak self] in
                    self?.reloadAgentStage(hostId: hid, agentId: aid)
                    self?.refreshContextOccupancy(force: true)
                }
            }
        }
        hapticLight()
    }

    // MARK: - Composer Context & Prompt Submission

    public func toggleContextItem(_ item: ComposerContextItem) {
        if let idx = attachedContexts.firstIndex(of: item) {
            attachedContexts.remove(at: idx)
        } else {
            attachedContexts.append(item)
        }
        hapticLight()
    }

    public func removeContextItem(_ item: ComposerContextItem) {
        attachedContexts.removeAll(where: { $0.id == item.id })
        composerUploadStates.removeValue(forKey: item.id)
        failedUploadPayloadsByContextId.removeValue(forKey: item.id)
        hapticLight()
    }

    public func removeQuotedSnippet(_ snippet: QuotedDiffSnippet) {
        quotedDiffSnippets.removeAll(where: { $0.id == snippet.id })
        hapticLight()
    }

    static let maxAttachmentBytes = OrbitComposerLogic.maxAttachmentBytes
    static let maxInlineTextFileBytes = 64 * 1024

    public func attachImage(
        filename: String, uploadData: Data, previewData: Data,
        expectedHostId: String? = nil, expectedDraftScopeKey: String? = nil
    ) {
        guard matchesAttachmentScope(hostId: expectedHostId, draftScopeKey: expectedDraftScopeKey) else {
            showToast(OrbitL10n.tr("Conversation changed before the image could be attached."), isWarning: true)
            return
        }
        guard !uploadData.isEmpty else {
            showToast(OrbitL10n.tr("Selected image is empty"))
            return
        }
        guard !OrbitComposerLogic.attachmentExceedsLimit(uploadData.count, maxBytes: Self.maxAttachmentBytes) else {
            showToast(OrbitL10n.tr("Image exceeds 25 MB limit"))
            return
        }

        let itemId = UUID().uuidString
        guard let hid = selectedHostId else {
            if hasDemoStageOverlay {
                attachedContexts.append(
                    .stagedImage(
                        id: itemId,
                        filename: filename,
                        remotePath: "/demo/\(filename)",
                        previewData: previewData,
                        sizeBytes: uploadData.count,
                        isUploading: false
                    )
                )
                hapticLight()
            } else {
                presentSheetSafely(.qrPair)
            }
            return
        }

        attachedContexts.append(
            .stagedImage(
                id: itemId,
                filename: filename,
                remotePath: nil,
                previewData: previewData,
                sizeBytes: uploadData.count,
                isUploading: true
            )
        )
        hapticLight()

        let mime = filename.lowercased().hasSuffix(".png") ? "image/png" : "image/jpeg"
        performRemoteStage(
            hostId: hid,
            contextId: "img:\(itemId)",
            filename: filename,
            mimeType: mime,
            data: uploadData
        ) { staged in
            .stagedImage(
                id: itemId,
                filename: staged.filename,
                remotePath: staged.path,
                previewData: previewData,
                sizeBytes: Int(staged.sizeBytes),
                isUploading: false
            )
        }
    }

    func matchesAttachmentScope(hostId: String?, draftScopeKey: String?) -> Bool {
        (hostId == nil || selectedHostId == hostId) &&
            (draftScopeKey == nil || composerDraftScopeKey == draftScopeKey)
    }

    public func attachFile(
        filename: String,
        mimeType: String?,
        data: Data,
        isImageHint: Bool,
        expectedHostId: String? = nil,
        expectedDraftScopeKey: String? = nil
    ) {
        guard matchesAttachmentScope(hostId: expectedHostId, draftScopeKey: expectedDraftScopeKey) else {
            showToast(OrbitL10n.tr("Conversation changed before attachments could be imported."), isWarning: true)
            return
        }
        guard !data.isEmpty else {
            showToast(OrbitL10n.fmt("%@ is empty", filename))
            return
        }
        guard !OrbitComposerLogic.attachmentExceedsLimit(data.count, maxBytes: Self.maxAttachmentBytes) else {
            showToast(OrbitL10n.fmt("%@ exceeds 25 MB limit", filename))
            return
        }

        if isImageHint {
            let hostId = expectedHostId ?? selectedHostId
            let scopeKey = expectedDraftScopeKey ?? composerDraftScopeKey
            Task { @MainActor [weak self] in
                let normalized = await Task.detached(priority: .userInitiated) {
                    OrbitAttachmentNormalizer.normalizeImageData(data)
                }.value
                guard let self else { return }
                guard self.matchesAttachmentScope(hostId: hostId, draftScopeKey: scopeKey) else {
                    self.showToast(OrbitL10n.tr("Conversation changed before the image could be attached."), isWarning: true)
                    return
                }
                if let normalized {
                    let base = (filename as NSString).deletingPathExtension
                    let jpgName = base.isEmpty ? "image.jpg" : "\(base).jpg"
                    self.attachImage(
                        filename: jpgName,
                        uploadData: normalized.uploadData,
                        previewData: normalized.previewData,
                        expectedHostId: hostId, expectedDraftScopeKey: scopeKey
                    )
                } else {
                    self.stageOpaqueFile(
                        filename: filename,
                        mimeType: mimeType,
                        data: data,
                        expectedHostId: hostId,
                        expectedDraftScopeKey: scopeKey
                    )
                }
            }
            return
        }

        if data.count <= Self.maxInlineTextFileBytes,
           !data.contains(0),
           let text = String(data: data, encoding: .utf8) {
            let lineCount = text.split(separator: "\n", omittingEmptySubsequences: false).count
            attachedContexts.append(
                .inlineFile(
                    id: UUID().uuidString,
                    filename: filename,
                    content: text,
                    lineCount: lineCount,
                    sizeBytes: data.count
                )
            )
            hapticLight()
            return
        }

        stageOpaqueFile(
            filename: filename,
            mimeType: mimeType,
            data: data,
            expectedHostId: expectedHostId,
            expectedDraftScopeKey: expectedDraftScopeKey
        )
    }

    func stageOpaqueFile(
        filename: String,
        mimeType: String?,
        data: Data,
        expectedHostId: String? = nil,
        expectedDraftScopeKey: String? = nil
    ) {
        guard matchesAttachmentScope(hostId: expectedHostId, draftScopeKey: expectedDraftScopeKey) else {
            showToast(OrbitL10n.tr("Conversation changed before attachments could be imported."), isWarning: true)
            return
        }
        let itemId = UUID().uuidString
        guard let hid = selectedHostId else {
            if hasDemoStageOverlay {
                attachedContexts.append(
                    .stagedFile(
                        id: itemId,
                        filename: filename,
                        remotePath: "/demo/\(filename)",
                        sizeBytes: data.count,
                        isUploading: false
                    )
                )
                hapticLight()
            } else {
                presentSheetSafely(.qrPair)
            }
            return
        }

        attachedContexts.append(
            .stagedFile(
                id: itemId,
                filename: filename,
                remotePath: nil,
                sizeBytes: data.count,
                isUploading: true
            )
        )
        hapticLight()

        performRemoteStage(
            hostId: hid,
            contextId: "sfile:\(itemId)",
            filename: filename,
            mimeType: mimeType,
            data: data
        ) { staged in
            .stagedFile(
                id: itemId,
                filename: staged.filename,
                remotePath: staged.path,
                sizeBytes: Int(staged.sizeBytes),
                isUploading: false
            )
        }
    }

    func performRemoteStage(
        hostId: String,
        contextId: String,
        filename: String,
        mimeType: String?,
        data: Data,
        buildCompletedItem: @escaping @MainActor (FfiStagedAttachment) -> ComposerContextItem
    ) {
        composerUploadStates[contextId] = .uploading
        failedUploadPayloadsByContextId.removeValue(forKey: contextId)
        let coreRef = self.core
        Task { @MainActor [weak self] in
            do {
                let staged: FfiStagedAttachment = try await Task.detached(priority: .userInitiated) {
                    guard let coreRef else {
                        throw NSError(
                            domain: "Orbit",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Core unavailable"]
                        )
                    }
                    return try coreRef.stageAttachment(
                        hostId: hostId,
                        filename: filename,
                        mimeType: mimeType,
                        bytes: data
                    )
                }.value
                guard let self else { return }
                self.composerUploadStates[contextId] = .uploaded
                self.failedUploadPayloadsByContextId.removeValue(forKey: contextId)
                let completedItem = buildCompletedItem(staged)
                if let idx = self.attachedContexts.firstIndex(where: { $0.id == contextId }) {
                    self.attachedContexts[idx] = completedItem
                } else {
                    // User switched threads mid-upload: patch the saved draft so returning to it
                    // does not leave Send permanently blocked on a spinning upload chip.
                    for (scopeKey, var draft) in self.composerDraftsByScope {
                        if let idx = draft.attachedContexts.firstIndex(where: { $0.id == contextId }) {
                            draft.attachedContexts[idx] = completedItem
                            self.composerDraftsByScope[scopeKey] = draft
                            break
                        }
                    }
                }
            } catch {
                let errorDetail: String
                if case let FfiOrbitError.Core(detail) = error {
                    errorDetail = detail
                } else {
                    errorDetail = OrbitErrorFormatter.humanize(error)
                }
                guard let self else { return }
                self.composerUploadStates[contextId] = .failed(errorDetail)
                self.failedUploadPayloadsByContextId[contextId] = OrbitFailedAttachmentPayload(
                    hostId: hostId,
                    contextId: contextId,
                    filename: filename,
                    mimeType: mimeType,
                    data: data,
                    completedItem: buildCompletedItem
                )
                let clearUploading: (ComposerContextItem) -> ComposerContextItem = { item in
                    switch item {
                    case let .stagedImage(id, fname, remotePath, previewData, sizeBytes, _):
                        return .stagedImage(
                            id: id,
                            filename: fname,
                            remotePath: remotePath,
                            previewData: previewData,
                            sizeBytes: sizeBytes,
                            isUploading: false
                        )
                    case let .stagedFile(id, fname, remotePath, sizeBytes, _):
                        return .stagedFile(
                            id: id,
                            filename: fname,
                            remotePath: remotePath,
                            sizeBytes: sizeBytes,
                            isUploading: false
                        )
                    default:
                        return item
                    }
                }
                var updatedActive = false
                if let idx = self.attachedContexts.firstIndex(where: { $0.id == contextId }) {
                    self.attachedContexts[idx] = clearUploading(self.attachedContexts[idx])
                    updatedActive = true
                } else {
                    for (scopeKey, var draft) in self.composerDraftsByScope {
                        if let idx = draft.attachedContexts.firstIndex(where: { $0.id == contextId }) {
                            draft.attachedContexts[idx] = clearUploading(draft.attachedContexts[idx])
                            self.composerDraftsByScope[scopeKey] = draft
                            break
                        }
                    }
                }
                if updatedActive {
                    self.hapticWarning()
                    self.showToast(OrbitL10n.fmt("Upload failed (tap chip to retry): %@", errorDetail))
                }
            }
        }
    }

    public func retryAttachmentUpload(contextId: String) {
        guard let payload = failedUploadPayloadsByContextId[contextId] else { return }
        if let idx = attachedContexts.firstIndex(where: { $0.id == contextId }) {
            switch attachedContexts[idx] {
            case let .stagedImage(id, fname, remotePath, previewData, sizeBytes, _):
                attachedContexts[idx] = .stagedImage(
                    id: id,
                    filename: fname,
                    remotePath: remotePath,
                    previewData: previewData,
                    sizeBytes: sizeBytes,
                    isUploading: true
                )
            case let .stagedFile(id, fname, remotePath, sizeBytes, _):
                attachedContexts[idx] = .stagedFile(
                    id: id,
                    filename: fname,
                    remotePath: remotePath,
                    sizeBytes: sizeBytes,
                    isUploading: true
                )
            default:
                break
            }
        }
        performRemoteStage(
            hostId: payload.hostId,
            contextId: payload.contextId,
            filename: payload.filename,
            mimeType: payload.mimeType,
            data: payload.data,
            buildCompletedItem: payload.completedItem
        )
    }

    public func registerInlineMention(token: String, item: ComposerContextItem) {
        if let idx = registeredInlineMentions.firstIndex(where: { $0.token == token }) {
            registeredInlineMentions[idx] = InlineMentionRegistration(token: token, item: item)
        } else {
            registeredInlineMentions.append(InlineMentionRegistration(token: token, item: item))
        }
        hapticLight()
    }

    public func requestComposerFocus() {
        composerFocusNonce &+= 1
    }

    public func requestComposerBlur() {
        composerState.requestBlur()
    }

    func mergedContextsResolvingInlineMentions(
        for text: String,
        baseContexts: [ComposerContextItem]
    ) -> [ComposerContextItem] {
        var merged = baseContexts
        for reg in registeredInlineMentions {
            guard OrbitComposerLogic.containsWholeToken(text, token: reg.token) else { continue }
            if !merged.contains(where: { $0.id == reg.item.id }) {
                merged.append(reg.item)
            }
        }
        return merged
    }

    public func applyQuickWorkflow(_ directive: OrbitSlashDirective?, promptText: String = "") {
        slashDirective = directive
        if !promptText.isEmpty {
            composerText = promptText
        }
        requestComposerFocus()
        hapticLight()
    }

    public func filterSlashCommands(query: String) -> [FfiSlashCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return slashCommands }
        let normalized = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        var prefixMatches: [FfiSlashCommand] = []
        var substringMatches: [FfiSlashCommand] = []
        for cmd in slashCommands {
            let cmdName = cmd.command.lowercased()
            let cmdBare = cmdName.hasPrefix("/") ? String(cmdName.dropFirst()) : cmdName
            let idLower = cmd.id.lowercased()
            if cmdBare.hasPrefix(normalized) || idLower.hasPrefix(normalized) {
                prefixMatches.append(cmd)
            } else if cmdBare.contains(normalized)
                || idLower.contains(normalized)
                || cmd.description.lowercased().contains(normalized) {
                substringMatches.append(cmd)
            }
        }
        return prefixMatches + substringMatches
    }

    public func rankMentionCandidates(query: String, limit: UInt32 = 11) -> [FfiMentionCandidate] {
        guard let core, let hid = selectedHostId else { return [] }
        return core.rankMentionCandidatesWithWorkspace(
            hostId: hid,
            cwd: activeCwd,
            query: query,
            limit: limit,
            workspaceId: composerWorkspaceId,
            activeAgentId: selectedAgentId
        )
    }

    public func rankMentionCandidatesAsync(
        query: String,
        limit: UInt32 = 11,
        completion: @escaping @MainActor ([FfiMentionCandidate]) -> Void
    ) {
        guard let core, let hid = selectedHostId else {
            completion([])
            return
        }
        mentionRankGen &+= 1
        let gen = mentionRankGen
        let cwd = activeCwd
        let wsId = composerWorkspaceId
        let aid = selectedAgentId
        Task { @MainActor [weak self] in
            let ranked: [FfiMentionCandidate] = await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.rankMentionCandidatesWithWorkspace(
                    hostId: hid,
                    cwd: cwd,
                    query: query,
                    limit: limit,
                    workspaceId: wsId,
                    activeAgentId: aid
                )
            }
            guard let self,
                  self.core === core,
                  self.mentionRankGen == gen,
                  self.selectedHostId == hid,
                  self.selectedAgentId == aid,
                  self.activeCwd == cwd,
                  self.composerWorkspaceId == wsId else { return }
            completion(ranked)
        }
    }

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
        let mergedContexts = mergedContextsResolvingInlineMentions(
            for: draftText,
            baseContexts: attachedContexts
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
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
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
        let inputs = buildFfiComposerInputs(contexts: mergedContexts, quotes: draftQuotes)
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            let outcome: (preview: FfiComposedPrompt, startedGoal: FfiGoalRunRecord?) = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                let preview = core.composePrompt(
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
                guard !preview.isEmpty, !preview.isBtw else {
                    return (preview, nil)
                }
                var startedGoal: FfiGoalRunRecord? = nil
                if preview.effectiveDirective == .goal {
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
                        queueId: item.id
                    )
                }
                return (preview, startedGoal)
            }
            guard let self, self.core === core else { return }
            guard !outcome.preview.isEmpty, !outcome.preview.isBtw else {
                self.removeQueuedPrompt(item, inKey: key)
                if outcome.preview.isBtw {
                    self.showToast(OrbitL10n.tr("Side question (/btw) cannot be queued"))
                }
                return
            }
            if let record = outcome.startedGoal {
                if self.selectedHostId == hid, self.hostSelectionEpoch == hostEpoch {
                    self.upsertGoalRecord(record)
                }
                self.reloadHostDetail(hid)
            }
            self.showToast(OrbitL10n.tr("Queued next prompt"))
        }
    }

    public func editQueuedPrompt(_ item: QueuedPromptItem) {
        guard let hid = selectedHostId, let aid = selectedAgentId, let key = activeAgentQueueKey else { return }
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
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
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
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

        if currentHostDetail?.host.supportsServerQueue == true, let core = core {
            let providerSnap = selectedProvider
            let cwdSnap = activeCwd
            let inputs = buildFfiComposerInputs(
                contexts: combined.attachedContexts,
                quotes: combined.quotedDiffSnippets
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
        if currentHostDetail?.host.supportsServerQueue == true {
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
                  var detail = currentHostDetail,
                  let idx = detail.agents.firstIndex(where: { $0.agentId == agentId }) {
            transform(&detail.agents[idx].queuedPrompts)
            currentHostDetail = detail
        }
    }

    public func sendQueuedPromptNow(_ item: QueuedPromptItem) {
        let host = currentHostDetail?.host ?? activeHost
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
        let host = currentHostDetail?.host ?? activeHost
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

    public func setFastMode(_ enabled: Bool) {
        fastModeEnabled = enabled
        if let hid = selectedHostId, let aid = selectedAgentId, let core {
            coreWriteQueue.async {
                core.setAgentFastMode(hostId: hid, agentId: aid, fastMode: enabled)
            }
        } else {
            publishLiveComposerDraft(immediate: true)
        }
        hapticLight()
        showToast(enabled ? OrbitL10n.tr("Fast Mode enabled") : OrbitL10n.tr("Fast Mode disabled"))
    }

    nonisolated static func wireLocaleFromIosCode(_ code: String) -> String? {
        switch code {
        case "": return "system"
        case "zh-Hans": return "zh-CN"
        case "en", "ja", "zh-CN", "system": return code
        default: return nil
        }
    }

    static func iosLanguageCodeFromWireLocale(_ wire: String) -> String? {
        switch wire {
        case "system", "": return ""
        case "zh-CN", "zh-Hans": return "zh-Hans"
        case "en": return "en"
        case "ja": return "ja"
        default: return nil
        }
    }

    public func setPreferredLanguage(_ code: String) {
        preferredLanguageCode = code
        UserDefaults.standard.set(code, forKey: Self.preferredLanguageDefaultsKey)
        if code.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        }
        OrbitL10n.invalidateCache()
        stageState.refreshFlattenedRowsForLocaleChange()
        if let wireLocale = Self.wireLocaleFromIosCode(code) {
            updateUiPreferencesPatch(FfiClientUiPreferencesPatch(locale: wireLocale))
        }
        hapticLight()
    }

    public func setDefaultSendBehavior(_ behavior: OrbitComposerDeliveryBehavior) {
        composerState.deliveryBehavior = behavior
        UserDefaults.standard.set(
            behavior.rawValue,
            forKey: OrbitComposerState.defaultSendBehaviorDefaultsKey
        )
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(activeTurnSendBehavior: behavior.ffiSendBehavior)
        )
    }

    public func setAppearanceMode(_ raw: String) {
        let normalized = OrbitAppearanceMode.fromStorage(raw).rawValue
        UserDefaults.standard.set(normalized, forKey: "orbit.appearance")
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(themeMode: normalized))
    }

    public func addExtraDirectory(_ dir: String) {
        let trimmed = OrbitPathLogic.normalizePath(dir)
        guard !trimmed.isEmpty, !activeExtraDirs.contains(trimmed) else { return }
        activeExtraDirs.append(trimmed)
        requestGitReposInspection(for: activeCwd)
        hapticLight()
    }

    public func removeExtraDirectory(_ dir: String) {
        activeExtraDirs.removeAll { $0 == dir }
        hapticLight()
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

    func buildFfiComposerInputs(
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet]
    ) -> (contexts: [FfiComposerContextInput], quotes: [FfiComposerQuoteInput], pastes: [FfiComposerPasteInput]) {
        var ffiContexts: [FfiComposerContextInput] = []
        var ffiPastes: [FfiComposerPasteInput] = []

        for ctx in contexts {
            switch ctx {
            case let .file(path):
                ffiContexts.append(.workspaceFile(path: path))
            case let .gitDiff(staged, label):
                let diffText: String? = (staged == gitStagedMode) ? activeScopedGitReview?.rawDiff : nil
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

    func composePromptDraft(
        hostId hid: String,
        rawInput: String,
        explicitDirective: OrbitSlashDirective?,
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet]
    ) -> FfiComposedPrompt? {
        guard let core else { return nil }
        let inputs = buildFfiComposerInputs(contexts: contexts, quotes: quotes)
        return core.composePrompt(
            req: FfiComposePromptRequest(
                provider: selectedProvider,
                rawText: rawInput,
                explicitDirective: explicitDirective?.ffiValue,
                hostId: hid,
                cwd: activeCwd,
                contexts: inputs.contexts,
                quotes: inputs.quotes,
                pastes: inputs.pastes
            )
        )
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
        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let stagedModeSnap = gitStagedMode
        let shouldRefreshGitDiff = activeScopedGitReview == nil || !OrbitPathLogic.areCanonicalPathsEqual(activeScopedGitReview?.cwd ?? "", cwdSnap)
        let inputs = buildFfiComposerInputs(contexts: contexts, quotes: quotes)
        let needsGitDiff = explicitDirective == .review
            || OrbitComposerLogic.matchesLeadingSlashCommand(rawInput, command: "/review")
            || contexts.contains {
                if case .gitDiff = $0 { return true }
                return false
            }

        let extraDirsSnap = activeExtraDirs
        let modelSnap = selectedModel
        let effortSnap = selectedEffort
        let fastModeSnap = fastModeEnabled
        let modeSnap = selectedMode
        let useWorktreeSnap = draftUseWorktree
        let isGitRepoSnap = isActiveCwdGitRepo
        let worktreeRepoPathSnap = draftWorktreeRepoPath
        let targetWsId = draftWorkspaceId

        coreWriteQueue.async { [weak self] in
            var refreshedGitReview: FfiGitReview? = nil
            if needsGitDiff && shouldRefreshGitDiff {
                core.fetchGitStatus(hostId: hid, cwd: cwdSnap)
                core.fetchGitDiff(hostId: hid, cwd: cwdSnap, path: nil, staged: stagedModeSnap)
                refreshedGitReview = core.gitReview(hostId: hid, cwd: cwdSnap, path: nil)
            }

            let composed = core.composePrompt(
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

            Task { @MainActor [weak self] in
                guard let self else { return }
                if let refreshedGitReview,
                   self.selectedHostId == hid,
                   OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwdSnap) {
                    self.gitReview = refreshedGitReview
                }
                guard !composed.isEmpty else { return }

                if composed.isBtw {
                    let q = (composed.btwQuestion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    self.openSideQuestion(prefillAndSubmit: q.isEmpty ? nil : q)
                    return
                }

                if composed.effectiveDirective == .plan, self.selectedMode != .plan {
                    self.applySessionMode(.plan)
                }

                if composed.isCompact {
                    guard let aid = agentId else {
                        self.hapticWarning()
                        self.showToast(OrbitL10n.tr("Start a session first to compact context"))
                        return
                    }
                    self.coreWriteQueue.async { [weak self] in
                        core.sendPromptWithMeta(
                            hostId: hid,
                            agentId: aid,
                            prompt: composed.wirePrompt,
                            displayPrompt: composed.displayPrompt,
                            badges: composed.badges
                        )
                        Task { @MainActor [weak self] in
                            if aid == self?.selectedAgentId {
                                self?.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        }
                    }
                    return
                }

                if let aid = agentId {
                    self.lastKnownRunningByAgentKey["\(hid)::\(aid)"] = true
                    self.appendOptimisticUserPromptIfNeeded(
                        hostId: hid,
                        agentId: aid,
                        text: composed.displayPrompt,
                        badges: composed.badges
                    )
                    let goalObjectiveToStart: String? = (composed.effectiveDirective == .goal)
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
                        core.sendPromptWithMeta(
                            hostId: hid,
                            agentId: aid,
                            prompt: composed.wirePrompt,
                            displayPrompt: composed.displayPrompt,
                            badges: composed.badges
                        )
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if let record = startedGoal {
                                self.upsertGoalRecord(record)
                                self.reloadHostDetail(hid)
                            }
                            if aid == self.selectedAgentId {
                                self.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        }
                    }
                } else {
                    let canWorktree = OrbitComposerLogic.canCreateWorktreeSession(
                        isWorktreeMode: useWorktreeSnap,
                        isGitRepo: isGitRepoSnap
                    )
                    if useWorktreeSnap && !canWorktree {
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
                        mode: modeSnap,
                        initialPrompt: composed.wirePrompt,
                        initialDisplayPrompt: composed.displayPrompt,
                        initialBadges: composed.badges,
                        worktreeBranch: (canWorktree && useWorktreeSnap) ? "auto" : nil
                    )
                    self.isStageHydrating = true
                    self.coreWriteQueue.async { [weak self] in
                        let createdId = core.createSessionInWorkspace(
                            req: req,
                            workspaceId: targetWsId,
                            handle: nil,
                            autoCluster: false
                        )
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let newId = createdId
                            if !newId.isEmpty {
                                let prevScope = self.activeComposerScopeKey
                                self.draftWorkspaceId = nil
                                self.draftWorktreeRepoPath = nil
                                self.lastKnownRunningByAgentKey["\(hid)::\(newId)"] = true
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
                                UserDefaults.standard.set(newId, forKey: Self.lastSelectedAgentIdDefaultsKey)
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
                            } else {
                                self.isStageHydrating = false
                                // Restore cleared draft when session creation fails so the prompt is never lost.
                                if self.selectedHostId == hid && self.selectedAgentId == nil && self.composerText.isEmpty {
                                    self.composerText = rawInput
                                    self.slashDirective = explicitDirective
                                    self.attachedContexts = contexts
                                    self.quotedDiffSnippets = quotes
                                }
                                self.hapticWarning()
                                self.showToast(OrbitL10n.tr("Could not start session — check host connection"), isWarning: true)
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
        return try await Task.detached(priority: .userInitiated) {
            try core.previewWorktreeHandoff(req: req)
        }.value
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
        let outcome = try await Task.detached(priority: .userInitiated) {
            try core.executeWorktreeHandoff(req: req)
        }.value
        hapticSuccess()
        showToast(outcome.summary.isEmpty ? OrbitL10n.tr("Handoff completed") : outcome.summary)
        refreshGitReview()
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
