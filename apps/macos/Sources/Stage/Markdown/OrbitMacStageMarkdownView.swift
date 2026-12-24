import AppKit
import Observation
import OrbitAppleDesign
import SwiftUI
import os

// MARK: - Native macOS Rich Markdown Renderer (Prose, Diagrams, Math, Code, Tables, Artifacts, Media)

struct OrbitMacStageMarkdownView: View, Equatable {
    static let pendingStreamingLinkURL = "orbit-pending://link"
    static let standardMaxBlocksPerProseRun = 24
    static let standardMaxCharsPerProseRun = 6_000
    static let virtualizedMaxBlocksPerProseRun = 10
    static let virtualizedMaxCharsPerProseRun = 2_400

    static func proseRunLimits(virtualized: Bool) -> (maxBlocks: Int, maxChars: Int) {
        virtualized
            ? (virtualizedMaxBlocksPerProseRun, virtualizedMaxCharsPerProseRun)
            : (standardMaxBlocksPerProseRun, standardMaxCharsPerProseRun)
    }

    /// Deterministic, collision-resistant FNV-1a content version shared across Stage, Trace,
    /// Prompt, and Inspector Markdown callers so `OrbitStageMarkdownCache.cachedSegments` and
    /// `OrbitMacStageMarkdownView.==` hit in O(1) without full array comparisons or rehashing.
    static func stableContentVersion(
        scopeKey: String,
        seq: UInt64,
        text: String,
        blockCount: Int
    ) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        @inline(__always)
        func mixByte(_ b: UInt8) {
            h ^= UInt64(b)
            h &*= 0x100000001b3
        }
        @inline(__always)
        func mixUInt64(_ v: UInt64) {
            var x = v
            for _ in 0..<8 {
                mixByte(UInt8(truncatingIfNeeded: x))
                x >>= 8
            }
        }
        for b in scopeKey.utf8 { mixByte(b) }
        mixByte(0xff)
        mixUInt64(seq)
        mixUInt64(UInt64(bitPattern: Int64(blockCount)))
        let utf8 = text.utf8
        mixUInt64(UInt64(bitPattern: Int64(utf8.count)))
        for b in utf8 { mixByte(b) }
        return h == 0 ? 1 : h
    }

    let blocks: [FfiRichBlock]
    let fallbackText: String
    let density: OrbitPlatformDensity
    var compact: Bool = false
    var isBubble: Bool = false
    var isMutedTrace: Bool = false
    var highlightQuery: String = ""
    var isStreaming: Bool = false
    /// Preserves the standalone tail-block segmentation across `isStreaming: true -> false`
    /// completion so finishing a streamed reply never destroys/re-merges the trailing `NSTextView`.
    var keepTrailingBlockStandalone: Bool = false
    /// Enables `LazyVStack` virtualization + bounded prose-run chunking + lightweight table cells
    /// for full-document Markdown previews (File Viewer, Artifacts) so 500+ block docs scroll at 120Hz.
    var virtualized: Bool = false
    /// Optional override for lightweight SwiftUI table cells independent of `LazyVStack`
    /// virtualization (used inside Stage where custom `Layout` requires eager `VStack` heights).
    var preferLightweightTables: Bool? = nil
    /// Optional monotonic revision token enabling O(1) `Equatable` short-circuiting and cached
    /// block segmentation without re-hashing or re-scanning large document buffers.
    var contentVersion: UInt64? = nil
    var liveSubagents: [OrbitOverviewSubagentItem] = []
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let router: OrbitMacStageActionRouter

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.orbitPalette) private var environmentPalette

    private static func subagentEntriesEqualForMarkdown(
        _ lhs: [FfiSessionSubagentEntry],
        _ rhs: [FfiSessionSubagentEntry],
        requiresLiveStatus: Bool
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if requiresLiveStatus {
            return lhs == rhs
        }
        for idx in lhs.indices {
            let a = lhs[idx]
            let b = rhs[idx]
            if a.id != b.id
                || a.role != b.role
                || a.childAgentId != b.childAgentId
                || a.providerSubagentId != b.providerSubagentId
                || a.hostId != b.hostId
                || a.parentHostId != b.parentHostId
                || a.parentAgentId != b.parentAgentId
                || a.depth != b.depth
                || a.avatarSlug != b.avatarSlug {
                return false
            }
        }
        return true
    }

    static func == (lhs: OrbitMacStageMarkdownView, rhs: OrbitMacStageMarkdownView) -> Bool {
        guard lhs.router === rhs.router
            && lhs.compact == rhs.compact
            && lhs.isBubble == rhs.isBubble
            && lhs.isMutedTrace == rhs.isMutedTrace
            && lhs.isStreaming == rhs.isStreaming
            && lhs.keepTrailingBlockStandalone == rhs.keepTrailingBlockStandalone
            && lhs.virtualized == rhs.virtualized
            && lhs.preferLightweightTables == rhs.preferLightweightTables
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.density == rhs.density else {
            return false
        }
        if let lv = lhs.contentVersion, let rv = rhs.contentVersion, lv == rv {
            if lhs.blocks.count != rhs.blocks.count {
                return false
            }
            if lhs.fallbackText.isEmpty && rhs.fallbackText.isEmpty {
                return Self.subagentEntriesEqualForMarkdown(
                    lhs.subagentEntries,
                    rhs.subagentEntries,
                    requiresLiveStatus: false
                )
            }
        } else {
            guard lhs.fallbackText == rhs.fallbackText
                && FfiRichBlock.fastArrayEquals(lhs.blocks, rhs.blocks) else {
                return false
            }
        }
        let needsLiveStatus = Self.containsInlineDirectiveOpenTag(lhs.fallbackText)
            || Self.containsInlineDirectiveOpenTag(rhs.fallbackText)
        if needsLiveStatus && lhs.liveSubagents != rhs.liveSubagents {
            return false
        }
        return Self.subagentEntriesEqualForMarkdown(
            lhs.subagentEntries,
            rhs.subagentEntries,
            requiresLiveStatus: needsLiveStatus
        )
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

    static func bodyLineSpacing(compact: Bool) -> CGFloat {
        compact ? 4.0 : 6.2
    }

    private var bodyLineSpacing: CGFloat {
        Self.bodyLineSpacing(compact: compact)
    }

    static func proseInk(_ palette: OrbitPalette, isBubble: Bool, isMutedTrace: Bool = false) -> Color {
        if isMutedTrace {
            return palette.fgSecondary
        }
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
            if compact { return 5.0 }
            if isBubble { return 7.5 }
            return depth > 0 ? 8.0 : 10.0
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
        if case .blockQuote = current { return compact ? 8.0 : 13.0 }
        if case .blockQuote = previous { return compact ? 8.0 : 13.0 }
        if case .paragraph = previous, case .listItem = current {
            return compact ? 5.0 : (isBubble ? 8.0 : 10.0)
        }
        if case .listItem = previous, case .paragraph = current {
            return compact ? 6.0 : (isBubble ? 9.0 : 11.0)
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

    static func containsInlineDirectiveOpenTag(_ text: String) -> Bool {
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

    private func resolvedSegments() -> [OrbitStageMarkdownSegment] {
        let limits = Self.proseRunLimits(virtualized: virtualized)
        let isolateTailBlock = isStreaming || keepTrailingBlockStandalone
        if let contentVersion {
            let key = "seg|\(contentVersion)|\(blocks.count)|\(compact ? 1 : 0)|\(isBubble ? 1 : 0)|\(isolateTailBlock ? 1 : 0)|\(virtualized ? 1 : 0)"
            return OrbitStageMarkdownCache.cachedSegments(cacheKey: key) {
                OrbitStageMarkdownSegmenter.segmentBlocks(
                    blocks,
                    compact: compact,
                    isBubble: isBubble,
                    isStreaming: isolateTailBlock,
                    maxBlocksPerProseRun: limits.maxBlocks,
                    maxCharsPerProseRun: limits.maxChars
                )
            }
        }
        return OrbitStageMarkdownSegmenter.segmentBlocks(
            blocks,
            compact: compact,
            isBubble: isBubble,
            isStreaming: isolateTailBlock,
            maxBlocksPerProseRun: limits.maxBlocks,
            maxCharsPerProseRun: limits.maxChars
        )
    }

    @ViewBuilder
    private func segmentsContent(
        segments: [OrbitStageMarkdownSegment],
        lastBlockIndex: Int,
        palette: OrbitPalette,
        subagentLookup: (matcher: OrbitSubagentNameMatcher?, tag: Int)
    ) -> some View {
        ForEach(segments, id: \.id) { segment in
            switch segment {
            case let .proseRun(runBlocks, _, topGap):
                OrbitMacRichProseBlockView(
                    blocks: runBlocks,
                    topGap: topGap,
                    baseFontSize: baseFontSize,
                    codeFontSize: codeFontSize,
                    bodyLineSpacing: bodyLineSpacing,
                    compact: compact,
                    isBubble: isBubble,
                    isMutedTrace: isMutedTrace,
                    highlightQuery: highlightQuery,
                    palette: palette,
                    subagentMatcher: subagentLookup.matcher,
                    subagentKeyTag: subagentLookup.tag,
                    fillsColumnWidth: virtualized,
                    router: router
                )
                .equatable()

            case let .standalone(block, idx, topGap):
                let isLiveTailSlot = (isStreaming || keepTrailingBlockStandalone) && idx == lastBlockIndex
                if isLiveTailSlot {
                    OrbitMacPacedStreamingBlockRow(
                        block: block,
                        blockIndex: idx,
                        topGap: topGap,
                        baseFontSize: baseFontSize,
                        codeFontSize: codeFontSize,
                        bodyLineSpacing: bodyLineSpacing,
                        compact: compact,
                        isBubble: isBubble,
                        isMutedTrace: isMutedTrace,
                        highlightQuery: highlightQuery,
                        isStreamingTail: isStreaming && idx == lastBlockIndex,
                        preferLightweightTables: preferLightweightTables ?? virtualized,
                        palette: palette,
                        subagentMatcher: subagentLookup.matcher,
                        subagentKeyTag: subagentLookup.tag,
                        router: router
                    )
                } else {
                    OrbitMacMarkdownBlockRow(
                        block: block,
                        topGap: topGap,
                        baseFontSize: baseFontSize,
                        codeFontSize: codeFontSize,
                        bodyLineSpacing: bodyLineSpacing,
                        compact: compact,
                        isBubble: isBubble,
                        isMutedTrace: isMutedTrace,
                        highlightQuery: highlightQuery,
                        isStreamingTail: false,
                        preferLightweightTables: preferLightweightTables ?? virtualized,
                        palette: palette,
                        subagentMatcher: subagentLookup.matcher,
                        subagentKeyTag: subagentLookup.tag,
                        router: router
                    )
                    .equatable()
                }
            }
        }
    }

    var body: some View {
        let palette = activePalette
        let subagentLookup = activeSubagentMatcher
        let directives = extractedInlineDirectives

        Group {
            if virtualized {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if blocks.isEmpty {
                        fallbackProseView(palette: palette)
                    } else {
                        let segments = resolvedSegments()
                        segmentsContent(
                            segments: segments,
                            lastBlockIndex: blocks.count - 1,
                            palette: palette,
                            subagentLookup: subagentLookup
                        )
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
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if blocks.isEmpty {
                        fallbackProseView(palette: palette)
                    } else {
                        let segments = resolvedSegments()
                        segmentsContent(
                            segments: segments,
                            lastBlockIndex: blocks.count - 1,
                            palette: palette,
                            subagentLookup: subagentLookup
                        )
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
            let matched = OrbitMacStageOverviewLogic.resolveSubagentMatch(
                childAgentId: subagentTarget.agentId,
                callId: subagentTarget.agentId,
                roleOrTitle: subagentTarget.title,
                liveSubagents: liveSubagents,
                subagentEntries: subagentEntries
            )
            let entryAvatarStatus: OrbitSubagentAvatarStatus = matched?.status ?? .completed
            let entrySeed = matched?.seed ?? subagentTarget.agentId
            let resolvedAsset = matched?.asset
            Button {
                router.onOpenSubagent(matched?.openTargetId ?? subagentTarget.agentId, subagentTarget.title)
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
                let ink = NSColor(Self.proseInk(palette, isBubble: isBubble, isMutedTrace: isMutedTrace))
                let nsAttr = Self.buildPlainProseNSAttributedString(
                    stripped,
                    fontSize: baseFontSize,
                    lineSpacing: bodyLineSpacing,
                    inkColor: ink,
                    highlightQuery: highlightQuery
                )
                let sig: Int = {
                    var h = Hasher()
                    h.combine(stripped)
                    h.combine(baseFontSize)
                    h.combine(bodyLineSpacing)
                    h.combine(palette.isDark)
                    h.combine(isBubble)
                    h.combine(isMutedTrace)
                    h.combine(highlightQuery)
                    return h.finalize()
                }()
                OrbitMacInteractiveInlineTextView(
                    attributed: nsAttr,
                    signature: sig,
                    isDark: palette.isDark,
                    textAlignment: .leading,
                    minLineHeight: ceil(baseFontSize + 2),
                    selectionRole: .prose,
                    onOpenURL: { url in
                        handleOpenURL(url)
                    }
                )
            }
        }
    }

    static func buildPlainProseNSAttributedString(
        _ text: String,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        inkColor: NSColor,
        highlightQuery: String
    ) -> NSAttributedString {
        OrbitStageMarkdownCache.plainProseNSAttributedString(
            text: text,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            inkColor: inkColor,
            highlightQuery: highlightQuery
        ) {
            let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
            let metrics = OrbitTextLineMetrics.resolve(for: font, desiredLineSpacing: lineSpacing)
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 0
            para.minimumLineHeight = metrics.minimumLineHeight
            para.lineBreakMode = .byWordWrapping
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: inkColor,
                .paragraphStyle: para,
            ]
            if metrics.baselineOffset > 0.01 {
                attrs[.baselineOffset] = metrics.baselineOffset
            }
            let mutable = NSMutableAttributedString(string: text, attributes: attrs)
            let needle = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty, mutable.length > 0 {
                let fullStr = mutable.string as NSString
                var searchRange = NSRange(location: 0, length: fullStr.length)
                while searchRange.length > 0 {
                    let found = fullStr.range(
                        of: needle,
                        options: [.caseInsensitive, .diacriticInsensitive],
                        range: searchRange
                    )
                    guard found.location != NSNotFound else { break }
                    mutable.addAttributes(
                        [
                            .backgroundColor: NSColor.findHighlightColor.withAlphaComponent(0.68),
                            .foregroundColor: NSColor.black,
                        ],
                        range: found
                    )
                    let nextLoc = found.location + found.length
                    searchRange = NSRange(location: nextLoc, length: max(0, fullStr.length - nextLoc))
                }
            }
            return mutable.copy() as? NSAttributedString ?? mutable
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

    static func sanitizeDirectiveSpans(_ spans: [FfiInlineSpan]) -> [FfiInlineSpan] {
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

    static func extractStandaloneDisplayMath(from spans: [FfiInlineSpan]) -> String? {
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

    struct InlineAudioVideoLink: Equatable {
        let url: String
        let label: String
        let modality: OrbitMacMediaModality
    }

    static func extractInlineAudioVideoLinks(from spans: [FfiInlineSpan]) -> [InlineAudioVideoLink] {
        guard spans.contains(where: { $0.linkUrl != nil }) else { return [] }
        var found: [InlineAudioVideoLink] = []
        var seen = Set<String>()
        for span in spans {
            guard let rawUrl = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawUrl.isEmpty,
                  rawUrl != Self.pendingStreamingLinkURL else { continue }
            let modality = OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: rawUrl)
            guard modality == .video || modality == .audio else { continue }
            guard seen.insert(rawUrl).inserted else { continue }
            let label = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
            found.append(InlineAudioVideoLink(url: rawUrl, label: label, modality: modality))
        }
        return found
    }

    static func isParagraphOnlyMediaLink(_ spans: [FfiInlineSpan], matching url: String) -> Bool {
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
