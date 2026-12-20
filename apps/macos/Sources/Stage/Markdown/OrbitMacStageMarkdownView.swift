import AppKit
import Observation
import OrbitAppleDesign
import SwiftUI
import os

// MARK: - Native macOS Rich Markdown Renderer (Prose, Diagrams, Math, Code, Tables, Artifacts, Media)

struct OrbitMacStageMarkdownView: View, Equatable {
    let blocks: [FfiRichBlock]
    let fallbackText: String
    let density: OrbitPlatformDensity
    var compact: Bool = false
    var isBubble: Bool = false
    var highlightQuery: String = ""
    var isStreaming: Bool = false
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let router: OrbitMacStageActionRouter

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.orbitPalette) private var environmentPalette

    static func == (lhs: OrbitMacStageMarkdownView, rhs: OrbitMacStageMarkdownView) -> Bool {
        lhs.router === rhs.router
            && lhs.compact == rhs.compact
            && lhs.isBubble == rhs.isBubble
            && lhs.isStreaming == rhs.isStreaming
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.density == rhs.density
            && lhs.subagentEntries == rhs.subagentEntries
            && lhs.fallbackText == rhs.fallbackText
            && lhs.blocks == rhs.blocks
    }

    private var baseFontSize: CGFloat {
        compact
            ? max(13, (density.scaledReadingFontSize - 2.0).rounded())
            : density.scaledReadingFontSize.rounded()
    }

    private var codeFontSize: CGFloat {
        compact
            ? max(12, (density.scaledCodeFontSize - 1.0).rounded())
            : density.scaledCodeFontSize.rounded()
    }

    private var bodyLineSpacing: CGFloat {
        compact ? 4.0 : 6.2
    }

    private var listLineSpacing: CGFloat {
        compact ? 3.5 : 5.0
    }

    fileprivate static func proseInk(_ palette: OrbitPalette, isBubble: Bool) -> Color {
        if isBubble {
            return palette.fgPrimary.opacity(palette.isDark ? 0.94 : 0.95)
        }
        return palette.fgPrimary.opacity(palette.isDark ? 0.90 : 0.92)
    }

    /// Semantic vertical spacing between adjacent Markdown blocks (matching Tauri's editorial
    /// prose rhythm: tight cohesive lists whose inter-item gap exceeds intra-item line spacing,
    /// natural lead-in attachment to lists, generous heading separation, and breathing room
    /// around heavy code/table/quote blocks).
    static func interBlockSpacing(
        previous: FfiRichBlock,
        current: FfiRichBlock,
        compact: Bool,
        isBubble: Bool
    ) -> CGFloat {
        if case .listItem = previous, case let .listItem(_, _, _, depth, _) = current {
            if compact || isBubble { return 4.5 }
            return depth > 0 ? 6.0 : 8.0
        }
        if case .heading = previous {
            return compact ? 4.0 : 6.0
        }
        if case let .heading(level, _) = current {
            switch level {
            case 1: return compact ? 12.0 : 20.0
            case 2: return compact ? 10.0 : 17.0
            default: return compact ? 8.0 : 14.0
            }
        }
        if case .horizontalRule = current { return compact ? 10.0 : 16.0 }
        if case .horizontalRule = previous { return compact ? 10.0 : 16.0 }

        func isHeavyBlock(_ block: FfiRichBlock) -> Bool {
            switch block {
            case .codeBlock, .table, .mathBlock, .media: return true
            default: return false
            }
        }
        if isHeavyBlock(previous) || isHeavyBlock(current) {
            return compact ? 8.0 : (isBubble ? 10.0 : 14.0)
        }
        if case .blockQuote = current { return compact ? 8.0 : 12.0 }
        if case .blockQuote = previous { return compact ? 8.0 : 12.0 }
        if case .paragraph = previous, case .listItem = current {
            return compact ? 5.0 : (isBubble ? 6.0 : 9.0)
        }
        if case .listItem = previous, case .paragraph = current {
            return compact ? 6.0 : (isBubble ? 8.0 : 10.0)
        }

        return compact ? 6.0 : (isBubble ? 8.0 : 12.0)
    }

    private var activePalette: OrbitPalette {
        let isDark = colorScheme == .dark
        if environmentPalette.isDark == isDark {
            return environmentPalette
        }
        return isDark ? .raycastObsidian : .light
    }

    private var activeSubagentMatcher: (matcher: OrbitSubagentNameMatcher?, tag: Int) {
        if let explicit = router.subagentMatcher {
            return (explicit, explicit.signature)
        }
        if !subagentEntries.isEmpty {
            return OrbitStageMarkdownCache.subagentMatcher(for: subagentEntries)
        }
        return (nil, 0)
    }

    fileprivate static func containsInlineDirectiveOpenTag(_ text: String) -> Bool {
        guard text.contains("<") else { return false }
        return text.range(of: "<orbit-artifact", options: .caseInsensitive) != nil
            || text.range(of: "<agent-embed", options: .caseInsensitive) != nil
    }

    private var extractedInlineDirectives: [OrbitParsedInlineArtifactDirective] {
        guard Self.containsInlineDirectiveOpenTag(fallbackText) else { return [] }
        let raw = OrbitInlineArtifactDirectives.extract(from: fallbackText)
        guard !raw.isEmpty else { return [] }
        var seen = Set<String>()
        var deduped: [OrbitParsedInlineArtifactDirective] = []
        for item in raw {
            let key = "\(item.id ?? "")::\(item.title ?? "")::\(item.resourceUri ?? "")"
            if seen.insert(key).inserted {
                deduped.append(item)
            }
        }
        return deduped
    }

    var body: some View {
        let palette = activePalette
        let subagentLookup = activeSubagentMatcher
        let directives = extractedInlineDirectives

        VStack(alignment: .leading, spacing: 0) {
            if blocks.isEmpty {
                fallbackProseView(palette: palette)
            } else {
                let lastBlockIndex = blocks.count - 1
                ForEach(blocks.indices, id: \.self) { idx in
                    let topGap: CGFloat = idx == 0
                        ? 0
                        : Self.interBlockSpacing(
                            previous: blocks[idx - 1],
                            current: blocks[idx],
                            compact: compact,
                            isBubble: isBubble
                        )
                    OrbitMacMarkdownBlockRow(
                        block: blocks[idx],
                        topGap: topGap,
                        baseFontSize: baseFontSize,
                        codeFontSize: codeFontSize,
                        bodyLineSpacing: bodyLineSpacing,
                        listLineSpacing: listLineSpacing,
                        compact: compact,
                        isBubble: isBubble,
                        highlightQuery: highlightQuery,
                        isStreamingTail: isStreaming && idx == lastBlockIndex,
                        palette: palette,
                        subagentMatcher: subagentLookup.matcher,
                        subagentKeyTag: subagentLookup.tag,
                        router: router
                    )
                    .equatable()
                }
            }

            if !directives.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(directives.indices, id: \.self) { idx in
                        inlineDirectiveView(directives[idx], palette: palette)
                    }
                }
                .padding(.top, blocks.isEmpty ? 0 : 10)
            }
        }
        .environment(\.orbitPalette, palette)
        .environment(\.openURL, OpenURLAction { url in
            handleOpenURL(url)
            return .handled
        })
    }

    // MARK: - Rich Link & Subagent Routing

    private func handleOpenURL(_ url: URL) {
        if let subagent = Self.decodeSubagentLink(from: url) {
            router.onOpenSubagent(subagent.agentId, subagent.title)
            return
        }

        let target = Self.decodeOrbitLinkTarget(from: url) ?? url.absoluteString
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Direct `agent://<id>` inline prose links -> `.subagent` inspector tab
        if let subagent = Self.parseAgentScheme(trimmed) {
            router.onOpenSubagent(subagent.agentId, subagent.title)
            return
        }

        guard let parsed = OrbitLinkTargetParser.parse(trimmed) else {
            return
        }

        let explicitScope = router.explicitScope
        let explicitCwd: String? = {
            if let cwd = router.explicitCwd, !cwd.isEmpty {
                return cwd
            }
            if let store = router.resolvedStore,
               let sc = explicitScope,
               !sc.isDraftScope,
               let scCwd = store.resolvedConversationCwd(hostId: sc.hostId, agentId: sc.agentId),
               !scCwd.isEmpty {
                return scCwd
            }
            return router.resolvedStore?.activeCwd
        }()

        switch parsed {
        case let .file(rawPath, startLine, endLine, column):
            let resolution = resolveWorkspaceFilePath(
                rawPath,
                explicitScope: explicitScope,
                explicitCwd: explicitCwd
            )
            let resolvedPath = resolution.path
            if let onOpenFileAtLine = router.onOpenFileAtLine {
                onOpenFileAtLine(resolvedPath, startLine, endLine, column)
                return
            }
            if let store = router.resolvedStore {
                let targetWithLocation = Self.appendFileLocationFragment(
                    path: resolvedPath,
                    startLine: startLine,
                    endLine: endLine,
                    column: column
                )
                store.openStageLink(targetWithLocation, in: explicitScope, cwd: explicitCwd)
                if resolution.needsDeferredBareFilenameLookup,
                   let wsKey = resolution.workspaceCacheKey {
                    Task { @MainActor [weak store] in
                        guard let store else { return }
                        guard let loadedFiles = await Self.waitForWorkspaceFilesLoaded(
                            store: store,
                            key: wsKey
                        ), !loadedFiles.isEmpty else {
                            return
                        }
                        if let unique = OrbitLinkTargetParser.resolveUniqueWorkspaceFileSuffix(
                            candidate: resolvedPath,
                            workspaceFiles: loadedFiles
                        ), unique != resolvedPath {
                            let upgraded = Self.appendFileLocationFragment(
                                path: unique,
                                startLine: startLine,
                                endLine: endLine,
                                column: column
                            )
                            store.openStageLink(upgraded, in: explicitScope, cwd: explicitCwd)
                        }
                    }
                }
                return
            }
            router.onOpenFile(resolvedPath)

        case let .browser(browserURL):
            if let onOpenBrowser = router.onOpenBrowser {
                onOpenBrowser(browserURL)
                return
            }
            if let store = router.resolvedStore {
                store.openStageLink(browserURL, in: explicitScope, cwd: explicitCwd)
                return
            }
            router.onOpenLink(browserURL)

        case let .external(externalURL):
            router.onOpenLink(externalURL)

        case .anchor:
            router.onOpenLink(trimmed)
        }
    }

    @MainActor
    private static func waitForWorkspaceFilesLoaded(
        store: OrbitMacAppStore,
        key: String,
        timeoutNanoseconds: UInt64 = 1_500_000_000
    ) async -> [String]? {
        if let existing = store.workbench.workspaceFilesByKey[key], !existing.isEmpty {
            return existing
        }
        return await withTaskGroup(of: [String]?.self) { group in
            group.addTask { @MainActor in
                while !Task.isCancelled {
                    if let loaded = store.workbench.workspaceFilesByKey[key], !loaded.isEmpty {
                        return loaded
                    }
                    let gate = OSAllocatedUnfairLock<(continuation: CheckedContinuation<Void, Never>?, done: Bool)>(
                        initialState: (nil, false)
                    )
                    @Sendable func resumeOnce() {
                        let cont = gate.withLock { state -> CheckedContinuation<Void, Never>? in
                            guard !state.done else { return nil }
                            state.done = true
                            let c = state.continuation
                            state.continuation = nil
                            return c
                        }
                        cont?.resume()
                    }
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            withObservationTracking {
                                _ = store.workbench.workspaceFilesByKey[key]
                            } onChange: {
                                resumeOnce()
                            }
                            let immediate = gate.withLock { state -> Bool in
                                if state.done || Task.isCancelled {
                                    state.done = true
                                    return true
                                }
                                state.continuation = continuation
                                return false
                            }
                            if immediate {
                                continuation.resume()
                            }
                        }
                    } onCancel: {
                        resumeOnce()
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func appendFileLocationFragment(
        path: String,
        startLine: Int?,
        endLine: Int?,
        column: Int?
    ) -> String {
        guard let startLine, startLine > 0 else { return path }
        var suffix = "#L\(startLine)"
        if let endLine, endLine > 0 {
            suffix += "-L\(endLine)"
        }
        if let column, column > 0 {
            suffix += "C\(column)"
        }
        return path + suffix
    }

    private func resolveWorkspaceFilePath(
        _ rawPath: String,
        explicitScope: OrbitSessionScopeKey?,
        explicitCwd: String?
    ) -> (path: String, needsDeferredBareFilenameLookup: Bool, workspaceCacheKey: String?) {
        guard let store = router.resolvedStore else { return (rawPath, false, nil) }
        let targetHostId = explicitScope?.hostId
            ?? store.activeInspectorScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
        let targetCwd = (explicitCwd?.isEmpty == false ? explicitCwd ?? store.activeCwd : store.activeCwd)
        let normalized = OrbitLinkTargetParser.normalizeWorkspacePathCandidate(rawPath, cwd: targetCwd)

        var wsKey: String?
        let scopedFiles: [String] = {
            if let hid = targetHostId, !hid.isEmpty, !targetCwd.isEmpty, targetCwd != "~" {
                let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: targetCwd)
                wsKey = key
                if let cached = store.workbench.workspaceFilesByKey[key] {
                    return cached
                }
            }
            return store.activeWorkspaceFiles
        }()

        let isBareCandidate = !normalized.hasPrefix("/") && !normalized.contains("/")
        if scopedFiles.isEmpty {
            if let hid = targetHostId, !hid.isEmpty, !targetCwd.isEmpty {
                store.requestWorkspaceFiles(hostId: hid, cwd: targetCwd)
            } else {
                store.ensureWorkspaceFilesLoaded()
            }
        }
        if let unique = OrbitLinkTargetParser.resolveUniqueWorkspaceFileSuffix(
            candidate: normalized,
            workspaceFiles: scopedFiles
        ) {
            return (unique, false, wsKey)
        }
        return (normalized, scopedFiles.isEmpty && isBareCandidate, wsKey)
    }

    @ViewBuilder
    private func inlineDirectiveView(
        _ directive: OrbitParsedInlineArtifactDirective,
        palette: OrbitPalette
    ) -> some View {
        // Distinguish `<agent-embed uri="agent://..." />` subagent cards from artifact cards.
        if let subagentTarget = Self.subagentTarget(from: directive) {
            let matchedEntry = subagentEntries.first(where: {
                $0.childAgentId == subagentTarget.agentId
                    || $0.providerSubagentId == subagentTarget.agentId
                    || $0.id == subagentTarget.agentId
            })
            let entryAvatarStatus: OrbitSubagentAvatarStatus = {
                switch matchedEntry?.status {
                case .running: return .running
                case .completed: return .completed
                case .failed: return .failed
                case .denied: return .canceled
                case nil: return .completed
                }
            }()
            let entrySeed = matchedEntry?.childAgentId
                ?? matchedEntry?.providerSubagentId
                ?? subagentTarget.agentId
            let assignedBySeed = OrbitSubagentAvatarRoster.assign(
                seeds: subagentEntries.map { $0.childAgentId ?? $0.providerSubagentId ?? $0.id }
            )
            let resolvedAsset = OrbitSubagentAvatarRoster.resolve(
                slug: matchedEntry?.avatarSlug,
                assigned: assignedBySeed[entrySeed],
                seed: entrySeed
            )
            Button {
                router.onOpenSubagent(subagentTarget.agentId, subagentTarget.title)
            } label: {
                HStack(spacing: 10) {
                    OrbitSubagentAvatarView(
                        seed: entrySeed,
                        size: 26,
                        assetOverride: resolvedAsset,
                        status: entryAvatarStatus,
                        showStatusBadge: !entryAvatarStatus.isActive
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(subagentTarget.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Text(subagentTarget.agentId)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: 440, alignment: .leading)
                .orbitLiquidGlassSurface(cornerRadius: 11, interactive: true)
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor()
            .help(OrbitL10n.fmt("Inspect subagent %@", subagentTarget.title))
        } else {
            OrbitMacInlineArtifactCard(
                optionalStore: router.resolvedStore,
                directive: directive,
                palette: palette,
                hostId: router.explicitScope?.hostId,
                onOpen: router.onOpenArtifact.map { handler in { handler(directive) } }
            )
        }
    }

    @ViewBuilder
    private func fallbackProseView(palette: OrbitPalette) -> some View {
        let stripped = Self.stripInlineDirectiveTags(from: fallbackText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty {
            if let displayLatex = Self.extractStandaloneDisplayMath(from: stripped) {
                OrbitMacMathBlockView(
                    latex: displayLatex,
                    isDisplay: true,
                    fontSize: baseFontSize,
                    palette: palette,
                    isStreaming: isStreaming
                )
                .equatable()
            } else {
                let attributed = Self.highlightedPlainAttributedString(
                    stripped,
                    fontSize: baseFontSize,
                    highlightQuery: highlightQuery,
                    skipCacheWrite: isStreaming
                )
                Text(attributed)
                    .lineSpacing(bodyLineSpacing)
                    .foregroundStyle(Self.proseInk(palette, isBubble: isBubble))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private static func subagentTarget(
        from directive: OrbitParsedInlineArtifactDirective
    ) -> (agentId: String, title: String)? {
        if let uri = directive.resourceUri, let parsed = parseAgentScheme(uri) {
            let title = (directive.title?.isEmpty == false ? directive.title : nil) ?? parsed.title
            return (parsed.agentId, title)
        }
        return nil
    }

    // MARK: - Inline Directive Stripping, Display Math & Audio/Video Link Detection

    private static let directiveTagStripRegex = try? NSRegularExpression(
        pattern: #"<(?:orbit-artifact|agent-embed)\b[^>]*?(?:/>|>[\s\S]*?</(?:orbit-artifact|agent-embed)>|>)"#,
        options: [.caseInsensitive]
    )

    fileprivate static func stripInlineDirectiveTags(from text: String) -> String {
        guard containsInlineDirectiveOpenTag(text), let regex = directiveTagStripRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
    }

    fileprivate static func sanitizeDirectiveSpans(_ spans: [FfiInlineSpan]) -> [FfiInlineSpan] {
        guard spans.contains(where: { !$0.inlineCode && containsInlineDirectiveOpenTag($0.text) }) else {
            return spans
        }
        var out: [FfiInlineSpan] = []
        out.reserveCapacity(spans.count)
        for span in spans {
            if span.inlineCode || !containsInlineDirectiveOpenTag(span.text) {
                out.append(span)
                continue
            }
            let stripped = stripInlineDirectiveTags(from: span.text)
            if !stripped.isEmpty {
                var updated = span
                updated.text = stripped
                out.append(updated)
            }
        }
        return out
    }

    fileprivate static func extractStandaloneDisplayMath(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$"), trimmed.count > 4 else {
            return nil
        }
        let inner = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty, !inner.contains("$$") else { return nil }
        return inner
    }

    fileprivate static func extractStandaloneDisplayMath(from spans: [FfiInlineSpan]) -> String? {
        guard !spans.isEmpty else { return nil }
        var hasDollar = false
        for span in spans {
            if span.inlineCode || span.linkUrl != nil || span.mathMl != nil {
                return nil
            }
            if !hasDollar && span.text.contains("$") {
                hasDollar = true
            }
        }
        guard hasDollar else { return nil }
        if spans.count == 1 {
            return extractStandaloneDisplayMath(from: spans[0].text)
        }
        let joined = spans.map(\.text).joined()
        return extractStandaloneDisplayMath(from: joined)
    }

    fileprivate struct InlineAudioVideoLink: Equatable {
        let url: String
        let label: String
        let modality: OrbitMacMediaModality
    }

    fileprivate static func extractInlineAudioVideoLinks(from spans: [FfiInlineSpan]) -> [InlineAudioVideoLink] {
        guard spans.contains(where: { $0.linkUrl != nil }) else { return [] }
        var found: [InlineAudioVideoLink] = []
        var seen = Set<String>()
        for span in spans {
            guard let rawUrl = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawUrl.isEmpty else { continue }
            let modality = OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: rawUrl)
            guard modality == .video || modality == .audio else { continue }
            guard seen.insert(rawUrl).inserted else { continue }
            let label = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
            found.append(InlineAudioVideoLink(url: rawUrl, label: label, modality: modality))
        }
        return found
    }

    fileprivate static func isParagraphOnlyMediaLink(_ spans: [FfiInlineSpan], matching url: String) -> Bool {
        for span in spans {
            if let link = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines), link == url {
                continue
            }
            if !span.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
        }
        return true
    }
}

// MARK: - Equatable Per-Block Row Wrapper (Short-Circuits Settled 0..<B-1 Blocks in O(1) at 32ms Cadence)

private struct OrbitMacMarkdownBlockRow: View, Equatable {
    let block: FfiRichBlock
    let topGap: CGFloat
    let baseFontSize: CGFloat
    let codeFontSize: CGFloat
    let bodyLineSpacing: CGFloat
    let listLineSpacing: CGFloat
    let compact: Bool
    let isBubble: Bool
    let highlightQuery: String
    let isStreamingTail: Bool
    let palette: OrbitPalette
    let subagentMatcher: OrbitSubagentNameMatcher?
    let subagentKeyTag: Int
    let router: OrbitMacStageActionRouter

    static func == (lhs: OrbitMacMarkdownBlockRow, rhs: OrbitMacMarkdownBlockRow) -> Bool {
        lhs.router === rhs.router
            && lhs.isStreamingTail == rhs.isStreamingTail
            && lhs.topGap == rhs.topGap
            && lhs.compact == rhs.compact
            && lhs.isBubble == rhs.isBubble
            && lhs.baseFontSize == rhs.baseFontSize
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.subagentKeyTag == rhs.subagentKeyTag
            && lhs.block == rhs.block
    }

    var body: some View {
        blockContent
            .padding(.top, topGap)
    }

    @ViewBuilder
    private var blockContent: some View {
        let proseInk = OrbitMacStageMarkdownView.proseInk(palette, isBubble: isBubble)

        switch block {
        case let .heading(level, spans):
            let scale: CGFloat = switch level {
            case 1: 1.33
            case 2: 1.14
            case 3: 1.03
            default: 1.0
            }
            let tracking: CGFloat = switch level {
            case 1: -0.3
            case 2: -0.2
            case 3: -0.1
            default: 0
            }
            let size = (baseFontSize * scale).rounded(.toNearestOrAwayFromZero)
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            OrbitMacRichInlineTextView(
                spans: cleaned,
                baseSize: size,
                baseWeight: .semibold,
                codeSize: codeFontSize,
                lineSpacing: 3.5,
                foregroundColor: palette.fgPrimary,
                palette: palette,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag,
                isStreamingTail: isStreamingTail
            )
            .equatable()
            .tracking(tracking)

        case let .paragraph(spans):
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            let mediaLinks = OrbitMacStageMarkdownView.extractInlineAudioVideoLinks(from: cleaned)
            if let singleMedia = mediaLinks.first,
               mediaLinks.count == 1,
               OrbitMacStageMarkdownView.isParagraphOnlyMediaLink(cleaned, matching: singleMedia.url) {
                OrbitMacInlineMediaPlayerView(
                    optionalStore: router.resolvedStore,
                    pathOrUrl: singleMedia.url,
                    alt: singleMedia.label,
                    modality: singleMedia.modality,
                    palette: palette,
                    onResolveURL: router.onResolveMediaURL,
                    onExpandOverride: { router.onOpenMedia(singleMedia.url, singleMedia.label, singleMedia.modality.rawValue) },
                    onCiteOverride: router.onCiteMediaTimestamp
                )
            } else if let standaloneLatex = OrbitMacStageMarkdownView.extractStandaloneDisplayMath(from: cleaned) {
                OrbitMacMathBlockView(
                    latex: standaloneLatex,
                    isDisplay: true,
                    fontSize: baseFontSize,
                    palette: palette,
                    isStreaming: isStreamingTail
                )
                .equatable()
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if !cleaned.isEmpty {
                        OrbitMacRichInlineTextView(
                            spans: cleaned,
                            baseSize: baseFontSize,
                            baseWeight: .regular,
                            codeSize: codeFontSize,
                            lineSpacing: bodyLineSpacing,
                            foregroundColor: proseInk,
                            palette: palette,
                            highlightQuery: highlightQuery,
                            subagentMatcher: subagentMatcher,
                            subagentKeyTag: subagentKeyTag,
                            isStreamingTail: isStreamingTail
                        )
                        .equatable()
                    }
                    ForEach(mediaLinks.indices, id: \.self) { idx in
                        let item = mediaLinks[idx]
                        OrbitMacInlineMediaPlayerView(
                            optionalStore: router.resolvedStore,
                            pathOrUrl: item.url,
                            alt: item.label,
                            modality: item.modality,
                            palette: palette,
                            onResolveURL: router.onResolveMediaURL,
                            onExpandOverride: { router.onOpenMedia(item.url, item.label, item.modality.rawValue) },
                            onCiteOverride: router.onCiteMediaTimestamp
                        )
                    }
                }
            }

        case let .listItem(ordered, index, checked, depth, spans):
            let indent = CGFloat(min(depth, 4)) * 18
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                listMarkerView(ordered: ordered, index: index, checked: checked, depth: depth)
                    .frame(minWidth: ordered ? 20 : 12, alignment: ordered ? .trailing : .center)
                OrbitMacRichInlineTextView(
                    spans: cleaned,
                    baseSize: baseFontSize,
                    baseWeight: .regular,
                    codeSize: codeFontSize,
                    lineSpacing: listLineSpacing,
                    foregroundColor: proseInk,
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag,
                    isStreamingTail: isStreamingTail
                )
                .equatable()
            }
            .padding(.leading, indent)

        case let .blockQuote(spans):
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            HStack(alignment: .top, spacing: 12) {
                Capsule(style: .continuous)
                    .fill(palette.borderStrong)
                    .frame(width: 2.5)
                    .padding(.vertical, 2)
                OrbitMacRichInlineTextView(
                    spans: cleaned,
                    baseSize: baseFontSize,
                    baseWeight: .regular,
                    codeSize: codeFontSize,
                    lineSpacing: listLineSpacing,
                    foregroundColor: palette.fgSecondary,
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag,
                    isStreamingTail: isStreamingTail
                )
                .equatable()
            }
            .padding(.leading, 2)
            .padding(.vertical, 2)

        case .horizontalRule:
            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.75)

        case let .codeBlock(language, rawCode, lines, diagramKind, contentHash):
            let effectiveLanguage = (diagramKind?.isEmpty == false ? diagramKind : nil) ?? language
            if OrbitMacDiagramLanguage.detect(language: effectiveLanguage, source: rawCode) != nil {
                OrbitMacDiagramBlockView(
                    optionalStore: router.resolvedStore,
                    language: effectiveLanguage,
                    source: rawCode,
                    palette: palette,
                    lines: lines,
                    contentHash: contentHash,
                    codeFontSize: codeFontSize,
                    highlightQuery: highlightQuery,
                    isStreaming: isStreamingTail,
                    onRenderDiagram: router.onRenderDiagram
                )
                .equatable()
            } else {
                OrbitMacStageCodeBlockView(
                    language: effectiveLanguage,
                    rawCode: rawCode,
                    lines: lines,
                    contentHash: contentHash,
                    codeFontSize: codeFontSize,
                    palette: palette,
                    highlightQuery: highlightQuery,
                    compact: compact,
                    isStreamingTail: isStreamingTail,
                    router: router
                )
                .equatable()
            }

        case let .table(alignments, headers, rows):
            OrbitMacStageTableView(
                alignments: alignments,
                headers: headers,
                rows: rows,
                fontSize: max(12, (baseFontSize - 1).rounded()),
                codeSize: max(11, codeFontSize.rounded()),
                palette: palette,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag
            )
            .equatable()

        case let .mathBlock(tex, mathMl, unicodeFallback, _):
            OrbitMacMathBlockView(
                latex: tex,
                isDisplay: true,
                fontSize: baseFontSize,
                palette: palette,
                mathMl: mathMl.isEmpty ? nil : mathMl,
                unicodeFallback: unicodeFallback,
                isStreaming: isStreamingTail
            )
            .equatable()

        case let .media(url, alt, mediaKind, _):
            let modality = OrbitMacMediaModality.classify(mediaKind: mediaKind, mimeType: "", pathOrUrl: url)
            if modality == .video || modality == .audio {
                OrbitMacInlineMediaPlayerView(
                    optionalStore: router.resolvedStore,
                    pathOrUrl: url,
                    alt: alt,
                    modality: modality,
                    palette: palette,
                    onResolveURL: router.onResolveMediaURL,
                    onExpandOverride: { router.onOpenMedia(url, alt, mediaKind) },
                    onCiteOverride: router.onCiteMediaTimestamp
                )
            } else {
                OrbitMacStageInlineMediaCard(
                    pathOrUrl: url,
                    alt: alt,
                    mediaKind: mediaKind,
                    palette: palette,
                    router: router
                )
            }
        }
    }

    @ViewBuilder
    private func listMarkerView(
        ordered: Bool,
        index: UInt32,
        checked: Bool?,
        depth: UInt8
    ) -> some View {
        if let checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: max(12, (baseFontSize - 2).rounded()), weight: .regular))
                .foregroundStyle(checked ? Color.accentColor : palette.fgMuted)
        } else if ordered {
            Text("\(index).")
                .font(.system(size: max(12, (baseFontSize - 1).rounded()), weight: .regular).monospacedDigit())
                .foregroundStyle(palette.fgMuted)
        } else {
            let bullets = ["•", "◦", "▪"]
            Text(bullets[Int(depth) % bullets.count])
                .font(.system(size: baseFontSize, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
        }
    }
}
