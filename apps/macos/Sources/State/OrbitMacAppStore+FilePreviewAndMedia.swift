import Foundation

// MARK: - Scoped File Preview Cache, Autocomplete Handles & Scoped Media URL / Lightbox / Gallery (`P2-INSP-01`)

extension OrbitMacAppStore {
    public func resolveMediaURLAsync(
        for pathOrUrl: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> URL? {
        await resolveMediaURLAsync(pathOrUrl: pathOrUrl, hostId: hostId, cwd: cwd)
    }

    public func resolveMediaURLAsync(
        pathOrUrl: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> URL? {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Self.isFileSchemeURL(trimmed) else { return nil }
        if let direct = Self.isAllowedDirectRemoteMediaURL(trimmed) {
            return direct
        }
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            return nil
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let resolved: FfiMediaUrl? = await OrbitCoreExecutor.shared.run(lane: .utility) {
            try? core.resolveMediaUrl(hostId: targetHostId, cwd: targetCwd, path: trimmed)
        }
        guard let rawUrl = resolved?.url else { return nil }
        return URL(string: rawUrl)
    }

    public static func filePreviewCacheKey(hostId: String, cwd: String, path: String) -> String {
        let normCwd = OrbitMacWorkbenchDomainStore.normalizeCwd(cwd)
        let normPath = normalizeWorkspaceFilePath(path, cwd: normCwd)
        return "\(hostId)::\(normCwd)::\(normPath)"
    }

    public func filePreviewError(hostId: String? = nil, cwd: String? = nil, path: String) -> String? {
        let hid = Self.nonEmptyTrimmed(hostId) ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId ?? ""
        let resolvedCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let key = Self.filePreviewCacheKey(hostId: hid, cwd: resolvedCwd, path: path)
        if let err = workbench.filePreviewErrorByKey[key] {
            return err
        }
        return workbench.filePreviewErrorByKey["\(hid)::\(resolvedCwd)::\(path)"]
    }

    @discardableResult
    public func loadFilePreviewReturning(
        path: String,
        hostId explicitHostId: String? = nil,
        cwd explicitCwd: String? = nil,
        updateActiveSingleton: Bool = true
    ) async -> FfiWorkspaceFile? {
        let resolvedHost = Self.nonEmptyTrimmed(explicitHostId) ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        let cwd = Self.nonEmptyPath(explicitCwd) ?? activeCwd
        let normalizedPath = Self.normalizeWorkspaceFilePath(path, cwd: cwd)
        guard !normalizedPath.isEmpty else { return nil }

        guard let core = session?.core,
              let hostId = resolvedHost,
              !hostId.isEmpty else {
            let errKey = Self.filePreviewCacheKey(hostId: resolvedHost ?? "", cwd: cwd, path: normalizedPath)
            workbench.filePreviewErrorByKey[errKey] = OrbitL10n.tr("Connect a host first")
            return nil
        }

        let requestKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: normalizedPath)
        let rawKey = "\(hostId)::\(cwd)::\(path)"
        let startSessionGen = sessionGeneration
        let gen: UInt64
        if updateActiveSingleton {
            filePreviewGeneration &+= 1
            gen = filePreviewGeneration
            activeFilePreviewPath = normalizedPath
        } else {
            gen = filePreviewGeneration
        }

        if let existing = inFlightFilePreviewTasksByKey[requestKey] {
            let loaded = await existing.value
            if updateActiveSingleton,
               self.sessionGeneration == startSessionGen,
               self.filePreviewGeneration == gen,
               (self.fleet.selectedHostId ?? self.fleet.hosts.first?.hostId) == hostId,
               OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd),
               self.activeFilePreviewPath == normalizedPath {
                self.activeFilePreview = loaded
            }
            return loaded
        }

        workbench.filePreviewErrorByKey.removeValue(forKey: requestKey)
        if rawKey != requestKey {
            workbench.filePreviewErrorByKey.removeValue(forKey: rawKey)
        }

        let task = Task<FfiWorkspaceFile?, Never> { @MainActor [weak self] in
            let outcome: Result<FfiWorkspaceFile, Error> = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                do {
                    return .success(try core.readWorkspaceFile(hostId: hostId, cwd: cwd, path: normalizedPath))
                } catch {
                    return .failure(error)
                }
            }
            guard let self else {
                return try? outcome.get()
            }
            self.inFlightFilePreviewTasksByKey.removeValue(forKey: requestKey)
            guard self.sessionGeneration == startSessionGen else {
                return try? outcome.get()
            }
            switch outcome {
            case let .success(loaded):
                self.workbench.filePreviewErrorByKey.removeValue(forKey: requestKey)
                if rawKey != requestKey {
                    self.workbench.filePreviewErrorByKey.removeValue(forKey: rawKey)
                }
                self.ui.cacheFilePreview(loaded, forKey: requestKey)
                let returnedKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: loaded.path)
                if returnedKey != requestKey {
                    self.ui.cacheFilePreview(loaded, forKey: returnedKey)
                }
                if rawKey != requestKey && rawKey != returnedKey {
                    self.ui.cacheFilePreview(loaded, forKey: rawKey)
                }
                if updateActiveSingleton,
                   self.filePreviewGeneration == gen,
                   (self.fleet.selectedHostId ?? self.fleet.hosts.first?.hostId) == hostId,
                   OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd),
                   self.activeFilePreviewPath == normalizedPath {
                    self.activeFilePreview = loaded
                }
                return loaded
            case let .failure(error):
                let errMsg = error.localizedDescription
                self.lastActionError = errMsg
                self.workbench.filePreviewErrorByKey[requestKey] = errMsg
                if rawKey != requestKey {
                    self.workbench.filePreviewErrorByKey[rawKey] = errMsg
                }
                if updateActiveSingleton,
                   self.filePreviewGeneration == gen,
                   (self.fleet.selectedHostId ?? self.fleet.hosts.first?.hostId) == hostId,
                   OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd),
                   self.activeFilePreviewPath == normalizedPath {
                    self.activeFilePreview = nil
                }
                return nil
            }
        }
        inFlightFilePreviewTasksByKey[requestKey] = task
        return await task.value
    }

    public func loadFilePreview(
        path: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        _ = await loadFilePreviewReturning(path: path, hostId: hostId, cwd: cwd)
    }

    func applyFilePreviewAfterSave(_ file: FfiWorkspaceFile, hostId: String, cwd: String, path: String) {
        let key = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: path)
        ui.cacheFilePreview(file, forKey: key)
        if activeFilePreviewPath == path,
           (fleet.selectedHostId ?? fleet.hosts.first?.hostId) == hostId,
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd) {
            activeFilePreview = file
        }
    }

    func remapActiveFilePreviewAfterRename(hostId: String, cwd: String, oldPath: String, newPath: String) {
        let cleanOld = oldPath.hasSuffix("/") ? String(oldPath.dropLast()) : oldPath
        let cleanNew = newPath.hasSuffix("/") ? String(newPath.dropLast()) : newPath
        guard !cleanOld.isEmpty, cleanOld != cleanNew,
              (fleet.selectedHostId ?? fleet.hosts.first?.hostId) == hostId,
              OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd),
              let curPath = activeFilePreviewPath,
              curPath == cleanOld || curPath.hasPrefix(cleanOld + "/") else {
            return
        }
        let suffix = String(curPath.dropFirst(cleanOld.count))
        let remappedPath = cleanNew + suffix
        activeFilePreviewPath = remappedPath
        let remappedKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: remappedPath)
        if let cached = ui.filePreviewsByKey[remappedKey] {
            activeFilePreview = cached
        } else if var preview = activeFilePreview {
            preview.path = remappedPath
            activeFilePreview = preview
        }
    }

    public func clearFilePreview() {
        filePreviewGeneration &+= 1
        activeFilePreview = nil
        activeFilePreviewPath = nil
    }

    private func matchingFileViewerTabs(
        in state: OrbitSessionSidePanelState,
        scope: OrbitSessionScopeKey,
        hostId: String,
        cwd: String,
        pathPrefix cleanPrefix: String
    ) -> [OrbitSidePanelTab] {
        state.tabs.filter { tab in
            guard tab.kind == .fileViewer, let target = tab.targetId else { return false }
            let tabHost = Self.nonEmptyTrimmed(tab.hostId) ?? scope.hostId
            guard tabHost == hostId else { return false }
            let tabCwd: String = {
                if let explicitCwd = Self.nonEmptyPath(tab.cwd) {
                    return explicitCwd
                }
                if scope.isDraftScope {
                    return (scope.hostId == fleet.selectedHostId) ? draftCwd : ""
                }
                return resolvedConversationCwd(hostId: scope.hostId, agentId: scope.agentId) ?? ""
            }()
            guard !tabCwd.isEmpty,
                  OrbitPathLogic.areCanonicalPathsEqual(tabCwd, cwd) else {
                return false
            }
            return target == cleanPrefix || target.hasPrefix(cleanPrefix + "/")
        }
    }

    func remapOpenFileViewerTabs(hostId: String, cwd: String, oldPath: String, newPath: String) {
        let cleanOld = oldPath.hasSuffix("/") ? String(oldPath.dropLast()) : oldPath
        let cleanNew = newPath.hasSuffix("/") ? String(newPath.dropLast()) : newPath
        guard !cleanOld.isEmpty, cleanOld != cleanNew else { return }

        for scope in Array(sidePanel.model.scopes.keys) {
            let state = sidePanel.state(for: scope)
            let matchingTabs = matchingFileViewerTabs(
                in: state,
                scope: scope,
                hostId: hostId,
                cwd: cwd,
                pathPrefix: cleanOld
            )
            guard !matchingTabs.isEmpty else { continue }

            let wasOpen = state.isOpen
            let previousActiveId = state.activeTabId
            let previousSplitId = state.splitSecondaryTabId
            var remappedActiveId = previousActiveId
            var remappedSplitId = previousSplitId

            for tab in matchingTabs {
                guard let target = tab.targetId else { continue }
                let suffix = String(target.dropFirst(cleanOld.count))
                let newTarget = cleanNew + suffix
                let newTabId = "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(newTarget)"
                let newTitle = OrbitPathLogic.basename(newTarget)
                let replacement = OrbitSidePanelTab(
                    id: newTabId,
                    kind: .fileViewer,
                    title: newTitle.isEmpty ? newTarget : newTitle,
                    targetId: newTarget,
                    isPinned: tab.isPinned,
                    focusLine: tab.focusLine,
                    focusEndLine: tab.focusEndLine,
                    focusColumn: tab.focusColumn,
                    focusNonce: tab.focusNonce,
                    providerSubagentId: tab.providerSubagentId,
                    parentAgentId: tab.parentAgentId,
                    threadKey: tab.threadKey,
                    hostId: tab.hostId ?? hostId,
                    cwd: tab.cwd ?? cwd,
                    parentHostId: tab.parentHostId
                )
                sidePanel.openTab(replacement, in: scope, source: .auto, activate: false)
                sidePanel.reorderTabs(sourceId: replacement.id, targetId: tab.id, insertAfter: true, in: scope)
                sidePanel.closeTab(id: tab.id, in: scope)
                if previousActiveId == tab.id {
                    remappedActiveId = replacement.id
                }
                if previousSplitId == tab.id {
                    remappedSplitId = replacement.id
                }
            }

            if let remappedActiveId {
                sidePanel.selectTab(id: remappedActiveId, in: scope)
            }
            if let remappedSplitId, remappedSplitId != remappedActiveId {
                sidePanel.setSplitSecondaryTab(id: remappedSplitId, in: scope)
            }
            if wasOpen {
                sidePanel.markAllTabsSeen(in: scope)
            } else {
                sidePanel.setOpen(false, in: scope)
            }
        }
    }

    func closeOpenFileViewerTabs(hostId: String, cwd: String, deletedPath: String) {
        let cleanDeleted = deletedPath.hasSuffix("/") ? String(deletedPath.dropLast()) : deletedPath
        guard !cleanDeleted.isEmpty else { return }

        for scope in Array(sidePanel.model.scopes.keys) {
            let state = sidePanel.state(for: scope)
            let matchingTabs = matchingFileViewerTabs(
                in: state,
                scope: scope,
                hostId: hostId,
                cwd: cwd,
                pathPrefix: cleanDeleted
            )
            guard !matchingTabs.isEmpty else { continue }

            let wasOpen = state.isOpen
            for tab in matchingTabs {
                sidePanel.closeTab(id: tab.id, in: scope)
            }
            if !wasOpen {
                sidePanel.setOpen(false, in: scope)
            }
        }
    }

    public var autocompleteAgentHandles: [(handle: String, title: String, hostName: String)] {
        guard let sidebar = fleet.sidebar else { return [] }
        let hostsById = fleet.hostsById
        var seen: Set<String> = []
        var result: [(handle: String, title: String, hostName: String)] = []
        func collect(_ items: [FfiSidebarConversation]) {
            for item in items {
                let candidate = (item.agent.handle?.isEmpty == false ? item.agent.handle : nil) ?? item.agent.agentId
                guard seen.insert("\(item.hostId):\(candidate)").inserted else { continue }
                let hostName = hostsById[item.hostId]?.displayName ?? item.hostId
                result.append((candidate, item.agent.title, hostName))
            }
        }
        collect(sidebar.needsAttention)
        collect(sidebar.pinnedConversations)
        for project in sidebar.projects {
            collect(project.conversations)
            for workspace in project.workspaces {
                collect(workspace.conversations)
            }
            collect(project.unclassifiedConversations)
        }
        return result
    }

    public static func isFileSchemeURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.lowercased().hasPrefix("file:") {
            return true
        }
        return URL(string: trimmed)?.scheme?.lowercased() == "file"
    }

    public static func isAllowedDirectRemoteMediaURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty,
              url.user == nil,
              url.password == nil else {
            return nil
        }
        return url
    }

    public func openMediaPreview(
        pathOrUrl: String,
        alt: String,
        mediaKind: String,
        hostId explicitHostId: String? = nil,
        cwd explicitCwd: String? = nil
    ) {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if Self.isFileSchemeURL(trimmed) {
            showToast(OrbitL10n.tr("Blocked direct file:// media URL; use workspace-relative path"))
            return
        }

        let targetHostId = resolvedWorkbenchHostId(explicitHostId)
        let targetCwd = Self.nonEmptyPath(explicitCwd) ?? activeCwd

        if let direct = Self.isAllowedDirectRemoteMediaURL(trimmed) {
            let modality = OrbitMacMediaModality.classify(mediaKind: mediaKind, mimeType: "", pathOrUrl: trimmed)
            let title = alt.isEmpty ? (direct.lastPathComponent.isEmpty ? trimmed : direct.lastPathComponent) : alt
            onPresentMediaPreview?(
                OrbitMacMediaPreviewItem(
                    sourcePathOrUrl: trimmed,
                    resolvedURL: direct,
                    displayTitle: title,
                    modality: modality,
                    mimeType: "",
                    hostId: targetHostId,
                    cwd: targetCwd
                )
            )
            return
        }

        guard let core = session?.core,
              let hostId = targetHostId else {
            showToast(OrbitL10n.tr("Connect a host to preview remote media"))
            return
        }
        Task { @MainActor [weak self] in
            do {
                let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.resolveMediaUrl(hostId: hostId, cwd: targetCwd, path: trimmed)
                }
                guard let self, let url = URL(string: resolved.url) else { return }
                let modality = OrbitMacMediaModality.classify(
                    mediaKind: resolved.modality.isEmpty ? mediaKind : resolved.modality,
                    mimeType: resolved.mimeType,
                    pathOrUrl: resolved.filename.isEmpty ? trimmed : resolved.filename
                )
                let title = !alt.isEmpty ? alt : (!resolved.filename.isEmpty ? resolved.filename : (trimmed as NSString).lastPathComponent)
                self.onPresentMediaPreview?(
                    OrbitMacMediaPreviewItem(
                        sourcePathOrUrl: trimmed,
                        resolvedURL: url,
                        displayTitle: title,
                        modality: modality,
                        mimeType: resolved.mimeType,
                        hostId: hostId,
                        cwd: targetCwd
                    )
                )
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func openMediaGallery(
        entries: [(pathOrUrl: String, alt: String, mediaKind: String)],
        initialIndex: Int,
        hostId explicitHostId: String? = nil,
        cwd explicitCwd: String? = nil
    ) {
        guard !entries.isEmpty else { return }
        let clampedIndex = min(max(0, initialIndex), entries.count - 1)
        if entries.count == 1 {
            let single = entries[0]
            openMediaPreview(
                pathOrUrl: single.pathOrUrl,
                alt: single.alt,
                mediaKind: single.mediaKind,
                hostId: explicitHostId,
                cwd: explicitCwd
            )
            return
        }

        let core = session?.core
        let hostId = resolvedWorkbenchHostId(explicitHostId)
        let cwd = Self.nonEmptyPath(explicitCwd) ?? activeCwd

        Task { @MainActor [weak self] in
            struct IndexedEntry: Sendable {
                let index: Int
                let pathOrUrl: String
                let alt: String
                let mediaKind: String
            }
            let indexed = entries.enumerated().map {
                IndexedEntry(
                    index: $0.offset,
                    pathOrUrl: $0.element.pathOrUrl,
                    alt: $0.element.alt,
                    mediaKind: $0.element.mediaKind
                )
            }

            var resolvedByIndex: [Int: OrbitMacMediaPreviewItem] = [:]
            await withTaskGroup(of: (Int, OrbitMacMediaPreviewItem?).self) { group in
                for entry in indexed {
                    let trimmed = entry.pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !Self.isFileSchemeURL(trimmed) else { continue }
                    if let direct = Self.isAllowedDirectRemoteMediaURL(trimmed) {
                        let modality = OrbitMacMediaModality.classify(mediaKind: entry.mediaKind, mimeType: "", pathOrUrl: trimmed)
                        let title = entry.alt.isEmpty ? (direct.lastPathComponent.isEmpty ? trimmed : direct.lastPathComponent) : entry.alt
                        resolvedByIndex[entry.index] = OrbitMacMediaPreviewItem(
                            sourcePathOrUrl: trimmed,
                            resolvedURL: direct,
                            displayTitle: title,
                            modality: modality,
                            mimeType: "",
                            hostId: hostId,
                            cwd: cwd
                        )
                        continue
                    }
                    guard let core, let hostId else { continue }
                    group.addTask {
                        guard let resolved: FfiMediaUrl = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated, {
                            try core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: trimmed)
                        }), let url = URL(string: resolved.url) else {
                            return (entry.index, nil)
                        }
                        let modality = OrbitMacMediaModality.classify(
                            mediaKind: resolved.modality.isEmpty ? entry.mediaKind : resolved.modality,
                            mimeType: resolved.mimeType,
                            pathOrUrl: resolved.filename.isEmpty ? trimmed : resolved.filename
                        )
                        let title = !entry.alt.isEmpty
                            ? entry.alt
                            : (!resolved.filename.isEmpty ? resolved.filename : (trimmed as NSString).lastPathComponent)
                        let item = OrbitMacMediaPreviewItem(
                            sourcePathOrUrl: trimmed,
                            resolvedURL: url,
                            displayTitle: title,
                            modality: modality,
                            mimeType: resolved.mimeType,
                            hostId: hostId,
                            cwd: cwd
                        )
                        return (entry.index, item)
                    }
                }
                for await (idx, item) in group {
                    if let item {
                        resolvedByIndex[idx] = item
                    }
                }
            }

            guard let self else { return }
            var resolvedItems: [OrbitMacMediaPreviewItem] = []
            resolvedItems.reserveCapacity(resolvedByIndex.count)
            var mappedInitialIndex = 0
            for idx in resolvedByIndex.keys.sorted() {
                if let item = resolvedByIndex[idx] {
                    if idx == clampedIndex { mappedInitialIndex = resolvedItems.count }
                    resolvedItems.append(item)
                }
            }
            guard !resolvedItems.isEmpty else { return }
            let primary = resolvedItems[min(mappedInitialIndex, resolvedItems.count - 1)]
            let combined = OrbitMacMediaPreviewItem(
                id: primary.id,
                sourcePathOrUrl: primary.sourcePathOrUrl,
                resolvedURL: primary.resolvedURL,
                displayTitle: primary.displayTitle,
                modality: primary.modality,
                mimeType: primary.mimeType,
                hostId: primary.hostId,
                cwd: primary.cwd,
                previewURL: primary.previewURL,
                galleryItems: resolvedItems,
                initialIndex: mappedInitialIndex
            )
            self.onPresentMediaPreview?(combined)
        }
    }

    public func saveMediaItem(_ item: OrbitMacMediaPreviewItem, to destinationURL: URL) {
        let desktop = session?.desktop
        let inMemoryData = item.inMemoryImageData
        Task { @MainActor [weak self] in
            do {
                if let inMemory = inMemoryData, !inMemory.isEmpty {
                    try await Task.detached(priority: .utility) {
                        try inMemory.write(to: destinationURL, options: .atomic)
                    }.value
                } else if let desktop, let hostId = item.hostId, let cwd = item.cwd,
                          !item.sourcePathOrUrl.isEmpty,
                          !item.sourcePathOrUrl.hasPrefix("http://"),
                          !item.sourcePathOrUrl.hasPrefix("https://"),
                          !item.sourcePathOrUrl.hasPrefix("data:"),
                          !item.sourcePathOrUrl.hasPrefix("about:") {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.saveMediaFile(
                            hostId: hostId,
                            cwd: cwd,
                            path: item.sourcePathOrUrl,
                            destinationPath: destinationURL.path
                        )
                    }
                } else if item.resolvedURL.isFileURL {
                    try await Task.detached(priority: .utility) {
                        let data = try Data(contentsOf: item.resolvedURL)
                        try data.write(to: destinationURL, options: .atomic)
                    }.value
                } else {
                    let maxBytes: Int64 = 100 * 1024 * 1024
                    let (tempURL, response) = try await URLSession.shared.download(from: item.resolvedURL)
                    defer {
                        try? FileManager.default.removeItem(at: tempURL)
                    }
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw NSError(
                            domain: "OrbitMediaSave",
                            code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                        )
                    }
                    if response.expectedContentLength > maxBytes {
                        throw NSError(
                            domain: "OrbitMediaSave",
                            code: 413,
                            userInfo: [NSLocalizedDescriptionKey: "Media file exceeds 100 MB safety limit"]
                        )
                    }
                    try await Task.detached(priority: .utility) {
                        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
                        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                        guard fileSize <= maxBytes else {
                            throw NSError(
                                domain: "OrbitMediaSave",
                                code: 413,
                                userInfo: [NSLocalizedDescriptionKey: "Media file exceeds 100 MB safety limit"]
                            )
                        }
                        if FileManager.default.fileExists(atPath: destinationURL.path) {
                            do {
                                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
                            } catch {
                                try FileManager.default.removeItem(at: destinationURL)
                                try FileManager.default.copyItem(at: tempURL, to: destinationURL)
                            }
                        } else {
                            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
                        }
                    }.value
                }
                self?.showToast("\(OrbitL10n.tr("Saved")) \(destinationURL.lastPathComponent)")
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func checkForUpdatesWithFeedback() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let result = await self.updater.checkForUpdatesAsync(userInitiated: true) else {
                return
            }
            switch result {
            case let .updateAvailable(version):
                self.showToast(OrbitL10n.fmt("Orbit v%@ is available", version), style: .info)
            case .upToDate:
                if self.updater.currentVersion.isEmpty {
                    self.showToast(OrbitL10n.tr("You're up to date"), style: .success)
                } else {
                    self.showToast(OrbitL10n.fmt("You're up to date (v%@)", self.updater.currentVersion), style: .success)
                }
            case let .failed(message):
                self.showToast(OrbitL10n.fmt("Failed to check for updates: %@", message), style: .error)
            case let .unavailable(detail):
                self.showToast(detail, style: .info)
            case .readyToRelaunch:
                if let version = self.updater.availableUpdateVersion, !version.isEmpty {
                    self.showToast(OrbitL10n.fmt("Orbit v%@ is available", version), style: .info)
                } else {
                    self.showToast(OrbitL10n.tr("Update Ready"), style: .info)
                }
            case .idle, .checking, .upgradingRemoteFleet, .downloadingAppUpdate, .verifyingAppUpdate, .installingAppUpdate, .pausedWithFailures:
                break
            }
        }
    }

    /// Unified one-click remote-first fleet + macOS desktop upgrade flow shared by both the
    /// sidebar Update pill and Settings -> Hosts -> Upgrade Fleet.
    public func runUnifiedFleetAndAppUpgrade(targetVersion: String? = nil) async {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return
        }
        ui.dismissedPausedUpdateSummary = nil
        let errors = await updater.installAvailableUpdateWithRemoteGate(
            core: core,
            desktop: desktopBridge,
            hosts: fleet.hosts,
            targetVersion: targetVersion
        )
        await fleet.refreshOverview(core: core)
        if errors.isEmpty {
            if !updater.hasAvailableAppUpdate {
                showToast(OrbitL10n.tr("Up to Date"), style: .success)
            }
        } else {
            showToast(errors.joined(separator: " · "), style: .error)
        }
    }

    public func runRemoteFirstFleetUpgradePreflight(targetVersion: String? = nil) async {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Orbit Core is not ready yet"))
            return
        }
        let errors = await updater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: fleet.hosts,
            targetVersion: targetVersion
        )
        await fleet.refreshOverview(core: core)
        if errors.isEmpty {
            if updater.hasAvailableAppUpdate {
                showToast(OrbitL10n.tr("Remote fleet daemons are ready for desktop update"), style: .success)
            } else {
                showToast(OrbitL10n.tr("Up to Date"), style: .success)
            }
        } else {
            showToast(errors.joined(separator: " · "), style: .error)
        }
    }
}
