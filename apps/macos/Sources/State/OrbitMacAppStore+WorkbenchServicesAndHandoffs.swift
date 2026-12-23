import Foundation

private struct DecodedRemotePreviewTunnelView: Decodable {
    let local_url: String
    let local_port: UInt16?
    let is_tunneled: Bool?
}

// MARK: - Scoped Workspace Board CAS, Scripts, Artifacts, Preview Tunnels, Plugins & Handoffs (`P2-INSP-01`)

extension OrbitMacAppStore {
    public func refreshWorkspaceBoard(
        hostId: String? = nil,
        workspaceId: String? = nil
    ) async {
        guard let targetHostId = resolvedWorkbenchHostId(hostId),
              let targetWsId = Self.nonEmptyTrimmed(workspaceId) ?? activeWorkspaceId,
              !targetWsId.isEmpty else { return }
        await refreshWorkspaceBoardScoped(hostId: targetHostId, workspaceId: targetWsId)
    }

    func refreshWorkspaceBoardScoped(hostId: String, workspaceId: String) async {
        guard let core = session?.core,
              !hostId.isEmpty,
              !workspaceId.isEmpty else { return }
        let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: workspaceId)
        let startGen = sessionGeneration
        if workbench.workspaceBoardByKey[key] == nil {
            workbench.workspaceBoardPhaseByKey[key] = .loading
        }
        workbench.inFlightWorkspaceBoardKeys.insert(key)
        defer {
            workbench.inFlightWorkspaceBoardKeys.remove(key)
        }

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        let snapshot = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }
        if let snapshot {
            if workbench.workspaceBoardByKey[key] != snapshot {
                workbench.workspaceBoardByKey[key] = snapshot
            }
        }
        workbench.workspaceBoardPhaseByKey[key] = .loaded
        if resolvedWorkbenchHostId() == hostId,
           activeWorkspaceId == workspaceId,
           activeWorkspaceBoard != snapshot {
            activeWorkspaceBoard = snapshot
        }
    }

    @discardableResult
    public func saveWorkspaceBoardCas(
        content: String,
        hostId: String? = nil,
        workspaceId: String? = nil
    ) async -> Bool {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId),
              let targetWsId = Self.nonEmptyTrimmed(workspaceId) ?? activeWorkspaceId,
              !targetWsId.isEmpty else { return false }
        let boardKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: targetHostId, workspaceId: targetWsId)
        let expectedRev = (workbench.workspaceBoardByKey[boardKey]
            ?? fleet.hostDetailsById[targetHostId]?.workspaceBoards[targetWsId])?.revision
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateWorkspaceBoardCas(
                    req: FfiUpdateWorkspaceBoardCasRequest(
                        hostId: targetHostId,
                        workspaceId: targetWsId,
                        content: content,
                        section: nil,
                        expectedRevision: expectedRev,
                        updatedBy: "macos-user"
                    )
                )
            }
            workbench.workspaceBoardByKey[boardKey] = outcome.board
            workbench.workspaceBoardPhaseByKey[boardKey] = .loaded
            if resolvedWorkbenchHostId() == targetHostId,
               activeWorkspaceId == targetWsId,
               activeWorkspaceBoard != outcome.board {
                activeWorkspaceBoard = outcome.board
            }
            if outcome.conflict {
                showToast(OrbitL10n.tr("BOARD.md conflict — review changes before retrying"), style: .warning)
                return false
            } else {
                showToast(OrbitL10n.tr("Updated BOARD.md"), style: .success)
                return true
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func resetActiveWorkspaceBoard(
        hostId: String,
        workspaceId: String,
        newGoal: String?,
        keepNotes: String?
    ) async {
        guard let core = session?.core, !workspaceId.isEmpty else {
            showToast(OrbitL10n.tr("No active mission workspace"), style: .warning)
            return
        }
        let cleanGoal = newGoal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNotes = keepNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.resetWorkspaceBoard(
                hostId: hostId,
                workspaceId: workspaceId,
                newGoal: cleanGoal?.isEmpty == false ? cleanGoal : nil,
                keepNotes: cleanNotes?.isEmpty == false ? cleanNotes : nil
            )
            core.fetchWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        let snapshot = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        let boardKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: workspaceId)
        if let snapshot {
            workbench.workspaceBoardByKey[boardKey] = snapshot
        }
        workbench.workspaceBoardPhaseByKey[boardKey] = .loaded
        if resolvedWorkbenchHostId() == hostId, activeWorkspaceId == workspaceId, activeWorkspaceBoard != snapshot {
            activeWorkspaceBoard = snapshot
        }
        showToast(OrbitL10n.tr("Reset workspace BOARD.md"), style: .success)
    }

    public func refreshWorkspaceScripts(
        hostId: String? = nil,
        workspaceId: String? = nil
    ) async {
        guard let targetHostId = resolvedWorkbenchHostId(hostId),
              let targetWsId = Self.nonEmptyTrimmed(workspaceId) ?? activeWorkspaceId,
              !targetWsId.isEmpty else { return }
        await refreshWorkspaceScriptsScoped(hostId: targetHostId, workspaceId: targetWsId)
    }

    func refreshWorkspaceScriptsScoped(hostId: String, workspaceId: String) async {
        guard let core = session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        let startGen = sessionGeneration
        do {
            let scripts: [FfiWorkspaceScriptInfo] = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.fetchWorkspaceScriptsConfirmed(hostId: hostId, workspaceId: workspaceId)
            }
            guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }
            let key = "\(hostId)::\(workspaceId)"
            if workbench.workspaceScriptsByKey[key] != scripts {
                workbench.workspaceScriptsByKey[key] = scripts
            }
            if resolvedWorkbenchHostId() == hostId,
               activeWorkspaceId == workspaceId,
               activeWorkspaceScripts != scripts {
                activeWorkspaceScripts = scripts
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func startWorkspaceScript(
        name: String,
        hostId: String? = nil,
        workspaceId: String? = nil
    ) {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId),
              let targetWsId = Self.nonEmptyTrimmed(workspaceId) ?? activeWorkspaceId,
              !targetWsId.isEmpty else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.startWorkspaceScript(
                        hostId: targetHostId,
                        workspaceId: targetWsId,
                        scriptName: name
                    )
                }
                self?.showToast("\(OrbitL10n.tr("Started")) \(name)", style: .success)
                await self?.refreshWorkspaceScriptsScoped(hostId: targetHostId, workspaceId: targetWsId)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func stopWorkspaceScript(
        name: String,
        hostId: String? = nil,
        workspaceId: String? = nil
    ) {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId),
              let targetWsId = Self.nonEmptyTrimmed(workspaceId) ?? activeWorkspaceId,
              !targetWsId.isEmpty else { return }
        let stoppedPort = workspaceScripts(hostId: targetHostId, workspaceId: targetWsId)
            .first(where: { $0.name == name })?
            .port
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.stopWorkspaceScript(
                        hostId: targetHostId,
                        workspaceId: targetWsId,
                        scriptName: name
                    )
                }
                if let stoppedPort {
                    _ = await self?.closeRemotePreviewTunnel(hostId: targetHostId, port: stoppedPort)
                }
                self?.showToast("\(OrbitL10n.tr("Stopped")) \(name)", style: .info)
                await self?.refreshWorkspaceScriptsScoped(hostId: targetHostId, workspaceId: targetWsId)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func refreshArtifacts(
        hostId: String? = nil,
        workspaceId: String? = nil
    ) async {
        guard let targetHostId = resolvedWorkbenchHostId(hostId) else { return }
        await refreshArtifactsScoped(
            hostId: targetHostId,
            workspaceId: Self.nonEmptyTrimmed(workspaceId) ?? activeWorkspaceId
        )
    }

    func refreshArtifactsScoped(hostId: String, workspaceId: String?) async {
        guard let core = session?.core, !hostId.isEmpty else { return }
        let startGen = sessionGeneration
        workbench.inFlightArtifactHosts.insert(hostId)
        defer {
            workbench.inFlightArtifactHosts.remove(hostId)
        }
        do {
            let allHostItems: [FfiArtifactSummary] = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.listArtifacts(hostId: hostId, workspaceId: nil, agentId: nil)
            }
            guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }
            applyHostArtifactsAndInvalidateStaleDetails(hostId: hostId, allArtifacts: allHostItems)
            if resolvedWorkbenchHostId() == hostId {
                let effectiveWs = workspaceId ?? activeWorkspaceId
                let filtered = Self.filterWorkspacePreferredArtifacts(allHostItems, workspaceId: effectiveWs)
                if activeArtifacts != filtered {
                    activeArtifacts = filtered
                }
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func loadArtifactDetail(artifactId: String) async {
        _ = await loadArtifactDetailForTab(artifactId: artifactId, version: nil)
    }

    @discardableResult
    public func loadArtifactDetailForTab(
        artifactId: String,
        version: UInt32? = nil,
        hostId explicitHostId: String? = nil
    ) async -> FfiArtifactDetail? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId(explicitHostId) else { return nil }
        do {
            let detail: FfiArtifactDetail = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.getArtifact(hostId: hostId, artifactId: artifactId, version: version)
            }
            let latestKey = "\(hostId)::\(artifactId)::latest"
            let versionKey = "\(hostId)::\(artifactId)::v\(detail.summary.version)"
            workbench.storeArtifactDetail(detail, cacheKey: versionKey)
            if version == nil {
                workbench.storeArtifactDetail(detail, cacheKey: latestKey)
                if resolvedWorkbenchHostId() == hostId, activeArtifactDetail != detail {
                    activeArtifactDetail = detail
                }
            }
            return detail
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    public func sendImmediateMainPrompt(_ rawPrompt: String) async {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core, let scope = activeScope else {
            sendPromptTextToComposer(rawPrompt, autoSubmit: false)
            return
        }
        do {
            let mode = try await dispatchPromptRespectingActiveTurnBehavior(
                to: scope,
                prompt: trimmed,
                displayPrompt: trimmed,
                badges: [],
                steerOverride: nil,
                core: core
            )
            showToast(
                mode == .enqueueServer
                    ? OrbitL10n.tr("Queued follow-up for main conversation")
                    : OrbitL10n.tr("Sent to main conversation"),
                style: .success
            )
        } catch {
            sendPromptTextToComposer(rawPrompt, autoSubmit: false)
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func openRemotePreviewTunnel(
        hostId: String,
        port: UInt16,
        proxyHost: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.openRemotePreviewTunnelJson(hostId: hostId, targetPort: port, proxyHost: proxyHost)
            }
            guard let data = json.data(using: .utf8) else { return nil }
            let decoded = try JSONDecoder().decode(DecodedRemotePreviewTunnelView.self, from: data)
            workbench.activePreviewTunnelsByKey["\(hostId)::\(port)"] = decoded.local_url
            return decoded.local_url
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    @discardableResult
    public func closeRemotePreviewTunnel(
        hostId: String,
        port: UInt16,
        proxyHost: String? = nil
    ) async -> Bool {
        guard let desktop = session?.desktop else { return false }
        do {
            let closed = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.closeRemotePreviewTunnel(hostId: hostId, targetPort: port, proxyHost: proxyHost)
            }
            workbench.activePreviewTunnelsByKey.removeValue(forKey: "\(hostId)::\(port)")
            return closed
        } catch {
            lastActionError = error.localizedDescription
            return false
        }
    }

    // MARK: - Scoped Workspace Plugins & Composer Handoffs

    public func refreshInstalledPluginsForActiveHost(hostId: String? = nil) async {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return }
        do {
            let plugins = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPlugins(hostId: targetHostId)
            }
            if installedPluginsByHost[targetHostId] != plugins {
                installedPluginsByHost[targetHostId] = plugins
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func renderWorkspacePluginUiJson(
        pluginId: String,
        slot: FfiOrbitPluginUiSlot,
        actionId: String? = nil,
        payloadJson: String? = nil,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let slotJson: String
        switch slot {
        case .sidePanelTab: slotJson = "\"side_panel_tab\""
        case .stageCard: slotJson = "\"stage_card\""
        case .settingsPanel: slotJson = "\"settings_panel\""
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.renderPluginUiJson(
                    hostId: targetHostId,
                    pluginId: pluginId,
                    slotJson: slotJson,
                    cwd: targetCwd,
                    actionId: actionId,
                    payloadJson: payloadJson
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    public func invokeWorkspacePluginOpJson(
        pluginId: String,
        op: String,
        argsJson: String = "{}",
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.invokePluginOpJson(
                    hostId: targetHostId,
                    pluginId: pluginId,
                    op: op,
                    argsJson: argsJson,
                    cwd: targetCwd
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    public func attachDiffQuoteToComposer(path: String, lineRange: String, snippet: String) {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let basename = OrbitPathLogic.basename(path)
        let label = lineRange.isEmpty ? basename : "\(basename):\(lineRange)"
        addRichAttachment(
            OrbitMacRichAttachment(
                kind: .diffQuote(path: path, lineRange: lineRange, snippet: trimmed),
                displayName: label,
                referencePath: path,
                subtitle: String(trimmed.prefix(120)),
                isUploading: false
            )
        )
        showToast(OrbitL10n.fmt("Quoted %@ to Composer", label), style: .info)
    }

    public func sendPromptTextToComposer(_ prompt: String, autoSubmit: Bool = false) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if autoSubmit, let scope = activeScope {
            Task { @MainActor [weak self] in
                await self?.sendDirectMessage(to: scope, prompt: trimmed)
            }
            showToast(OrbitL10n.tr("Sent prompt to active session"), style: .success)
            return
        }
        if composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            composer.text = trimmed
        } else {
            composer.text += "\n\n" + trimmed
        }
        if let core = session?.core {
            composer.schedulePersist(core: core)
        }
        publishLiveComposerDraft(immediate: true)
        showToast(OrbitL10n.tr("Added prompt to Composer"), style: .info)
    }

    public func openFileAtLocation(
        path: String,
        line: Int? = nil,
        endLine: Int? = nil,
        column: Int? = nil,
        hostId: String? = nil,
        cwd: String? = nil
    ) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let normalized = Self.normalizeWorkspaceFilePath(trimmed, cwd: targetCwd)
        let effectivePath = normalized.isEmpty ? trimmed : normalized
        if openImagePreviewIfImage(path: effectivePath, hostId: hostId, cwd: targetCwd) {
            return
        }
        let fileName = OrbitPathLogic.basename(effectivePath)
        openInspectorTab(
            .fileViewer,
            title: fileName.isEmpty ? effectivePath : fileName,
            targetId: effectivePath,
            focusLine: line,
            focusEndLine: endLine,
            focusColumn: column,
            explicitHostId: hostId,
            explicitCwd: targetCwd
        )
    }
}
