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

    // MARK: - Composer Context & Attachments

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
                let normalized = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    OrbitAttachmentNormalizer.normalizeImageData(data)
                }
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
            guard let self else { return }
            do {
                let staged: FfiStagedAttachment = try await self.runOnCoreRpcQueue(lane: .userInitiated) {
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
                }
                guard self.core === coreRef else { return }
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
                guard self.core === coreRef else { return }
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
        let isDraft = isDraftNewSession || selectedAgentId == nil
        let allowFast = currentComposerSupportsFastMode || fastModeEnabled
        let hostSkills = selectedHostId.flatMap { detail(forHostId: $0)?.managedSkills } ?? []
        var source: [FfiSlashCommand] = []
        var seenCommands = Set<String>()
        for cmd in slashCommands {
            if isDraft && OrbitSlashCommandLogic.sessionRequiredIds.contains(cmd.id) {
                continue
            }
            if cmd.id == "fast" && !allowFast {
                continue
            }
            seenCommands.insert(cmd.command.lowercased())
            source.append(cmd)
        }
        for skill in hostSkills where skill.enabled {
            let slug = skill.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty else { continue }
            let cmdStr = "/\(slug)"
            let effectiveCmd: String
            let idStr: String
            if seenCommands.contains(cmdStr.lowercased()) {
                effectiveCmd = skill.isCommand ? "/cmd:\(slug)" : "/skill:\(slug)"
                idStr = skill.isCommand ? "cmd:\(slug)" : "skill:\(slug)"
            } else {
                effectiveCmd = cmdStr
                idStr = skill.isCommand ? "cmd:\(slug)" : "skill:\(slug)"
            }
            guard seenCommands.insert(effectiveCmd.lowercased()).inserted else { continue }
            source.append(
                FfiSlashCommand(
                    id: idStr,
                    command: effectiveCmd,
                    label: skill.name,
                    description: skill.description.isEmpty ? skill.name : skill.description,
                    shortcutKey: nil,
                    iconKey: skill.isCommand ? "command" : "skill",
                    keywords: skill.triggers + [skill.name, slug],
                    desktopOnly: false
                )
            )
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return source }
        let normalized = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        var prefixMatches: [FfiSlashCommand] = []
        var substringMatches: [FfiSlashCommand] = []
        for cmd in source {
            let cmdName = cmd.command.lowercased()
            let cmdBare = cmdName.hasPrefix("/") ? String(cmdName.dropFirst()) : cmdName
            let idLower = cmd.id.lowercased()
            if cmdBare.hasPrefix(normalized) || idLower.hasPrefix(normalized) {
                prefixMatches.append(cmd)
            } else if cmdBare.contains(normalized)
                || idLower.contains(normalized)
                || cmd.keywords.contains(where: { $0.lowercased().contains(normalized) })
                || cmd.description.lowercased().contains(normalized) {
                substringMatches.append(cmd)
            }
        }
        return prefixMatches + substringMatches
    }

    public func rankMentionCandidatesAsync(
        query: String,
        limit: UInt32 = 11
    ) async -> [FfiMentionCandidate] {
        guard let core, let hid = selectedHostId else { return [] }
        let cwd = activeCwd
        let wsId = composerWorkspaceId
        let aid = selectedAgentId
        return await runOnCoreRpcQueue(lane: .userInteractive) {
            core.rankMentionCandidatesWithWorkspace(
                hostId: hid,
                cwd: cwd,
                query: query,
                limit: limit,
                workspaceId: wsId,
                activeAgentId: aid
            )
        }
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

    // MARK: - Locale, Appearance, Send Behavior & Extra Directories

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
}
