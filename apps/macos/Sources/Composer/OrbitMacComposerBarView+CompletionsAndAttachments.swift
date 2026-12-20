import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Autocomplete, Ranked Mentions, Symbols, Managed Skills & Attachment Flows

extension OrbitMacComposerBarView {
    func requestCursorMove(to offset: Int) {
        let nextNonce = (cursorRequest?.nonce ?? 0) &+ 1
        cursorRequest = OrbitComposerCursorRequest(nonce: nextNonce, offset: offset)
    }

    /// Synchronously ranks completion items once on the exact event turn the token changes, and delegates
    /// off-main-thread Rust mention ranking (`rankMentionCandidatesWithWorkspace`), symbol search
    /// (`searchWorkspaceSymbolsJson`), and managed skill hydration (`listManagedSkills`) cleanly to
    /// `OrbitMacComposerAutocompleteState`.
    func handleActiveTokenChanged(_ nextToken: OrbitComposerActiveToken?) {
        // Suppress `/` menu when a slash directive chip is already active or mid-message.
        let effectiveToken: OrbitComposerActiveToken? = {
            guard let nextToken else { return nil }
            if nextToken.trigger == .slash {
                if store.activeComposerSlashDirective != nil { return nil }
                let ns = store.composer.text as NSString
                let before = ns.substring(to: min(nextToken.replaceRange.location, ns.length))
                if before.contains(where: { !$0.isWhitespace }) { return nil }
            }
            return nextToken
        }()

        let tokenChanged = autocompleteState.activeToken != effectiveToken
        autocompleteState.setActiveToken(effectiveToken)
        guard let effectiveToken else { return }
        if !tokenChanged && !autocompleteState.items.isEmpty {
            return
        }
        autocompleteState.ensureManagedSkillsLoaded(store: store)
        if effectiveToken.trigger == .at {
            store.ensureWorkspaceFilesLoaded()
        }
        let richContext = OrbitMacComposerAutocompleteState.buildStoreRichContext(
            store: store,
            managedSkills: autocompleteState.managedSkills
        )
        autocompleteState.recomputeItems(
            for: effectiveToken,
            slashCommands: store.slashCommands,
            slashCommandsVersion: store.slashCommandsVersion,
            workspaceFiles: store.activeWorkspaceFiles,
            workspaceFilesVersion: store.workspaceFilesVersion,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            agentHandlesProvider: { store.autocompleteAgentHandles },
            isDraftSession: store.isDraftNewSession,
            richContext: richContext
        )
        if effectiveToken.trigger == .at {
            autocompleteState.scheduleAsyncAtEnrichment(for: effectiveToken, store: store)
        }
    }

    func handleAutocompleteNavigationKey(_ keyCode: UInt16) -> Bool {
        guard let token = autocompleteState.activeToken, !autocompleteState.items.isEmpty else {
            return false
        }
        switch keyCode {
        case 126: // Up Arrow
            autocompleteState.moveSelection(delta: -1)
            return true
        case 125: // Down Arrow
            autocompleteState.moveSelection(delta: 1)
            return true
        case 48, 36, 76: // Tab or Return
            let idx = autocompleteState.clampedSelectedIndex
            acceptCompletion(autocompleteState.items[idx], replacing: token)
            return true
        case 53: // Escape
            autocompleteState.dismissCurrent()
            return true
        default:
            return false
        }
    }

    func acceptCompletion(_ item: OrbitComposerCompletionItem, replacing token: OrbitComposerActiveToken) {
        if item.trigger == .slash {
            // 1. Tokenize inline directives directly into the leading Liquid Glass directive chip.
            if store.activeComposerSlashDirective == nil,
               let directive = OrbitMacComposerLogic.parseDirectiveToken(item.insertionText) {
                let ns = store.composer.text as NSString
                let safeLoc = min(max(0, token.replaceRange.location), ns.length)
                let safeLen = min(max(0, token.replaceRange.length), max(0, ns.length - safeLoc))
                let updated = ns.replacingCharacters(in: NSRange(location: safeLoc, length: safeLen), with: "")
                var cleaned = updated
                while cleaned.hasPrefix(" ") { cleaned.removeFirst() }
                store.setComposerSlashDirective(directive)
                store.composer.text = cleaned
                requestCursorMove(to: 0)
                autocompleteState.reset()
                store.scheduleComposerDraftPersist()
                return
            }

            // 2. Attach managed skills cleanly as structured skill context chips.
            if item.isSkill {
                let slug = OrbitSlashCommandLogic.normalizeDirectiveLabel(item.insertionText)
                if !slug.isEmpty {
                    let ns = store.composer.text as NSString
                    let safeLoc = min(max(0, token.replaceRange.location), ns.length)
                    let safeLen = min(max(0, token.replaceRange.length), max(0, ns.length - safeLoc))
                    let updated = ns.replacingCharacters(in: NSRange(location: safeLoc, length: safeLen), with: "")
                    store.composer.text = updated
                    requestCursorMove(to: safeLoc)
                    store.addRichAttachment(
                        OrbitMacRichAttachment(
                            kind: .skill(name: slug),
                            displayName: "/\(slug)",
                            subtitle: item.subtitle.isEmpty ? nil : item.subtitle
                        )
                    )
                    autocompleteState.reset()
                    store.scheduleComposerDraftPersist()
                    return
                }
            }
        }

        let applied = OrbitComposerCompletionParser.apply(
            item: item,
            replacing: token,
            in: store.composer.text
        )
        store.composer.text = applied.text
        requestCursorMove(to: applied.cursorUtf16Offset)

        if item.trigger == .at && !item.keepsMenuOpenOnSelect {
            let insertedToken = OrbitComposerCompletionParser.formattedInsertionText(for: item)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            registerInlineMention(from: item, insertedToken: insertedToken)
        }

        if !item.keepsMenuOpenOnSelect {
            autocompleteState.reset()
        }
        store.scheduleComposerDraftPersist()
    }

    // MARK: - Inline Mention Persistence & Zero-Churn Synchronization

    func registerInlineMention(from item: OrbitComposerCompletionItem, insertedToken: String) {
        guard !insertedToken.isEmpty else { return }
        var records = OrbitComposerInlineMentionRecord.decodeArray(from: store.composer.inlineMentionsJson)
        if records.contains(where: { $0.token == insertedToken }) {
            return
        }
        let unwrappedTokenPayload: String = {
            var payload = insertedToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if payload.hasPrefix("@") {
                payload = String(payload.dropFirst())
            }
            if payload.count >= 2 && payload.hasPrefix("\"") && payload.hasSuffix("\"") {
                payload = String(payload.dropFirst().dropLast())
            }
            return payload
        }()

        let kind: String = {
            switch item.kind {
            case .codeSymbol:
                return "code_symbol"
            case .file:
                return "file"
            case .folder, .folderHint:
                return "folder"
            case .agentHandle:
                return "workspace_peer"
            case .subagent:
                return "subagent"
            case .artifact:
                return "artifact"
            case .gitBranch:
                return "git_branch"
            case .gitCommit:
                return "git_commit"
            case .gitDiff:
                return "git_diff"
            case .gitStagedDiff:
                return "git_staged_diff"
            case .pullRequest:
                return "pr"
            case .terminalOutput:
                return "terminal_output"
            case .skill:
                return "skill"
            case .pathRule:
                return "path_rule"
            case .web, .webHint:
                return "web"
            case .generic, .slashCommand:
                let lower = unwrappedTokenPayload.lowercased()
                if lower.hasPrefix("branch:") { return "git_branch" }
                if lower.hasPrefix("commit:") { return "git_commit" }
                if lower.hasPrefix("subagent:") { return "subagent" }
                if lower.hasPrefix("artifact:") { return "artifact" }
                if lower.hasPrefix("folder:") { return "folder" }
                if lower.hasPrefix("skill:") { return "skill" }
                if lower.hasPrefix("web:") { return "web" }
                return "file"
            }
        }()

        if kind == "terminal_output" {
            let hostId = store.activeComposerHostId
            let hostDetail = hostId.flatMap { store.fleet.hostDetailsById[$0] }
            let preferredTerminalId = (item.filePath?.isEmpty == false ? item.filePath : nil)
                ?? hostId.flatMap { store.ui.activeTerminalIdByHost[$0] }
                ?? hostDetail?.activeTerminalId
            let matchedTerminal: FfiTerminalSummary? = {
                if let tid = preferredTerminalId, !tid.isEmpty,
                   let exact = hostDetail?.terminals.first(where: { $0.terminalId == tid }) {
                    return exact
                }
                return hostDetail?.terminals.first
            }()
            let resolvedTerminalId = matchedTerminal?.terminalId ?? preferredTerminalId
            let resolvedSlot: Int? = {
                if let itemSlot = item.startLine, itemSlot > 0 { return itemSlot }
                if let detailSlot = hostDetail?.activeTerminalSlot, detailSlot > 0 { return Int(detailSlot) }
                if let tid = resolvedTerminalId, tid.hasPrefix("slot-"),
                   let parsed = Int(tid.dropFirst(5)), parsed > 0 {
                    return parsed
                }
                return nil
            }()
            let realTabTitle: String? = {
                if let containerTitle = item.symbolContainer?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !containerTitle.isEmpty {
                    return containerTitle
                }
                let raw = matchedTerminal?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return raw.isEmpty ? nil : raw
            }()
            let terminalLabel: String = {
                if let tabTitle = realTabTitle {
                    if let slot = resolvedSlot {
                        return "Terminal \(slot) · \(tabTitle)"
                    }
                    return "Terminal · \(tabTitle)"
                }
                if let slot = resolvedSlot {
                    return "Terminal \(slot)"
                }
                return "@terminal"
            }()
            let terminalPath: String? = resolvedTerminalId ?? resolvedSlot.map { "slot-\($0)" }
            let terminalRecord = OrbitComposerInlineMentionRecord(
                token: insertedToken,
                kind: kind,
                path: terminalPath,
                label: terminalLabel,
                number: resolvedSlot,
                title: realTabTitle
            )
            records.append(terminalRecord)
            saveInlineMentions(records)
            return
        }

        func stripCaseInsensitivePrefix(_ prefix: String, from raw: String) -> String {
            if raw.lowercased().hasPrefix(prefix.lowercased()) {
                return String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return raw
        }

        let rawPath: String? = {
            if let fp = item.filePath, !fp.isEmpty {
                return fp
            }
            switch kind {
            case "folder":
                return stripCaseInsensitivePrefix("folder:", from: unwrappedTokenPayload)
            case "web":
                return stripCaseInsensitivePrefix("web:", from: unwrappedTokenPayload)
            case "git_branch":
                return stripCaseInsensitivePrefix("branch:", from: unwrappedTokenPayload)
            case "git_commit":
                return stripCaseInsensitivePrefix("commit:", from: unwrappedTokenPayload)
            case "subagent":
                return stripCaseInsensitivePrefix("subagent:", from: unwrappedTokenPayload)
            case "artifact":
                return stripCaseInsensitivePrefix("artifact:", from: unwrappedTokenPayload)
            case "skill":
                return nil
            case "git_diff", "git_staged_diff", "pr", "workspace_peer":
                return nil
            default:
                return unwrappedTokenPayload
            }
        }()

        let cleanLabel: String = {
            let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            switch kind {
            case "git_branch":
                let stripped = stripCaseInsensitivePrefix("@branch:", from: trimmedTitle)
                return stripped.isEmpty ? (rawPath ?? trimmedTitle) : stripped
            case "git_commit":
                let stripped = stripCaseInsensitivePrefix("@commit:", from: trimmedTitle)
                return stripped.isEmpty ? (rawPath ?? trimmedTitle) : stripped
            case "subagent":
                let stripped = stripCaseInsensitivePrefix("@subagent:", from: trimmedTitle)
                return stripped.isEmpty ? (rawPath ?? trimmedTitle) : stripped
            case "artifact":
                let stripped = stripCaseInsensitivePrefix("@artifact:", from: trimmedTitle)
                return stripped.isEmpty ? (rawPath ?? trimmedTitle) : stripped
            case "skill":
                let stripped = stripCaseInsensitivePrefix("@skill:", from: trimmedTitle)
                return stripped.isEmpty ? trimmedTitle : stripped
            default:
                return trimmedTitle
            }
        }()

        let prNumber: Int? = {
            guard kind == "pr" else { return nil }
            let digits = unwrappedTokenPayload
                .drop(while: { !$0.isNumber })
                .prefix(while: { $0.isNumber })
            if !digits.isEmpty, let num = Int(digits), num > 0 {
                return num
            }
            let titleDigits = item.title
                .drop(while: { !$0.isNumber })
                .prefix(while: { $0.isNumber })
            if !titleDigits.isEmpty, let num = Int(titleDigits), num > 0 {
                return num
            }
            return nil
        }()
        let record = OrbitComposerInlineMentionRecord(
            token: insertedToken,
            kind: kind,
            path: rawPath,
            label: cleanLabel,
            symbolName: kind == "code_symbol" ? item.title : nil,
            symbolKind: item.symbolKind,
            startLine: item.startLine,
            endLine: item.endLine,
            symbolContainer: item.symbolContainer,
            symbolSignature: item.symbolSignature,
            language: item.language,
            url: kind == "web" ? rawPath : nil,
            number: prNumber,
            title: item.subtitle.isEmpty ? nil : item.subtitle,
            staged: item.kind == .gitStagedDiff ? true : nil
        )
        records.append(record)
        saveInlineMentions(records)
    }

    func removeInlineMention(token: String) {
        let updatedText = OrbitInlineMentionsLogic.removeMention(from: store.composer.text, token: token)
        if updatedText != store.composer.text {
            store.composer.text = updatedText
        }
        var records = OrbitComposerInlineMentionRecord.decodeArray(from: store.composer.inlineMentionsJson)
        records.removeAll { $0.token == token }
        saveInlineMentions(records)
        store.scheduleComposerDraftPersist()
    }

    /// Prunes deleted `@mention` tokens in a single `OrbitInlineMentionsLogic.findSpans` pass
    /// (one UTF-16 buffer conversion across all mentions, zero per-keystroke `JSONDecoder`).
    func pruneOrphanedInlineMentions(in text: String) {
        let decoded = OrbitComposerInlineMentionRecord.decodeCached(
            from: store.composer.inlineMentionsJson
        )
        guard !decoded.records.isEmpty else { return }
        if text.isEmpty {
            saveInlineMentions([])
            return
        }
        let presentTokens = Set(
            OrbitInlineMentionsLogic.findSpans(in: text, mentions: decoded.targets)
                .map(\.mention.token)
        )
        if presentTokens.count < decoded.records.count {
            let kept = decoded.records.filter { presentTokens.contains($0.token) }
            if kept.count != decoded.records.count {
                saveInlineMentions(kept)
            }
        }
    }

    func saveInlineMentions(_ records: [OrbitComposerInlineMentionRecord]) {
        store.composer.inlineMentionsJson = OrbitComposerInlineMentionRecord.encodeArray(records)
    }

    // MARK: - Files, Off-Main Clipboard Image Uploads, Drop & Context Actions

    func handleFilesDropped(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        store.stageDroppedFilesSmart(urls)
        localFocusNonce &+= 1
    }

    /// Inserts the pending upload chip immediately on `@MainActor` and decodes the preview
    /// thumbnail asynchronously off `@MainActor` so `⌘V` on multi-megabyte screenshots never stalls input.
    @discardableResult
    func enqueuePendingClipboardUpload(data: Data, filename: String) -> String {
        let pendingId = UUID().uuidString
        let capturedDraftKey = store.composer.activeDraftKey
        let pending = OrbitComposerPendingClipboardUpload(
            id: pendingId,
            displayName: filename,
            localPreviewImage: nil
        )
        pendingClipboardUploads.append(pending)

        Task { @MainActor in
            let preview: NSImage? = await Task.detached(priority: .userInitiated) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: data)
            }.value
            guard let preview,
                  store.composer.activeDraftKey == capturedDraftKey,
                  let idx = pendingClipboardUploads.firstIndex(where: { $0.id == pendingId }) else {
                return
            }
            pendingClipboardUploads[idx].localPreviewImage = preview
        }

        Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 12_000_000_000)
            } catch {
                return
            }
            pendingClipboardUploads.removeAll { $0.id == pendingId }
        }
        return pendingId
    }

    func clearPendingClipboardUpload(id: String) {
        pendingClipboardUploads.removeAll { $0.id == id }
    }

    func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in fileProviders {
                let resolved: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data,
                           let url = URL(dataRepresentation: data, relativeTo: nil) {
                            continuation.resume(returning: url)
                        } else if let url = item as? URL {
                            continuation.resume(returning: url)
                        } else if let nsurl = item as? NSURL {
                            continuation.resume(returning: nsurl as URL)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let resolved {
                    urls.append(resolved)
                }
            }
            if !urls.isEmpty {
                handleFilesDropped(urls)
            }
        }
        return true
    }

    func pickFilesFromDisk() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let capturedDraftKey = store.composer.activeDraftKey
        OrbitMacOpenPanelPresenter.present(panel) { urls in
            guard store.composer.activeDraftKey == capturedDraftKey else { return }
            handleFilesDropped(urls)
        }
    }

    func attachClipboardImageFromMenu() {
        let pb = NSPasteboard.general
        if let payload = OrbitMacComposerTextView.inspectClipboardImageOrFiles(from: pb) {
            switch payload {
            case let .fileURLs(urls):
                handleFilesDropped(urls)
                return
            case let .imageBytes(data, filename, needsPngConversion):
                let pendingId = enqueuePendingClipboardUpload(data: data, filename: filename)
                if needsPngConversion {
                    store.stageClipboardTiffImageAttachment(
                        tiffData: data,
                        filename: filename,
                        showFailureToast: true
                    ) { _ in
                        clearPendingClipboardUpload(id: pendingId)
                    }
                } else {
                    store.stageClipboardImageAttachment(pngData: data, filename: filename) { _ in
                        clearPendingClipboardUpload(id: pendingId)
                    }
                }
                return
            }
        }
        store.showToast(OrbitL10n.tr("No image found on clipboard"))
    }

    func attachLatestScreenshot() {
        store.attachLatestScreenshotAsync()
    }

    func attachActiveWindowsContext() {
        let targetDraftKey = store.composer.activeDraftKey
        Task { @MainActor in
            let windows = await Task.detached(priority: .userInitiated) {
                OrbitMacContextCaptureService.activeVisibleWindowSummaries()
            }.value
            guard store.composer.activeDraftKey == targetDraftKey else { return }
            guard !windows.isEmpty else {
                store.showToast(OrbitL10n.tr("No visible desktop windows found"))
                return
            }
            let snippet = "[Active macOS Windows: \(windows.joined(separator: "; "))]\n"
            if store.composer.text.isEmpty {
                store.composer.text = snippet
            } else {
                store.composer.text += "\n" + snippet
            }
            requestCursorMove(to: (store.composer.text as NSString).length)
            store.scheduleComposerDraftPersist()
        }
    }

    func insertTriggerPrefix(_ prefix: String) {
        autocompleteState.clearDismissal()
        autocompleteState.selectedIndex = 0

        if prefix == "/" {
            if store.activeComposerSlashDirective != nil {
                store.setComposerSlashDirective(nil)
            }
            let current = store.composer.text
            let nextText: String
            if current.isEmpty {
                nextText = "/"
            } else if current.hasPrefix("/ ") || current == "/" {
                nextText = current
            } else if current.first?.isWhitespace == true {
                nextText = "/" + current
            } else {
                nextText = "/ " + current
            }
            store.composer.text = nextText
            let caretOffset = 1
            requestCursorMove(to: caretOffset)
            localFocusNonce &+= 1
            store.scheduleComposerDraftPersist()
            handleActiveTokenChanged(
                OrbitComposerCompletionParser.activeToken(
                    in: nextText,
                    cursorUtf16Offset: caretOffset
                )
            )
            return
        }

        let current = store.composer.text
        let needsLeadingSpace = !current.isEmpty
            && !current.hasSuffix(" ")
            && !current.hasSuffix("\n")
        let insertion = needsLeadingSpace ? " \(prefix)" : prefix
        let nextText = current + insertion
        let caretOffset = (nextText as NSString).length
        store.composer.text = nextText
        requestCursorMove(to: caretOffset)
        localFocusNonce &+= 1
        store.scheduleComposerDraftPersist()
        handleActiveTokenChanged(
            OrbitComposerCompletionParser.activeToken(
                in: nextText,
                cursorUtf16Offset: caretOffset
            )
        )
    }
}
