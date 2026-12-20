import Foundation
import Observation

// MARK: - Isolated Observable Autocomplete State (`/` Slash, 10-Kind `@` Mentions, Async Symbols & Managed Skills)

typealias OrbitComposerAutocompleteState = OrbitMacComposerAutocompleteState

/// Isolated observable box for Composer autocomplete strip state so arrow-key selection updates
/// (`↑`/`↓`) invalidate ONLY `OrbitMacComposerAutocompleteStrip` and never re-render the
/// entire `OrbitMacComposerBarView` or bridge `NSTextView`.
@MainActor
@Observable
final class OrbitMacComposerAutocompleteState {
    var activeToken: OrbitComposerActiveToken? = nil
    var items: [OrbitComposerCompletionItem] = []
    var selectedIndex: Int = 0
    var isSearchingSymbols: Bool = false
    var showEmptySymbolState: Bool = false
    var managedSkills: [FfiManagedSkillRecord] = []

    @ObservationIgnored var dismissedToken: OrbitComposerActiveToken? = nil
    @ObservationIgnored var cachedWorkspaceFileIndex: OrbitComposerIndexedWorkspaceFiles = .empty
    @ObservationIgnored var cachedWorkspaceFilesVersion: UInt64 = .max
    @ObservationIgnored var cachedSlashIndex: [OrbitComposerIndexedItem] = []
    @ObservationIgnored var cachedSlashCommandsVersion: UInt64 = .max
    @ObservationIgnored var cachedSlashSkillsSignature: Int? = nil
    @ObservationIgnored var cachedSlashIsDraft: Bool? = nil
    @ObservationIgnored var cachedAgentIndex: [OrbitComposerIndexedItem] = []
    @ObservationIgnored var cachedAgentSidebarVersion: UInt64 = .max
    @ObservationIgnored var loadedManagedSkillsScopeKey: String? = nil
    @ObservationIgnored private var inFlightManagedSkillsScopeKey: String? = nil
    @ObservationIgnored private var emptyManagedSkillsLoadedUptime: TimeInterval = 0
    @ObservationIgnored private var managedSkillsTask: Task<Void, Never>? = nil
    @ObservationIgnored private var rustRankTask: Task<Void, Never>? = nil
    @ObservationIgnored private var symbolSearchTask: Task<Void, Never>? = nil
    @ObservationIgnored private var asyncMentionGeneration: UInt64 = 0
    @ObservationIgnored private var latestBaseAtItems: [OrbitComposerCompletionItem] = []
    @ObservationIgnored private var latestSymbolItems: [OrbitComposerCompletionItem] = []
    @ObservationIgnored private var activeSymbolQuerySignature: String? = nil

    var isVisible: Bool {
        guard activeToken != nil else { return false }
        return !items.isEmpty || isSearchingSymbols || showEmptySymbolState
    }

    var clampedSelectedIndex: Int {
        items.isEmpty ? 0 : min(max(0, selectedIndex), items.count - 1)
    }

    /// Computes a deterministic structural digest across `(scopeKey, skills)` so toggling skill
    /// enablement or replacing skills of identical `.count` always invalidates `cachedSlashIndex`.
    static func computeManagedSkillsSignature(
        scopeKey: String,
        skills: [FfiManagedSkillRecord]
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(scopeKey)
        hasher.combine(skills.count)
        for skill in skills {
            hasher.combine(skill.slug)
            hasher.combine(skill.name)
            hasher.combine(skill.enabled)
            hasher.combine(skill.isCommand)
            hasher.combine(skill.path)
            hasher.combine(skill.description)
            hasher.combine(skill.argumentHint)
            hasher.combine(skill.triggers)
        }
        return hasher.finalize()
    }

    func setActiveToken(_ nextToken: OrbitComposerActiveToken?) {
        if activeToken != nextToken {
            activeToken = nextToken
        }
        if nextToken == nil {
            cancelAsyncTasks()
            activeSymbolQuerySignature = nil
            latestSymbolItems = []
            if !items.isEmpty { items = [] }
            if selectedIndex != 0 { selectedIndex = 0 }
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }
        }
    }

    func recomputeItems(
        for token: OrbitComposerActiveToken?,
        slashCommands: [FfiSlashCommand],
        slashCommandsVersion: UInt64,
        workspaceFiles: [String],
        workspaceFilesVersion: UInt64,
        sidebarSnapshotVersion: UInt64,
        agentHandlesProvider: () -> [(handle: String, title: String, hostName: String)],
        isDraftSession: Bool = false,
        richContext: OrbitComposerRichMentionContext? = nil
    ) {
        guard let token else {
            cancelAsyncTasks()
            activeSymbolQuerySignature = nil
            latestSymbolItems = []
            if !items.isEmpty { items = [] }
            if selectedIndex != 0 { selectedIndex = 0 }
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }
            return
        }
        if let dismissedToken,
           dismissedToken.trigger == token.trigger,
           dismissedToken.replaceRange == token.replaceRange {
            cancelAsyncTasks()
            if !items.isEmpty { items = [] }
            if selectedIndex != 0 { selectedIndex = 0 }
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }
            return
        }

        switch token.trigger {
        case .slash:
            cancelAsyncTasks()
            activeSymbolQuerySignature = nil
            latestSymbolItems = []
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }

            let activeSkills = richContext?.managedSkills ?? managedSkills
            let skillsSignature = Self.computeManagedSkillsSignature(
                scopeKey: loadedManagedSkillsScopeKey ?? "",
                skills: activeSkills
            )
            if cachedSlashCommandsVersion != slashCommandsVersion
                || cachedSlashSkillsSignature != skillsSignature
                || cachedSlashIsDraft != isDraftSession {
                cachedSlashCommandsVersion = slashCommandsVersion
                cachedSlashSkillsSignature = skillsSignature
                cachedSlashIsDraft = isDraftSession
                cachedSlashIndex = OrbitComposerCompletionRanker.buildSlashCommandIndex(
                    slashCommands,
                    managedSkills: activeSkills,
                    isDraftSession: isDraftSession
                )
            }

            let slashLimit = token.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 64 : 16
            let ranked = OrbitComposerCompletionRanker.rankSlashEntries(
                cachedSlashIndex,
                query: token.query,
                limit: slashLimit
            )
            if items != ranked {
                items = ranked
            }
            if selectedIndex != 0 {
                selectedIndex = 0
            }

        case .at:
            if cachedWorkspaceFilesVersion != workspaceFilesVersion {
                cachedWorkspaceFilesVersion = workspaceFilesVersion
                cachedWorkspaceFileIndex = OrbitComposerCompletionRanker.buildWorkspaceFileIndex(workspaceFiles)
            }
            if cachedAgentSidebarVersion != sidebarSnapshotVersion {
                cachedAgentSidebarVersion = sidebarSnapshotVersion
                cachedAgentIndex = OrbitComposerCompletionRanker.buildAgentHandleIndex(agentHandlesProvider())
            }

            let parsedSym = OrbitSymbolMentionsLogic.parseSymbolMentionQuery(token.query)
            let nextSymSignature = "\(parsedSym.symbolOnly)::\(parsedSym.query)"
            if activeSymbolQuerySignature != nextSymSignature {
                activeSymbolQuerySignature = nextSymSignature
                latestSymbolItems = []
                if parsedSym.symbolOnly {
                    // Mark symbol search in-flight up front so `"No matching files or symbols"`
                    // never flashes prematurely before `scheduleAsyncAtEnrichment` starts!
                    isSearchingSymbols = true
                    showEmptySymbolState = false
                }
            }
            if parsedSym.symbolOnly {
                latestBaseAtItems = []
                if items != latestSymbolItems {
                    items = latestSymbolItems
                }
                showEmptySymbolState = latestSymbolItems.isEmpty && !isSearchingSymbols
                if selectedIndex != 0 { selectedIndex = 0 }
                return
            }

            showEmptySymbolState = false
            let extraEntries = richContext.map {
                OrbitComposerCompletionRanker.buildRichMentionContextIndex(
                    $0,
                    folderEntries: cachedWorkspaceFileIndex.folderEntries
                )
            } ?? []
            let ranked = OrbitComposerCompletionRanker.rankIndexed(
                trigger: .at,
                query: token.query,
                slashEntries: [],
                agentEntries: cachedAgentIndex,
                fileEntries: cachedWorkspaceFileIndex.entries,
                extraAtEntries: extraEntries,
                limit: 16
            )
            latestBaseAtItems = ranked
            if items != ranked {
                items = ranked
            }
            if selectedIndex != 0 {
                selectedIndex = 0
            }
        }
    }

    /// Lazily hydrates live managed skills/custom commands off `@MainActor` via `OrbitCoreExecutor`.
    /// Caches `loadedManagedSkillsScopeKey` strictly AFTER a non-cancelled successful FFI response,
    /// and permits automatic retries when empty or offline at boot.
    func ensureManagedSkillsLoaded(store: OrbitMacAppStore) {
        guard let hostId = store.activeComposerHostId,
              !hostId.isEmpty,
              let core = store.session?.core else {
            return
        }
        let cwd = store.activeCwd
        let scopeKey = "\(hostId)::\(cwd)"
        let isHostOnline: Bool = store.fleet.hosts
            .first(where: { $0.hostId == hostId })
            .map { $0.connectionState == .onlineDirect || $0.connectionState == .onlineRelay }
            ?? false

        if loadedManagedSkillsScopeKey == scopeKey {
            if !managedSkills.isEmpty {
                return
            }
            if isHostOnline,
               emptyManagedSkillsLoadedUptime > 0,
               (ProcessInfo.processInfo.systemUptime - emptyManagedSkillsLoadedUptime) < 5.0 {
                return
            }
        }
        guard inFlightManagedSkillsScopeKey != scopeKey else { return }

        managedSkillsTask?.cancel()
        inFlightManagedSkillsScopeKey = scopeKey
        managedSkillsTask = Task { @MainActor [weak self, weak store] in
            let fetchedOpt: [FfiManagedSkillRecord]?? = await OrbitCoreExecutor.shared.runCancellable(lane: .utility) {
                try? core.listManagedSkills(hostId: hostId, cwd: cwd.isEmpty ? nil : cwd)
            }
            guard let self else { return }
            if self.inFlightManagedSkillsScopeKey == scopeKey {
                self.inFlightManagedSkillsScopeKey = nil
            }
            guard !Task.isCancelled,
                  let store,
                  let fetched = fetchedOpt ?? nil else {
                return
            }
            let currentScopeKey = "\(store.activeComposerHostId ?? "")::\(store.activeCwd)"
            guard currentScopeKey == scopeKey else { return }

            let onlineNow: Bool = store.fleet.hosts
                .first(where: { $0.hostId == hostId })
                .map { $0.connectionState == .onlineDirect || $0.connectionState == .onlineRelay }
                ?? false

            let scopeChanged = self.loadedManagedSkillsScopeKey != scopeKey
            if !fetched.isEmpty {
                self.loadedManagedSkillsScopeKey = scopeKey
                self.emptyManagedSkillsLoadedUptime = 0
            } else if onlineNow {
                self.loadedManagedSkillsScopeKey = scopeKey
                self.emptyManagedSkillsLoadedUptime = ProcessInfo.processInfo.systemUptime
            } else {
                self.loadedManagedSkillsScopeKey = nil
            }

            if self.managedSkills != fetched || scopeChanged {
                self.managedSkills = fetched
                self.cachedSlashSkillsSignature = nil
                if let token = self.activeToken {
                    self.recomputeItems(
                        for: token,
                        slashCommands: store.slashCommands,
                        slashCommandsVersion: store.slashCommandsVersion,
                        workspaceFiles: store.activeWorkspaceFiles,
                        workspaceFilesVersion: store.workspaceFilesVersion,
                        sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
                        agentHandlesProvider: { store.autocompleteAgentHandles },
                        isDraftSession: store.isDraftNewSession,
                        richContext: Self.buildStoreRichContext(store: store, managedSkills: fetched)
                    )
                }
            }
        }
    }

    /// Runs off-MainActor Rust `rankMentionCandidatesWithWorkspace` (35ms debounce) AND
    /// `desktop.searchWorkspaceSymbolsJson` (120ms debounce) for rich 10-kind `@` mentions & symbols.
    func scheduleAsyncAtEnrichment(for token: OrbitComposerActiveToken, store: OrbitMacAppStore) {
        guard token.trigger == .at else { return }
        let parsedSym = OrbitSymbolMentionsLogic.parseSymbolMentionQuery(token.query)

        guard let hostId = store.activeComposerHostId,
              !hostId.isEmpty,
              let session = store.session else {
            if parsedSym.symbolOnly {
                latestSymbolItems = []
                if !items.isEmpty { items = [] }
                if isSearchingSymbols { isSearchingSymbols = false }
                showEmptySymbolState = true
            }
            return
        }

        asyncMentionGeneration &+= 1
        let gen = asyncMentionGeneration
        rustRankTask?.cancel()
        symbolSearchTask?.cancel()

        let cwd = store.activeCwd
        let workspaceId = store.activeAgent?.workspaceId
            ?? store.composerParity.draftWorkspaceId
            ?? store.activeWorkspaceId
        let activeAgentId = store.activeAgent?.agentId
        let rawQuery = token.query
        let richCtx = Self.buildStoreRichContext(store: store, managedSkills: managedSkills)

        // 1. Debounced 35ms Rust `rankMentionCandidatesWithWorkspace`
        if !parsedSym.symbolOnly {
            let core = session.core
            rustRankTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 35_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.asyncMentionGeneration == gen else { return }
                guard let rustCandidates = await OrbitCoreExecutor.shared.runCancellable(lane: .userInitiated, {
                    core.rankMentionCandidatesWithWorkspace(
                        hostId: hostId,
                        cwd: cwd,
                        query: rawQuery,
                        limit: 16,
                        workspaceId: workspaceId,
                        activeAgentId: activeAgentId
                    )
                }) else {
                    return
                }
                guard !Task.isCancelled, self.asyncMentionGeneration == gen else { return }
                let converted = rustCandidates.map { candidate in
                    OrbitComposerCompletionRanker.enrichCompletionItem(
                        OrbitComposerCompletionRanker.completionItem(from: candidate),
                        with: richCtx
                    )
                }
                let extraLocal = OrbitComposerCompletionRanker.rankRichExtrasOnly(
                    query: rawQuery,
                    context: richCtx,
                    excludingKeys: Set(converted.map(\.insertionText)),
                    limit: 6
                )
                let mergedBase = OrbitComposerCompletionRanker.dedupePreservingOrder(
                    converted + extraLocal + self.latestBaseAtItems,
                    limit: 16
                )
                self.latestBaseAtItems = mergedBase
                self.applyMergedAtItems(symbolOnly: false)
            }
        }

        // 2. Debounced 120ms Rust `searchWorkspaceSymbolsJson` for `@sym:` / `@#` or unified >=2 char queries.
        let shouldQuerySymbols = parsedSym.symbolOnly || parsedSym.query.count >= 2
        if shouldQuerySymbols {
            let desktop = session.desktop
            let symSig = "\(hostId)::\(cwd)::\(parsedSym.symbolOnly)::\(parsedSym.query)"
            if activeSymbolQuerySignature != symSig {
                activeSymbolQuerySignature = symSig
                latestSymbolItems = []
            }
            if parsedSym.symbolOnly {
                latestBaseAtItems = []
                if !items.isEmpty { items = [] }
            }
            isSearchingSymbols = true
            showEmptySymbolState = false
            symbolSearchTask = Task { @MainActor [weak self, weak store] in
                do {
                    try await Task.sleep(nanoseconds: 120_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.asyncMentionGeneration == gen else { return }
                let reqPayload: [String: Any] = [
                    "host_id": hostId,
                    "cwd": cwd,
                    "query": parsedSym.query,
                    "limit": 24,
                ]
                let reqJson: String
                do {
                    let reqData = try JSONSerialization.data(withJSONObject: reqPayload)
                    guard let encoded = String(data: reqData, encoding: .utf8) else {
                        self.isSearchingSymbols = false
                        if parsedSym.symbolOnly { self.showEmptySymbolState = self.latestSymbolItems.isEmpty }
                        return
                    }
                    reqJson = encoded
                } catch {
                    self.isSearchingSymbols = false
                    if parsedSym.symbolOnly { self.showEmptySymbolState = self.latestSymbolItems.isEmpty }
                    return
                }
                let decodedOpt: OrbitWorkspaceSymbolSearchResponse?? = await OrbitCoreExecutor.shared.runCancellable(
                    lane: .userInitiated
                ) {
                    do {
                        let json = try desktop.searchWorkspaceSymbolsJson(reqJson: reqJson)
                        guard let data = json.data(using: .utf8) else { return nil }
                        return try JSONDecoder().decode(OrbitWorkspaceSymbolSearchResponse.self, from: data)
                    } catch {
                        return nil
                    }
                }
                guard !Task.isCancelled, self.asyncMentionGeneration == gen else { return }
                guard let decoded = decodedOpt else {
                    self.isSearchingSymbols = false
                    return
                }
                self.isSearchingSymbols = false

                let liveInlineMentions = store.map {
                    OrbitComposerInlineMentionRecord.decodeTargets(from: $0.composer.inlineMentionsJson)
                } ?? richCtx.existingInlineMentions
                let liveDraftText = store?.composer.text ?? richCtx.currentDraftText

                let entries = decoded?.symbols ?? []
                let symbolItems = entries.map { entry in
                    OrbitComposerCompletionRanker.completionItem(
                        fromSymbol: entry,
                        existingInlineMentions: liveInlineMentions,
                        currentDraftText: liveDraftText
                    )
                }
                self.latestSymbolItems = symbolItems
                self.applyMergedAtItems(symbolOnly: parsedSym.symbolOnly)
                if parsedSym.symbolOnly && symbolItems.isEmpty {
                    self.showEmptySymbolState = true
                }
            }
        } else {
            activeSymbolQuerySignature = nil
            latestSymbolItems = []
            if isSearchingSymbols { isSearchingSymbols = false }
            if showEmptySymbolState { showEmptySymbolState = false }
        }
    }

    static func buildStoreRichContext(
        store: OrbitMacAppStore,
        managedSkills: [FfiManagedSkillRecord]
    ) -> OrbitComposerRichMentionContext {
        let hostId = store.activeComposerHostId
        let hostDetail = hostId.flatMap { store.fleet.hostDetailsById[$0] }
        let subagents: [FfiProviderSubagentDescriptor] = {
            guard let detail = hostDetail else { return [] }
            if let agentId = store.activeAgent?.agentId,
               let scoped = detail.providerSubagents[agentId] {
                return scoped
            }
            return Array(detail.providerSubagents.values.joined().prefix(12))
        }()
        let artifacts = !store.activeArtifacts.isEmpty
            ? store.activeArtifacts
            : (hostDetail?.artifacts ?? [])
        let terminals = hostDetail?.terminals ?? []
        let activeTerminalId = hostId.flatMap { store.ui.activeTerminalIdByHost[$0] }
            ?? hostDetail?.activeTerminalId
        let activeTerminalSlot = hostDetail?.activeTerminalSlot ?? 0

        let existingInlineMentions = OrbitComposerInlineMentionRecord.decodeTargets(
            from: store.composer.inlineMentionsJson
        )

        return OrbitComposerRichMentionContext(
            subagents: subagents,
            artifacts: artifacts,
            activeBranch: store.activeBranch,
            gitReview: store.activeGitReview,
            terminals: terminals,
            activeTerminalId: activeTerminalId,
            activeTerminalSlot: activeTerminalSlot,
            managedSkills: managedSkills,
            existingInlineMentions: existingInlineMentions,
            currentDraftText: store.composer.text
        )
    }

    private func applyMergedAtItems(symbolOnly: Bool) {
        let baseCandidates = latestBaseAtItems.enumerated().map { idx, item in
            OrbitMentionCandidateItem(
                key: item.id,
                kind: item.kind.rawValue,
                tokenLabel: item.insertionText,
                title: item.title,
                subtitle: item.subtitle,
                filePath: item.filePath ?? "",
                score: 1000 - idx
            )
        }
        let symCandidates = latestSymbolItems.enumerated().map { idx, item in
            OrbitMentionCandidateItem(
                key: item.id,
                kind: "code_symbol",
                tokenLabel: item.insertionText,
                title: item.title,
                subtitle: item.subtitle,
                filePath: item.filePath ?? "",
                score: 900 - idx
            )
        }
        let mergedOrder = OrbitSymbolMentionsLogic.mergeMentionCandidates(
            baseCandidates: baseCandidates,
            symbolCandidates: symCandidates,
            symbolOnly: symbolOnly,
            maxTotal: 16
        )
        var lookup: [String: OrbitComposerCompletionItem] = [:]
        lookup.reserveCapacity(latestBaseAtItems.count + latestSymbolItems.count)
        for item in latestBaseAtItems { lookup[item.id] = item }
        for item in latestSymbolItems { lookup[item.id] = item }

        let resolved = mergedOrder.compactMap { lookup[$0.key] }
        if items != resolved {
            items = resolved
            if selectedIndex >= resolved.count {
                selectedIndex = 0
            }
        }
    }

    func moveSelection(delta: Int) {
        guard !items.isEmpty else { return }
        let count = items.count
        let next = (clampedSelectedIndex + delta % count + count) % count
        if selectedIndex != next {
            selectedIndex = next
        }
    }

    func dismissCurrent() {
        cancelAsyncTasks()
        if let token = activeToken {
            dismissedToken = token
        }
        if !items.isEmpty {
            items = []
        }
        if selectedIndex != 0 {
            selectedIndex = 0
        }
        if isSearchingSymbols { isSearchingSymbols = false }
        if showEmptySymbolState { showEmptySymbolState = false }
    }

    func clearDismissal() {
        dismissedToken = nil
    }

    func reset() {
        cancelAsyncTasks()
        dismissedToken = nil
        activeSymbolQuerySignature = nil
        latestBaseAtItems = []
        latestSymbolItems = []
        if activeToken != nil { activeToken = nil }
        if !items.isEmpty { items = [] }
        if selectedIndex != 0 { selectedIndex = 0 }
        if isSearchingSymbols { isSearchingSymbols = false }
        if showEmptySymbolState { showEmptySymbolState = false }
    }

    private func cancelAsyncTasks() {
        asyncMentionGeneration &+= 1
        rustRankTask?.cancel()
        rustRankTask = nil
        symbolSearchTask?.cancel()
        symbolSearchTask = nil
    }
}
