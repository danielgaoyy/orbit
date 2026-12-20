import Foundation

// MARK: - Mention Context Resolution (`@folder`, `@terminal`, 10-Kind `@` Mentions)

struct ResolvedTerminalMentions {
    var byToken: [String: String] = [:]
    var fallbackOutput: String? = nil
}

struct MappedComposeInputs {
    var contexts: [FfiComposerContextInput] = []
    var quotes: [FfiComposerQuoteInput] = []
    var pastes: [FfiComposerPasteInput] = []
    var skillSlugs: [String] = []
    var skillBadges: [FfiPromptBadge] = []
}

extension OrbitMacAppStore {
    func resolveWorkspaceFilesForInlineMentions(
        _ inlineMentions: [OrbitComposerInlineMentionRecord],
        rawText: String,
        hostId: String?,
        cwd: String,
        core: OrbitMobileCore
    ) async -> [String] {
        let cached = workspaceFiles(hostId: hostId, cwd: cwd)
        let checkDraftPresence = !rawText.isEmpty
        let hasFolderMention = inlineMentions.contains { mention in
            guard mention.kind.lowercased() == "folder", !mention.token.isEmpty else { return false }
            if checkDraftPresence,
               !OrbitSymbolMentionsLogic.containsInlineMentionToken(draft: rawText, token: mention.token) {
                return false
            }
            return true
        }
        guard hasFolderMention, cached.isEmpty else { return cached }
        let normCwd = OrbitMacWorkbenchDomainStore.normalizeCwd(cwd)
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty,
              !normCwd.isEmpty,
              normCwd != "~" else {
            return cached
        }

        var fetched: [String] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            let direct = core.workspaceFiles(hostId: hid, cwd: normCwd)
            if !direct.isEmpty { return direct }
            core.fetchWorkspaceFiles(hostId: hid, cwd: normCwd)
            return []
        }
        if fetched.isEmpty {
            for _ in 0..<10 {
                guard !Task.isCancelled, session != nil else { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
                let polled = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.workspaceFiles(hostId: hid, cwd: normCwd)
                }
                if !polled.isEmpty {
                    fetched = polled
                    break
                }
            }
        }
        if !fetched.isEmpty, session != nil {
            let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
            workbench.setWorkspaceFiles(fetched, forKey: key)
            workbench.workspaceFilesPhaseByKey[key] = .loaded
            let activeNorm = OrbitMacWorkbenchDomainStore.normalizeCwd(activeCwd)
            if activeComposerHostId == hid && activeNorm == normCwd && activeWorkspaceFiles != fetched {
                activeWorkspaceFiles = fetched
                workspaceFilesVersion &+= 1
            }
            return fetched
        }
        return cached
    }

    func resolveTerminalOutputForInlineMentions(
        _ inlineMentions: [OrbitComposerInlineMentionRecord],
        rawText: String,
        hostId: String?,
        core: OrbitMobileCore
    ) async -> ResolvedTerminalMentions {
        let checkDraftPresence = !rawText.isEmpty
        let terminalMentions = inlineMentions.filter { mention in
            let kind = mention.kind.lowercased()
            guard (kind == "terminal" || kind == "terminal_output"), !mention.token.isEmpty else {
                return false
            }
            if checkDraftPresence,
               !OrbitSymbolMentionsLogic.containsInlineMentionToken(draft: rawText, token: mention.token) {
                return false
            }
            return true
        }
        guard !terminalMentions.isEmpty,
              let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty else {
            return ResolvedTerminalMentions()
        }

        let desktop = session?.desktop
        let tabsForHost = ui.terminalTabsByHost[hid] ?? []
        let fallbackActiveTermId = ui.activeTerminalIdByHost[hid]
            ?? fleet.hostDetailsById[hid]?.activeTerminalId
        let detailActiveSlot = fleet.hostDetailsById[hid]?.activeTerminalSlot ?? 0

        struct MentionTerminalQuery: Sendable {
            let token: String
            let explicitTermId: String?
            let explicitSlot: UInt8?
            let localSurfaceTail: String?
        }

        let queries: [MentionTerminalQuery] = terminalMentions.map { mention in
            let storedPath = Self.nonEmptyTrimmed(mention.path)
            let storedSlot: UInt8? = {
                if let num = mention.number, num > 0, num <= 250 { return UInt8(num) }
                if let p = storedPath, p.hasPrefix("slot-"),
                   let parsed = UInt8(p.dropFirst(5)), parsed > 0 {
                    return parsed
                }
                if let p = storedPath,
                   let tabSlot = tabsForHost.first(where: { $0.terminalId == p })?.slot,
                   tabSlot > 0 {
                    return tabSlot
                }
                return nil
            }()
            let candidateSurfaceId = storedPath ?? fallbackActiveTermId
            let surfaceTail: String? = {
                guard let cid = candidateSurfaceId, !cid.isEmpty else { return nil }
                let tail = OrbitTerminalSurfaceRegistry.shared
                    .existingSurface(hostId: hid, terminalId: cid)?
                    .recentPlainTail(maxLines: 200) ?? ""
                let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }()
            return MentionTerminalQuery(
                token: mention.token,
                explicitTermId: storedPath,
                explicitSlot: storedSlot,
                localSurfaceTail: surfaceTail
            )
        }

        let resolvedByToken: [String: String] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            func extractLines(from screen: FfiTerminalScreen?, allowHostFallback: Bool) -> String? {
                var lines: [String] = []
                if let screen {
                    if !screen.scrollbackLines.isEmpty {
                        lines.append(contentsOf: screen.scrollbackLines)
                    } else if allowHostFallback {
                        let fallbackScrollback = core.terminalScrollback(hostId: hid)
                        if !fallbackScrollback.isEmpty {
                            lines.append(contentsOf: fallbackScrollback)
                        }
                    }
                    var visibleRows = screen.rowsData.map { row -> String in
                        let joined = row.spans.map(\.text).joined()
                        var end = joined.endIndex
                        while end > joined.startIndex {
                            let prev = joined.index(before: end)
                            if joined[prev] == " " || joined[prev] == "\t" {
                                end = prev
                            } else {
                                break
                            }
                        }
                        return String(joined[..<end])
                    }
                    while let last = visibleRows.last, last.isEmpty {
                        visibleRows.removeLast()
                    }
                    lines.append(contentsOf: visibleRows)
                } else if allowHostFallback {
                    lines = core.terminalScrollback(hostId: hid)
                }

                while let first = lines.first, first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.removeFirst()
                }
                while let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.removeLast()
                }
                guard !lines.isEmpty else { return nil }
                return lines.suffix(200).joined(separator: "\n")
            }

            var out: [String: String] = [:]
            for query in queries {
                if let local = query.localSurfaceTail, !local.isEmpty {
                    out[query.token] = local
                    continue
                }
                var targetSlot: UInt8? = nil
                var allowHostFallback = false

                // 1. Inspect stored `mention.path` (`terminalId`) and `mention.number` (`slot`) FIRST!
                if let termId = query.explicitTermId, !termId.isEmpty {
                    if termId.hasPrefix("slot-"),
                       let parsed = UInt8(termId.dropFirst(5)),
                       parsed > 0 {
                        targetSlot = parsed
                    } else if let desktop,
                              let ensured = try? desktop.ensureTerminalSlot(hostId: hid, terminalId: termId),
                              ensured > 0 {
                        targetSlot = ensured
                    } else if let slot = query.explicitSlot {
                        targetSlot = slot
                    }
                    allowHostFallback = (termId == fallbackActiveTermId)
                } else if let slot = query.explicitSlot {
                    targetSlot = slot
                    allowHostFallback = (slot == detailActiveSlot || detailActiveSlot == 0)
                } else {
                    // 2. Fall back to `ui.activeTerminalIdByHost[hid]` only when mention had no explicit terminal.
                    allowHostFallback = true
                    var fallbackSlot: UInt8 = detailActiveSlot > 0 ? detailActiveSlot : 1
                    if let activeId = fallbackActiveTermId, !activeId.isEmpty {
                        if activeId.hasPrefix("slot-"),
                           let parsed = UInt8(activeId.dropFirst(5)),
                           parsed > 0 {
                            fallbackSlot = parsed
                        } else if let desktop,
                                  let ensured = try? desktop.ensureTerminalSlot(hostId: hid, terminalId: activeId),
                                  ensured > 0 {
                            fallbackSlot = ensured
                        }
                    }
                    targetSlot = fallbackSlot
                }

                let screen: FfiTerminalScreen? = {
                    if let s = targetSlot, s > 0 {
                        if let slotScreen = core.terminalScreenSlot(hostId: hid, slot: s) {
                            return slotScreen
                        }
                    }
                    return allowHostFallback ? core.terminalScreen(hostId: hid) : nil
                }()
                if let text = extractLines(from: screen, allowHostFallback: allowHostFallback) {
                    out[query.token] = text
                }
            }
            return out
        }

        return ResolvedTerminalMentions(
            byToken: resolvedByToken,
            fallbackOutput: queries.first.flatMap { resolvedByToken[$0.token] }
        )
    }

    func buildComposeInputs(
        from attachments: [OrbitMacRichAttachment],
        inlineMentions: [OrbitComposerInlineMentionRecord] = [],
        rawText: String = "",
        hostId: String? = nil,
        cwd: String = "",
        workspaceFiles: [String]? = nil,
        terminalOutputs: ResolvedTerminalMentions = ResolvedTerminalMentions()
    ) -> MappedComposeInputs {
        var out = MappedComposeInputs()
        for item in attachments {
            switch item.kind {
            case .file:
                guard let path = item.referencePath, !path.isEmpty else { continue }
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                if OrbitMacComposerParityLogic.pdfExtensions.contains(ext) {
                    out.contexts.append(.pdf(path: path, filename: item.displayName))
                } else if OrbitMacComposerParityLogic.audioExtensions.contains(ext) {
                    out.contexts.append(.audio(path: path, filename: item.displayName))
                } else if OrbitMacComposerParityLogic.videoExtensions.contains(ext) {
                    out.contexts.append(.video(path: path, filename: item.displayName))
                } else if item.wasStagedToHost {
                    out.contexts.append(.stagedFile(path: path, filename: item.displayName))
                } else {
                    out.contexts.append(.workspaceFile(path: path))
                }

            case .image:
                guard let path = item.referencePath, !path.isEmpty else { continue }
                out.contexts.append(.image(path: path, filename: item.displayName))

            case let .largePaste(content, _, _):
                out.pastes.append(FfiComposerPasteInput(label: item.displayName, filename: nil, content: content))

            case let .diffQuote(path, lineRange, snippet):
                out.quotes.append(
                    FfiComposerQuoteInput(
                        path: path,
                        lineNumber: OrbitMacComposerParityLogic.parseLineNumber(from: lineRange),
                        code: snippet
                    )
                )

            case let .pdfCitation(path, page):
                let name = "\(OrbitPathLogic.basename(path)) (p.\(page))"
                out.contexts.append(.pdf(path: path, filename: name))

            case let .mediaTimestamp(path, timestamp):
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                let label = "\(OrbitPathLogic.basename(path)) @ \(timestamp)"
                if OrbitMacComposerParityLogic.audioExtensions.contains(ext) {
                    out.contexts.append(.audio(path: path, filename: label))
                } else {
                    out.contexts.append(.video(path: path, filename: label))
                }

            case let .skill(name):
                let cleanSlug = OrbitSlashCommandLogic.normalizeDirectiveLabel(name)
                if !cleanSlug.isEmpty, !out.skillSlugs.contains(cleanSlug) {
                    out.skillSlugs.append(cleanSlug)
                    out.skillBadges.append(FfiPromptBadge(kind: "skill", label: "/\(cleanSlug)", path: item.referencePath))
                }

            case let .domElement(selector, summary):
                out.contexts.append(
                    .domElement(
                        selector: selector,
                        tag: "",
                        textPreview: summary,
                        attributes: [:],
                        computedBox: nil,
                        outerHtmlExcerpt: "",
                        pageUrl: item.referencePath ?? ""
                    )
                )

            case let .symbolMention(token, path, line):
                let cleanName = token.hasPrefix("@") ? String(token.dropFirst()) : token
                let lineNum = UInt32(max(1, line))
                out.contexts.append(
                    .codeSymbol(
                        name: cleanName,
                        symbolKind: "symbol",
                        path: path,
                        startLine: lineNum,
                        endLine: lineNum,
                        signature: nil,
                        container: nil,
                        language: "",
                        snippet: nil
                    )
                )
            }
        }

        appendInlineMentionComposeInputs(
            inlineMentions,
            rawText: rawText,
            hostId: hostId,
            cwd: cwd,
            workspaceFiles: workspaceFiles ?? activeWorkspaceFiles,
            terminalOutputs: terminalOutputs,
            into: &out
        )
        return out
    }

    private func appendInlineMentionComposeInputs(
        _ inlineMentions: [OrbitComposerInlineMentionRecord],
        rawText: String,
        hostId: String?,
        cwd: String,
        workspaceFiles: [String],
        terminalOutputs: ResolvedTerminalMentions,
        into out: inout MappedComposeInputs
    ) {
        guard !inlineMentions.isEmpty else { return }
        let checkDraftPresence = !rawText.isEmpty

        func appendUniqueContext(_ context: FfiComposerContextInput) {
            if !out.contexts.contains(context) {
                out.contexts.append(context)
            }
        }

        let wsKey: String? = {
            guard let hid = Self.nonEmptyTrimmed(hostId), !cwd.isEmpty else { return nil }
            return OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: cwd)
        }()
        let cachedBranches = wsKey.flatMap { workbench.gitBranchesByWorkspaceKey[$0] } ?? []

        for mention in inlineMentions {
            guard !mention.token.isEmpty else { continue }
            if checkDraftPresence,
               !OrbitSymbolMentionsLogic.containsInlineMentionToken(draft: rawText, token: mention.token) {
                continue
            }

            let strippedToken = Self.stripInlineMentionDecorations(mention.token)
            let effectiveKind: String = {
                let rawKind = mention.kind.lowercased()
                if rawKind == "file" || rawKind == "mention" {
                    let lowerToken = strippedToken.lowercased()
                    if lowerToken.hasPrefix("branch:") { return "git_branch" }
                    if lowerToken.hasPrefix("commit:") { return "git_commit" }
                    if lowerToken.hasPrefix("subagent:") { return "subagent" }
                    if lowerToken.hasPrefix("artifact:") { return "artifact" }
                    if lowerToken.hasPrefix("skill:") { return "skill" }
                }
                return rawKind
            }()

            switch effectiveKind {
            case "code_symbol":
                let cleanName = (mention.symbolName?.isEmpty == false ? mention.symbolName : nil)
                    ?? (mention.label?.isEmpty == false ? mention.label : nil)
                    ?? strippedToken
                let cleanPath = Self.cleanInlineMentionPath(mention.path ?? "")
                guard !cleanName.isEmpty || !cleanPath.isEmpty else { continue }
                let startLine = UInt32(max(1, mention.startLine ?? 1))
                let endLine = UInt32(max(Int(startLine), mention.endLine ?? Int(startLine)))
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .codeSymbol(eName, _, ePath, eStart, _, _, _, _, _) = existing {
                        return eName == cleanName && ePath == cleanPath && eStart == startLine
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(
                        .codeSymbol(
                            name: cleanName,
                            symbolKind: (mention.symbolKind?.isEmpty == false ? mention.symbolKind : nil) ?? "symbol",
                            path: cleanPath,
                            startLine: startLine,
                            endLine: endLine,
                            signature: mention.symbolSignature,
                            container: mention.symbolContainer,
                            language: mention.language ?? "",
                            snippet: nil
                        )
                    )
                }

            case "folder":
                var folderPath = Self.cleanInlineMentionPath(mention.path ?? mention.token)
                if folderPath.lowercased().hasPrefix("folder:") {
                    folderPath = String(folderPath.dropFirst(7))
                }
                folderPath = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !folderPath.isEmpty else { continue }
                let matchedFiles = workspaceFiles.filter { file in
                    file == folderPath || file.hasPrefix("\(folderPath)/")
                }
                let treeSummary: String? = matchedFiles.isEmpty
                    ? nil
                    : matchedFiles.prefix(80).joined(separator: "\n")
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .workspaceFolder(ePath, _, _) = existing {
                        return ePath == folderPath
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(
                        .workspaceFolder(
                            path: folderPath,
                            fileCount: UInt32(clamping: matchedFiles.count),
                            treeSummary: treeSummary
                        )
                    )
                }

            case "git_diff", "git_staged_diff", "staged":
                let isStaged = effectiveKind == "git_staged_diff"
                    || effectiveKind == "staged"
                    || mention.staged == true
                let label = (mention.label?.isEmpty == false ? mention.label : nil)
                    ?? (isStaged ? "Staged Diff" : "Working Tree Diff")
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .gitDiff(eStaged, _, _) = existing {
                        return eStaged == isStaged
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(.gitDiff(staged: isStaged, label: label, diffText: nil))
                }

            case "git_branch":
                var branchName = Self.cleanInlineMentionPath(mention.path ?? strippedToken)
                if branchName.lowercased().hasPrefix("branch:") {
                    branchName = String(branchName.dropFirst(7))
                }
                branchName = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !branchName.isEmpty else { continue }
                let matchedBranch = cachedBranches.first(where: { $0.name == branchName })
                var details: [String] = ["Branch: \(branchName)"]
                if matchedBranch?.isCurrent == true {
                    details.append("Checked out as current branch")
                }
                if let upstream = matchedBranch?.upstream, !upstream.isEmpty {
                    details.append("Upstream: \(upstream)")
                }
                if let wt = matchedBranch?.worktreePath, !wt.isEmpty {
                    details.append("Worktree: \(wt)")
                }
                if let title = mention.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !title.isEmpty, title != branchName {
                    details.append(title)
                }
                appendUniqueContext(
                    .assistantQuote(
                        label: "Git Branch: \(branchName)",
                        content: details.joined(separator: "\n")
                    )
                )

            case "git_commit":
                var commitRef = Self.cleanInlineMentionPath(mention.path ?? strippedToken)
                if commitRef.lowercased().hasPrefix("commit:") {
                    commitRef = String(commitRef.dropFirst(7))
                }
                commitRef = commitRef.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !commitRef.isEmpty else { continue }
                var details: [String] = ["Commit Reference: \(commitRef)"]
                if let title = mention.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !title.isEmpty, title != commitRef, title != "@commit:\(commitRef)" {
                    details.append("Summary: \(title)")
                } else if let label = mention.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !label.isEmpty, label != commitRef, label != "@commit:\(commitRef)" {
                    details.append("Summary: \(label)")
                }
                appendUniqueContext(
                    .assistantQuote(
                        label: "Git Commit: \(commitRef)",
                        content: details.joined(separator: "\n")
                    )
                )

            case "terminal_output", "terminal":
                let label = (mention.label?.isEmpty == false ? mention.label : nil) ?? "Terminal Output"
                // Never substitute `mention.title` (the shell tab title, e.g. `"zsh"`) as stdout!
                let liveText = (terminalOutputs.byToken[mention.token] ?? terminalOutputs.fallbackOutput)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let content = (liveText?.isEmpty == false ? liveText! : "(Terminal buffer is empty)")
                appendUniqueContext(.terminalOutput(label: label, content: content))

            case "pr":
                let prNumber = mention.number
                    ?? Self.extractFirstPositiveInt(from: mention.token)
                    ?? Self.extractFirstPositiveInt(from: mention.label ?? "")
                    ?? 0
                let prTitle = (mention.title?.isEmpty == false ? mention.title : nil)
                    ?? (mention.label?.isEmpty == false ? mention.label : nil)
                    ?? "Pull Request"
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .pullRequest(eNum, _, _, _, _, _, _) = existing {
                        return eNum == UInt32(max(0, prNumber))
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(
                        .pullRequest(
                            number: UInt32(max(0, prNumber)),
                            title: prTitle,
                            url: mention.url,
                            state: nil,
                            headRef: nil,
                            baseRef: nil,
                            summary: mention.title
                        )
                    )
                }

            case "web":
                var rawUrl = (mention.url?.isEmpty == false ? mention.url : nil)
                    ?? Self.cleanInlineMentionPath(mention.path ?? mention.token)
                if rawUrl.lowercased().hasPrefix("web:") {
                    rawUrl = String(rawUrl.dropFirst(4))
                }
                let trimmedUrl = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isAllowedDirectRemoteMediaURL(trimmedUrl) != nil else { continue }
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .webUrl(eUrl, _) = existing {
                        return eUrl == trimmedUrl
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(.webUrl(url: trimmedUrl, label: mention.label))
                }

            case "subagent":
                let rawRef = Self.cleanInlineMentionPath(mention.path ?? strippedToken)
                let cleanHandle = rawRef.lowercased().hasPrefix("subagent:")
                    ? String(rawRef.dropFirst(9)).trimmingCharacters(in: .whitespacesAndNewlines)
                    : (strippedToken.lowercased().hasPrefix("subagent:")
                        ? String(strippedToken.dropFirst(9)).trimmingCharacters(in: .whitespacesAndNewlines)
                        : rawRef)
                guard !cleanHandle.isEmpty else { continue }
                let summaryParts = ["Subagent", mention.label, mention.title]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && $0 != cleanHandle }
                let summary = summaryParts.joined(separator: " — ")
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .workspacePeer(eHandle, _) = existing {
                        return eHandle == cleanHandle
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(.workspacePeer(handle: cleanHandle, summary: summary))
                }

            case "workspace_peer":
                let cleanHandle = strippedToken.lowercased().hasPrefix("subagent:")
                    ? String(strippedToken.dropFirst(9))
                    : strippedToken
                guard !cleanHandle.isEmpty else { continue }
                let summary = [mention.label, mention.title]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " — ")
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .workspacePeer(eHandle, _) = existing {
                        return eHandle == cleanHandle
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(.workspacePeer(handle: cleanHandle, summary: summary))
                }

            case "artifact":
                let artifactId = strippedToken.lowercased().hasPrefix("artifact:")
                    ? String(strippedToken.dropFirst(9))
                    : strippedToken
                let label = (mention.label?.isEmpty == false ? mention.label : nil)
                    ?? (artifactId.isEmpty ? "Artifact" : "Artifact \(artifactId)")
                let detail = [
                    artifactId.isEmpty ? nil : "Artifact ID: \(artifactId)",
                    mention.title?.isEmpty == false ? mention.title : nil,
                    mention.path?.isEmpty == false ? "Path: \(mention.path ?? "")" : nil,
                ]
                .compactMap { $0 }
                .joined(separator: "\n")
                appendUniqueContext(.assistantQuote(label: "Artifact: \(label)", content: detail.isEmpty ? label : detail))

            case "skill":
                let slugSource = strippedToken.lowercased().hasPrefix("skill:")
                    ? String(strippedToken.dropFirst(6))
                    : strippedToken
                let cleanSlug = OrbitSlashCommandLogic.normalizeDirectiveLabel(slugSource)
                if !cleanSlug.isEmpty, !out.skillSlugs.contains(cleanSlug) {
                    out.skillSlugs.append(cleanSlug)
                    out.skillBadges.append(FfiPromptBadge(kind: "skill", label: "/\(cleanSlug)", path: mention.path))
                }

            default:
                let cleanPath = Self.cleanInlineMentionPath(mention.path ?? mention.token)
                guard !cleanPath.isEmpty else { continue }
                let alreadyPresent = out.contexts.contains { existing in
                    switch existing {
                    case let .workspaceFile(ePath), let .stagedFile(ePath, _):
                        return ePath == cleanPath
                    default:
                        return false
                    }
                }
                if !alreadyPresent {
                    out.contexts.append(.workspaceFile(path: cleanPath))
                }
            }
        }
    }

    private static func stripInlineMentionDecorations(_ token: String) -> String {
        var value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") {
            value = String(value.dropFirst())
        }
        if value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanInlineMentionPath(_ raw: String) -> String {
        stripInlineMentionDecorations(raw)
    }

    private static func extractFirstPositiveInt(from raw: String) -> Int? {
        let digits = raw
            .drop(while: { !$0.isNumber })
            .prefix(while: { $0.isNumber })
        guard !digits.isEmpty, let value = Int(digits), value > 0 else { return nil }
        return value
    }
}
