import Foundation

// MARK: - Rich Attachment Persistence Envelopes

private struct PersistedLargePasteEnvelope: Codable {
    let id: String
    let label: String
    let content: String
    let lineCount: Int
    let charCount: Int
}

private struct PersistedDiffQuoteEnvelope: Codable {
    let id: String
    let path: String
    let lineRange: String
    let snippet: String
}

private struct PersistedRichAttachmentEnvelope: Codable {
    let id: String
    let kind: String
    let displayName: String
    let referencePath: String?
    let subtitle: String?
    let sizeBytes: UInt64?
    let wasStagedToHost: Bool?
    let page: Int?
    let timestamp: String?
    let skillName: String?
    let selector: String?
    let summary: String?
    let token: String?
    let line: Int?

    init?(from item: OrbitMacRichAttachment) {
        if item.isUploading && (item.referencePath?.isEmpty ?? true) {
            return nil
        }
        self.id = item.id
        self.displayName = item.displayName
        self.subtitle = item.subtitle
        self.sizeBytes = item.sizeBytes
        self.wasStagedToHost = item.wasStagedToHost
        switch item.kind {
        case .file:
            self.kind = "file"
            self.referencePath = item.referencePath
            self.page = nil; self.timestamp = nil; self.skillName = nil
            self.selector = nil; self.summary = nil; self.token = nil; self.line = nil
        case .image:
            self.kind = "image"
            self.referencePath = item.referencePath
            self.page = nil; self.timestamp = nil; self.skillName = nil
            self.selector = nil; self.summary = nil; self.token = nil; self.line = nil
        case let .pdfCitation(path, page):
            self.kind = "pdf_citation"
            self.referencePath = (item.referencePath?.isEmpty == false) ? item.referencePath : path
            self.page = page; self.timestamp = nil; self.skillName = nil
            self.selector = nil; self.summary = nil; self.token = nil; self.line = nil
        case let .mediaTimestamp(path, timestamp):
            self.kind = "media_timestamp"
            self.referencePath = (item.referencePath?.isEmpty == false) ? item.referencePath : path
            self.page = nil; self.timestamp = timestamp; self.skillName = nil
            self.selector = nil; self.summary = nil; self.token = nil; self.line = nil
        case let .skill(name):
            self.kind = "skill"
            self.referencePath = item.referencePath
            self.page = nil; self.timestamp = nil; self.skillName = name
            self.selector = nil; self.summary = nil; self.token = nil; self.line = nil
        case let .domElement(selector, summary):
            self.kind = "dom_element"
            self.referencePath = item.referencePath
            self.page = nil; self.timestamp = nil; self.skillName = nil
            self.selector = selector; self.summary = summary; self.token = nil; self.line = nil
        case let .symbolMention(token, path, line):
            self.kind = "symbol_mention"
            self.referencePath = (item.referencePath?.isEmpty == false) ? item.referencePath : path
            self.page = nil; self.timestamp = nil; self.skillName = nil
            self.selector = nil; self.summary = nil; self.token = token; self.line = line
        case .largePaste, .diffQuote:
            return nil
        }
    }

    func toRichAttachment() -> OrbitMacRichAttachment? {
        let resolvedKind: OrbitMacRichAttachment.Kind
        switch kind {
        case "image":
            resolvedKind = .image(thumbnailData: nil)
        case "pdf_citation":
            guard let path = referencePath, !path.isEmpty else { return nil }
            resolvedKind = .pdfCitation(path: path, page: max(1, page ?? 1))
        case "media_timestamp":
            guard let path = referencePath, !path.isEmpty else { return nil }
            resolvedKind = .mediaTimestamp(path: path, timestamp: timestamp ?? "0:00")
        case "skill":
            let name = (skillName?.isEmpty == false ? skillName : nil) ?? displayName
            guard !name.isEmpty else { return nil }
            resolvedKind = .skill(name: name)
        case "dom_element":
            resolvedKind = .domElement(selector: selector ?? displayName, summary: summary ?? subtitle ?? "")
        case "symbol_mention":
            resolvedKind = .symbolMention(
                token: token ?? displayName,
                path: referencePath ?? "",
                line: max(1, line ?? 1)
            )
        default:
            resolvedKind = .file
        }
        return OrbitMacRichAttachment(
            id: id,
            kind: resolvedKind,
            displayName: displayName,
            referencePath: referencePath,
            subtitle: subtitle,
            sizeBytes: sizeBytes,
            wasStagedToHost: wasStagedToHost ?? false,
            isUploading: false
        )
    }
}

// MARK: - Rich Attachment Staging, Hydration & Mutations

extension OrbitMacAppStore {
    var effectiveActiveComposerDraftKey: String {
        if !composer.activeDraftKey.isEmpty {
            return composer.activeDraftKey
        }
        return OrbitComposerDomainStore.draftKey(
            hostId: activeComposerHostId ?? "local",
            agentId: activeScope?.agentId
        )
    }

    public var activeRichAttachments: [OrbitMacRichAttachment] {
        richAttachments(forDraftKey: effectiveActiveComposerDraftKey)
    }

    public func richAttachments(forDraftKey key: String) -> [OrbitMacRichAttachment] {
        guard !key.isEmpty else { return [] }
        let rich: [OrbitMacRichAttachment] = {
            if let inMemory = composerParity.richAttachmentsByDraftKey[key] {
                return inMemory
            }
            if composer.activeDraftKey == key {
                return decodePersistedRichAttachmentsFromActiveComposerDraft()
            }
            return []
        }()
        let legacy = attachmentsByDraftKey[key] ?? []
        return Self.mergeRichAttachments(rich, withLegacy: legacy)
    }

    func hydrateComposerScopeStateAfterSwitch(forDraftKey key: String) {
        guard !key.isEmpty, composer.activeDraftKey == key else { return }
        composerParity.activeSlashDirective = OrbitSlashDirectiveKind.parse(composer.slashDirectiveRaw)
        if composerParity.dirtyRichAttachmentDraftKeys.remove(key) != nil {
            syncRichAttachmentsToDraftStore(forDraftKey: key)
        } else {
            hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: key)
        }
    }

    public func hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey key: String) {
        guard !key.isEmpty,
              composer.activeDraftKey == key,
              composerParity.richAttachmentsByDraftKey[key] == nil else {
            return
        }
        let decoded = decodePersistedRichAttachmentsFromActiveComposerDraft()
        guard !decoded.isEmpty else { return }
        composerParity.richAttachmentsByDraftKey[key] = decoded
        pruneRichAttachmentsCacheIfNeeded(keeping: key)
    }

    private func decodePersistedRichAttachmentsFromActiveComposerDraft() -> [OrbitMacRichAttachment] {
        var result: [OrbitMacRichAttachment] = []
        var seenIds = Set<String>()

        if let rawAttachments = composer.attachmentsJson,
           !OrbitComposerDraftRecord.isEmptyJsonPayload(rawAttachments),
           let data = rawAttachments.data(using: .utf8) {
            if let envelopes = try? JSONDecoder().decode([PersistedRichAttachmentEnvelope].self, from: data) {
                for env in envelopes {
                    if let item = env.toRichAttachment(), seenIds.insert(item.id).inserted {
                        result.append(item)
                    }
                }
            } else if let legacyPaths = try? JSONDecoder().decode([String].self, from: data) {
                for rawPath in legacyPaths {
                    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let id = "persisted::\(trimmed)"
                    guard seenIds.insert(id).inserted else { continue }
                    let isImg = OrbitMacComposerParityLogic.isImageURL(URL(fileURLWithPath: trimmed))
                    result.append(
                        OrbitMacRichAttachment(
                            id: id,
                            kind: isImg ? .image(thumbnailData: nil) : .file,
                            displayName: OrbitPathLogic.basename(trimmed),
                            referencePath: trimmed,
                            wasStagedToHost: isImg,
                            isUploading: false
                        )
                    )
                }
            }
        }

        if let rawPastes = composer.pastedAttachmentsJson,
           !OrbitComposerDraftRecord.isEmptyJsonPayload(rawPastes),
           let data = rawPastes.data(using: .utf8),
           let pastes = try? JSONDecoder().decode([PersistedLargePasteEnvelope].self, from: data) {
            for paste in pastes where seenIds.insert(paste.id).inserted {
                result.append(
                    OrbitMacRichAttachment(
                        id: paste.id,
                        kind: .largePaste(content: paste.content, lineCount: paste.lineCount, charCount: paste.charCount),
                        displayName: paste.label,
                        subtitle: "\(paste.charCount) chars",
                        sizeBytes: UInt64(paste.content.utf8.count),
                        isUploading: false
                    )
                )
            }
        }

        if let rawQuotes = composer.diffQuotesJson,
           !OrbitComposerDraftRecord.isEmptyJsonPayload(rawQuotes),
           let data = rawQuotes.data(using: .utf8),
           let quotes = try? JSONDecoder().decode([PersistedDiffQuoteEnvelope].self, from: data) {
            for quote in quotes where seenIds.insert(quote.id).inserted {
                result.append(
                    OrbitMacRichAttachment(
                        id: quote.id,
                        kind: .diffQuote(path: quote.path, lineRange: quote.lineRange, snippet: quote.snippet),
                        displayName: OrbitPathLogic.basename(quote.path),
                        referencePath: quote.path,
                        subtitle: quote.lineRange,
                        isUploading: false
                    )
                )
            }
        }

        return result
    }

    static func mergeRichAttachments(
        _ rich: [OrbitMacRichAttachment],
        withLegacy legacy: [OrbitMacComposerAttachment]
    ) -> [OrbitMacRichAttachment] {
        guard !legacy.isEmpty else { return rich }
        var existingIds = Set(rich.map(\.id))
        var existingPaths = Set(rich.compactMap(\.referencePath))
        var merged = rich
        for item in legacy {
            if existingIds.contains(item.id) || existingPaths.contains(item.referencePath) {
                continue
            }
            existingIds.insert(item.id)
            existingPaths.insert(item.referencePath)
            merged.append(
                OrbitMacRichAttachment(
                    id: item.id,
                    kind: item.isImage ? .image(thumbnailData: nil) : .file,
                    displayName: item.displayName,
                    referencePath: item.referencePath,
                    wasStagedToHost: item.isImage,
                    isUploading: false
                )
            )
        }
        return merged
    }

    public var hasUploadingRichAttachments: Bool {
        activeRichAttachments.contains(where: \.isUploading)
    }

    public var effectiveDraftUseWorktree: Bool {
        composerParity.draftUseWorktreeOverride ?? windowPreferences?.defaultUseWorktree ?? false
    }

    public var activeComposerSlashDirective: OrbitSlashDirectiveKind? {
        if let parsed = OrbitSlashDirectiveKind.parse(composer.slashDirectiveRaw) {
            return parsed
        }
        return composerParity.activeSlashDirective
    }

    public var isComposerSubmitting: Bool {
        composerParity.inFlightSubmitKeys.contains(composer.activeDraftKey)
    }

    public var activeHostAcpAgents: [FfiAcpAgentAvailability] {
        guard let hostId = activeComposerHostId else { return [] }
        if let detailAgents = fleet.hostDetailsById[hostId]?.acpAgents, !detailAgents.isEmpty {
            return detailAgents
        }
        return composerParity.acpAgentsByHost[hostId] ?? []
    }

    public var activeHostProfiles: [OrbitMacAgentProfileSummary] {
        guard let hostId = activeComposerHostId else { return [] }
        return composerParity.profilesByHost[hostId] ?? []
    }

    public func setComposerSlashDirective(_ directive: OrbitSlashDirectiveKind?) {
        composerParity.activeSlashDirective = directive
        composer.slashDirectiveRaw = directive?.rawValue
        scheduleComposerDraftPersist()
    }

    public func stageDroppedFilesSmart(_ urls: [URL]) {
        let draftKey = effectiveActiveComposerDraftKey
        guard !draftKey.isEmpty, !urls.isEmpty else { return }

        let targetHostId = activeComposerHostId
        let hostCard: FfiHostCard? = targetHostId.flatMap { hid in
            fleet.hostDetailsById[hid]?.host ?? fleet.hosts.first(where: { $0.hostId == hid })
        }
        let isRemoteHost = !(hostCard?.isLocal ?? false)

        for url in urls {
            let isImage = OrbitMacComposerParityLogic.isImageURL(url)
            let filename = url.lastPathComponent.isEmpty ? OrbitPathLogic.basename(url.path) : url.lastPathComponent
            let requiresHostStaging = isImage || isRemoteHost

            if !requiresHostStaging {
                let existing = richAttachments(forDraftKey: draftKey)
                guard !existing.contains(where: { $0.referencePath == url.path }) else { continue }
                let sizeBytes: UInt64? = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) }
                let attachment = OrbitMacRichAttachment(
                    kind: .file,
                    displayName: filename,
                    referencePath: url.path,
                    subtitle: OrbitMacComposerParityLogic.compactParentDirectory(url.path),
                    sizeBytes: sizeBytes,
                    wasStagedToHost: false,
                    isUploading: false
                )
                appendRichAttachment(attachment, forDraftKey: draftKey)
                syncLegacyAttachmentMirror(attachment, forDraftKey: draftKey)
                continue
            }

            guard let desktop = session?.desktop, let hostId = targetHostId else {
                showToast(OrbitL10n.tr("Connect a host before attaching files"), style: .warning)
                return
            }

            let attachmentId = UUID().uuidString
            let placeholder = OrbitMacRichAttachment(
                id: attachmentId,
                kind: isImage ? .image(thumbnailData: nil) : .file,
                displayName: filename,
                referencePath: nil,
                subtitle: isRemoteHost ? hostCard?.displayName : nil,
                wasStagedToHost: true,
                isUploading: true
            )
            appendRichAttachment(placeholder, forDraftKey: draftKey)
            composerParity.failedUploadSourceURLById[attachmentId] = url
            let expectedEpoch = composerParity.draftEpochByKey[draftKey] ?? 0

            uploadLocalURLToHost(
                url: url,
                filename: filename,
                isImage: isImage,
                attachmentId: attachmentId,
                draftKey: draftKey,
                expectedEpoch: expectedEpoch,
                hostId: hostId,
                desktop: desktop
            )
        }
    }

    public func retryFailedRichAttachment(id: String) {
        let draftKey = effectiveActiveComposerDraftKey
        guard !draftKey.isEmpty,
              let sourceURL = composerParity.failedUploadSourceURLById[id],
              let list = composerParity.richAttachmentsByDraftKey[draftKey],
              let existing = list.first(where: { $0.id == id }),
              let desktop = session?.desktop,
              let hostId = activeComposerHostId else {
            return
        }
        let expectedEpoch = composerParity.draftEpochByKey[draftKey] ?? 0
        mutateRichAttachment(id: id, inDraftKey: draftKey) { item in
            item.isUploading = true
            item.errorMessage = nil
        }
        uploadLocalURLToHost(
            url: sourceURL,
            filename: existing.displayName,
            isImage: existing.isImage,
            attachmentId: id,
            draftKey: draftKey,
            expectedEpoch: expectedEpoch,
            hostId: hostId,
            desktop: desktop
        )
    }

    private func uploadLocalURLToHost(
        url: URL,
        filename: String,
        isImage: Bool,
        attachmentId: String,
        draftKey: String,
        expectedEpoch: UInt64,
        hostId: String,
        desktop: OrbitDesktopCore
    ) {
        Task { @MainActor [weak self] in
            do {
                let prepared: (bytes: Data, thumb: Data?) = try await Task.detached(priority: .userInitiated) {
                    let resourceValues = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                    if resourceValues.isDirectory == true {
                        throw NSError(
                            domain: "OrbitMacAttachmentUpload",
                            code: 400,
                            userInfo: [NSLocalizedDescriptionKey: "Folders cannot be uploaded as binary attachments"]
                        )
                    }
                    if let fileSize = resourceValues.fileSize,
                       fileSize > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                        throw NSError(
                            domain: "OrbitMacAttachmentUpload",
                            code: 413,
                            userInfo: [NSLocalizedDescriptionKey: "Attachment exceeds 50 MB upload limit"]
                        )
                    }
                    let rawData = try Data(contentsOf: url, options: [.mappedIfSafe])
                    if rawData.count > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                        throw NSError(
                            domain: "OrbitMacAttachmentUpload",
                            code: 413,
                            userInfo: [NSLocalizedDescriptionKey: "Attachment exceeds 50 MB upload limit"]
                        )
                    }
                    let thumb = isImage
                        ? OrbitMacComposerParityLogic.makeImageThumbnailData(from: rawData, maxPixelSize: 160)
                        : nil
                    return (rawData, thumb)
                }.value

                guard let self, self.session != nil else { return }
                guard (self.composerParity.draftEpochByKey[draftKey] ?? 0) == expectedEpoch,
                      self.hasRichAttachment(id: attachmentId, inDraftKey: draftKey) else {
                    self.composerParity.failedUploadSourceURLById.removeValue(forKey: attachmentId)
                    return
                }

                if isImage, let thumb = prepared.thumb {
                    self.mutateRichAttachment(id: attachmentId, inDraftKey: draftKey) { item in
                        item.kind = .image(thumbnailData: thumb)
                        item.sizeBytes = UInt64(prepared.bytes.count)
                    }
                }

                let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.stageHostAttachmentBytes(hostId: hostId, filename: filename, bytes: prepared.bytes)
                }

                guard self.session != nil else { return }
                guard (self.composerParity.draftEpochByKey[draftKey] ?? 0) == expectedEpoch,
                      self.hasRichAttachment(id: attachmentId, inDraftKey: draftKey) else {
                    self.composerParity.failedUploadSourceURLById.removeValue(forKey: attachmentId)
                    return
                }

                var settledAttachment: OrbitMacRichAttachment?
                self.mutateRichAttachment(id: attachmentId, inDraftKey: draftKey) { item in
                    item.referencePath = staged.path
                    item.sizeBytes = staged.sizeBytes
                    item.wasStagedToHost = true
                    item.isUploading = false
                    item.errorMessage = nil
                    settledAttachment = item
                }
                self.composerParity.failedUploadSourceURLById.removeValue(forKey: attachmentId)

                if let settled = settledAttachment {
                    self.syncLegacyAttachmentMirror(settled, forDraftKey: draftKey)
                }
                if self.composer.activeDraftKey == draftKey {
                    self.showToast(OrbitL10n.fmt("Attached %@", filename), style: .success)
                }
            } catch {
                guard let self, self.session != nil else { return }
                let message = error.localizedDescription
                self.lastActionError = message
                if (self.composerParity.draftEpochByKey[draftKey] ?? 0) == expectedEpoch {
                    self.mutateRichAttachment(id: attachmentId, inDraftKey: draftKey) { item in
                        item.isUploading = false
                        item.errorMessage = message
                    }
                }
                self.showToast(message, style: .error)
            }
        }
    }

    public func addLargePasteChip(content: String) {
        let draftKey = effectiveActiveComposerDraftKey
        guard !draftKey.isEmpty, !content.isEmpty else { return }
        let lines = OrbitMacComposerParityLogic.lineCount(of: content)
        let chars = content.count
        let label = OrbitL10n.fmt("Pasted text · %d lines", max(1, lines))
        let item = OrbitMacRichAttachment(
            kind: .largePaste(content: content, lineCount: lines, charCount: chars),
            displayName: label,
            subtitle: "\(chars) chars",
            sizeBytes: UInt64(content.utf8.count),
            isUploading: false
        )
        appendRichAttachment(item, forDraftKey: draftKey)
    }

    public func addRichAttachment(_ attachment: OrbitMacRichAttachment) {
        let draftKey = effectiveActiveComposerDraftKey
        guard !draftKey.isEmpty else { return }
        addRichAttachment(attachment, forDraftKey: draftKey)
    }

    func addRichAttachment(_ attachment: OrbitMacRichAttachment, forDraftKey draftKey: String) {
        guard !draftKey.isEmpty else { return }
        appendRichAttachment(attachment, forDraftKey: draftKey)
        if !attachment.isUploading, attachment.referencePath != nil {
            syncLegacyAttachmentMirror(attachment, forDraftKey: draftKey)
        }
    }

    static func restoredRichAttachments(
        from badges: [FfiPromptBadge],
        existingPaths: Set<String> = []
    ) -> [OrbitMacRichAttachment] {
        var seen = existingPaths
        var restored: [OrbitMacRichAttachment] = []
        for badge in badges {
            let trimmedPath = (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty, seen.insert(trimmedPath).inserted else { continue }
            let trimmedLabel = badge.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedLabel.isEmpty ? OrbitPathLogic.basename(trimmedPath) : trimmedLabel
            switch badge.kind {
            case "image":
                restored.append(
                    OrbitMacRichAttachment(
                        kind: .image(thumbnailData: nil),
                        displayName: displayName,
                        referencePath: trimmedPath,
                        wasStagedToHost: true,
                        isUploading: false
                    )
                )
            case "file", "pdf", "audio", "video":
                let isStaged = trimmedPath.contains("/.orbit/attachments/")
                    || trimmedPath.contains("/orbit-attachments/")
                restored.append(
                    OrbitMacRichAttachment(
                        kind: .file,
                        displayName: displayName,
                        referencePath: trimmedPath,
                        wasStagedToHost: isStaged,
                        isUploading: false
                    )
                )
            default:
                continue
            }
        }
        return restored
    }

    public func removeRichAttachment(id: String) {
        let draftKey = effectiveActiveComposerDraftKey
        guard !draftKey.isEmpty else { return }
        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: draftKey)
        composerParity.failedUploadSourceURLById.removeValue(forKey: id)
        if var list = composerParity.richAttachmentsByDraftKey[draftKey] {
            list.removeAll { $0.id == id }
            if list.isEmpty {
                composerParity.richAttachmentsByDraftKey.removeValue(forKey: draftKey)
            } else {
                composerParity.richAttachmentsByDraftKey[draftKey] = list
            }
        }
        attachmentsByDraftKey[draftKey]?.removeAll { $0.id == id }
        syncRichAttachmentsToDraftStore(forDraftKey: draftKey)
    }

    public func clearRichAttachments(forDraftKey draftKey: String) {
        guard !draftKey.isEmpty else { return }
        clearRichAttachmentsInMemory(forDraftKey: draftKey)
        syncRichAttachmentsToDraftStore(forDraftKey: draftKey)
    }

    func clearRichAttachmentsInMemory(forDraftKey draftKey: String) {
        guard !draftKey.isEmpty else { return }
        composerParity.draftEpochByKey[draftKey] = (composerParity.draftEpochByKey[draftKey] ?? 0) &+ 1
        if let existing = composerParity.richAttachmentsByDraftKey.removeValue(forKey: draftKey) {
            for item in existing {
                composerParity.failedUploadSourceURLById.removeValue(forKey: item.id)
            }
        }
        attachmentsByDraftKey.removeValue(forKey: draftKey)
    }

    private func appendRichAttachment(_ item: OrbitMacRichAttachment, forDraftKey key: String) {
        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: key)
        var list = composerParity.richAttachmentsByDraftKey[key] ?? []
        list.append(item)
        composerParity.richAttachmentsByDraftKey[key] = list
        pruneRichAttachmentsCacheIfNeeded(keeping: key)
        syncRichAttachmentsToDraftStore(forDraftKey: key)
    }

    private func hasRichAttachment(id: String, inDraftKey key: String) -> Bool {
        composerParity.richAttachmentsByDraftKey[key]?.contains(where: { $0.id == id }) == true
    }

    private func mutateRichAttachment(
        id: String,
        inDraftKey key: String,
        _ transform: (inout OrbitMacRichAttachment) -> Void
    ) {
        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: key)
        guard var list = composerParity.richAttachmentsByDraftKey[key],
              let idx = list.firstIndex(where: { $0.id == id }) else {
            return
        }
        transform(&list[idx])
        composerParity.richAttachmentsByDraftKey[key] = list
        syncRichAttachmentsToDraftStore(forDraftKey: key)
    }

    private func syncLegacyAttachmentMirror(_ item: OrbitMacRichAttachment, forDraftKey key: String) {
        guard let refPath = item.referencePath, !refPath.isEmpty else { return }
        switch item.kind {
        case .file, .image:
            var list = attachmentsByDraftKey[key] ?? []
            if let existingIdx = list.firstIndex(where: { $0.id == item.id }) {
                list[existingIdx] = OrbitMacComposerAttachment(
                    id: item.id,
                    displayName: item.displayName,
                    referencePath: refPath,
                    isImage: item.isImage
                )
            } else {
                list.append(
                    OrbitMacComposerAttachment(
                        id: item.id,
                        displayName: item.displayName,
                        referencePath: refPath,
                        isImage: item.isImage
                    )
                )
            }
            attachmentsByDraftKey[key] = list
        default:
            break
        }
    }

    func encodedRichAttachmentDraftPayloads(
        from items: [OrbitMacRichAttachment]
    ) -> (pastesJson: String?, quotesJson: String?, attachmentsJson: String?) {
        let pastes: [PersistedLargePasteEnvelope] = items.compactMap { item in
            guard case let .largePaste(content, lineCount, charCount) = item.kind else { return nil }
            return PersistedLargePasteEnvelope(
                id: item.id,
                label: item.displayName,
                content: content,
                lineCount: lineCount,
                charCount: charCount
            )
        }
        let quotes: [PersistedDiffQuoteEnvelope] = items.compactMap { item in
            guard case let .diffQuote(path, lineRange, snippet) = item.kind else { return nil }
            return PersistedDiffQuoteEnvelope(
                id: item.id,
                path: path,
                lineRange: lineRange,
                snippet: snippet
            )
        }
        let persistedAttachments: [PersistedRichAttachmentEnvelope] = items.compactMap {
            PersistedRichAttachmentEnvelope(from: $0)
        }
        return (
            pastesJson: pastes.isEmpty ? nil : Self.encodeCompactJson(pastes),
            quotesJson: quotes.isEmpty ? nil : Self.encodeCompactJson(quotes),
            attachmentsJson: persistedAttachments.isEmpty ? nil : Self.encodeCompactJson(persistedAttachments)
        )
    }

    func syncRichAttachmentsToDraftStore(forDraftKey key: String) {
        guard !key.isEmpty else { return }
        let items = Self.mergeRichAttachments(
            composerParity.richAttachmentsByDraftKey[key] ?? [],
            withLegacy: attachmentsByDraftKey[key] ?? []
        )
        let encoded = encodedRichAttachmentDraftPayloads(from: items)
        let pastesJson = encoded.pastesJson
        let quotesJson = encoded.quotesJson
        let attachmentsJson = encoded.attachmentsJson

        if composer.activeDraftKey == key {
            composerParity.dirtyRichAttachmentDraftKeys.remove(key)
            composer.pastedAttachmentsJson = pastesJson
            composer.diffQuotesJson = quotesJson
            composer.attachmentsJson = attachmentsJson
            scheduleComposerDraftPersist()
            return
        }

        composerParity.dirtyRichAttachmentDraftKeys.insert(key)
        guard let core = session?.core else { return }
        let cachedBase = composer.cachedDraftRecord(forKey: key)
        let fallbackMode = composer.deliveryMode
        let expectedEpoch = composerParity.draftEpochByKey[key] ?? 0
        Task { @MainActor [weak self] in
            guard let self,
                  self.session != nil,
                  (self.composerParity.draftEpochByKey[key] ?? 0) == expectedEpoch else {
                return
            }
            await OrbitCoreExecutor.shared.run(lane: .localStore) {
                let diskBase: OrbitComposerDraftRecord? = {
                    guard let raw = try? core.getComposerDraft(draftKey: key),
                          let data = raw.data(using: .utf8) else {
                        return nil
                    }
                    return try? JSONDecoder().decode(OrbitComposerDraftRecord.self, from: data)
                }()
                var record = cachedBase ?? diskBase ?? OrbitComposerDraftRecord(deliveryMode: fallbackMode)
                record.pastedAttachmentsJson = pastesJson
                record.diffQuotesJson = quotesJson
                record.attachmentsJson = attachmentsJson
                record.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                if record.isEmpty {
                    try? core.deleteComposerDraft(draftKey: key)
                } else if let encoded = try? JSONEncoder().encode(record),
                          let json = String(data: encoded, encoding: .utf8) {
                    try? core.setComposerDraft(draftKey: key, draftJson: json)
                }
            }
        }
    }

    private func pruneRichAttachmentsCacheIfNeeded(keeping activeKey: String) {
        guard composerParity.richAttachmentsByDraftKey.count > 32 else { return }
        var evictedIds = Set<String>()
        composerParity.richAttachmentsByDraftKey = composerParity.richAttachmentsByDraftKey.filter { key, list in
            let keep = key == activeKey || !list.isEmpty
            if !keep {
                for item in list { evictedIds.insert(item.id) }
            }
            return keep
        }
        if composerParity.richAttachmentsByDraftKey.count > 32 {
            for key in Array(composerParity.richAttachmentsByDraftKey.keys) where key != activeKey {
                if let removed = composerParity.richAttachmentsByDraftKey.removeValue(forKey: key) {
                    for item in removed { evictedIds.insert(item.id) }
                }
                if composerParity.richAttachmentsByDraftKey.count <= 32 { break }
            }
        }
        for id in evictedIds {
            composerParity.failedUploadSourceURLById.removeValue(forKey: id)
        }
    }

    private static func encodeCompactJson<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
