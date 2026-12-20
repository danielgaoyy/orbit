import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Stage Find (`⌘F`) Overlay & Floating Bar (Strictly Monotonic Chronological Order)

struct OrbitStageCombinedFindMatch: Equatable, Identifiable {
    let id: String
    let turnKey: String?
    let seq: UInt64
    let occurrenceInTurn: Int
    let isLoaded: Bool
    let snippet: String
}

struct OrbitMacStageFindOverlay: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var controller: OrbitMacStageConversationController
    let stageStore: OrbitStageStore?
    let scope: OrbitSessionScopeKey?

    @State private var loadedMatches: [OrbitStageCombinedFindMatch] = []
    @State private var unloadedMatches: [OrbitStageCombinedFindMatch] = []
    @State private var isSearchingRemote: Bool = false
    @State private var isPaginatingToMatch: Bool = false
    @State private var queryDebounceTask: Task<Void, Never>?
    @State private var streamingRecomputeTask: Task<Void, Never>?
    @State private var remoteSearchTask: Task<Void, Never>?
    @State private var paginateJumpTask: Task<Void, Never>?

    /// Strictly monotonic chronological order: `unloadedMatches` ascending by `seq`, followed by
    /// `loadedMatches` ascending by `seq` + `occurrenceInTurn`. Stepping Next (`+1`) / Prev (`-1`)
    /// stays 100% invariant across pagination!
    private var combinedMatches: [OrbitStageCombinedFindMatch] {
        unloadedMatches + loadedMatches
    }

    var body: some View {
        if controller.isFindOpen {
            HStack {
                Spacer()
                OrbitMacStageFindBar(
                    query: $controller.findQuery,
                    focusNonce: controller.findFocusNonce,
                    activeIndex: controller.activeFindMatchIndex,
                    totalMatches: combinedMatches.count,
                    unloadedCount: unloadedMatches.count,
                    isSearchingRemote: isSearchingRemote,
                    isPaginatingToMatch: isPaginatingToMatch,
                    onStep: { delta in
                        stepFindMatch(delta: delta)
                    },
                    onClose: {
                        resetFindState()
                        controller.closeFindBar()
                    }
                )
            }
            .padding(.top, 10)
            .padding(.trailing, 16 + controller.overviewReserveWidth)
            .onChange(of: controller.findQuery) { _, nextQuery in
                scheduleQueryDebounce(query: nextQuery, autoScroll: true, delayNs: 80_000_000)
            }
            .onChange(of: controller.findStepNonce) { _, _ in
                stepFindMatch(delta: controller.findStepDelta)
            }
            .onChange(of: stageStore?.scope) { _, _ in
                resetFindState()
                controller.activeFindMatchIndex = 0
                if !controller.findQuery.isEmpty {
                    scheduleQueryDebounce(query: controller.findQuery, autoScroll: false, delayNs: 60_000_000)
                }
            }
            .onChange(of: stageStore?.turns.count ?? 0) { _, _ in
                if !controller.findQuery.isEmpty && !isPaginatingToMatch {
                    scheduleStreamingRecompute(delayNs: 120_000_000)
                }
            }
            .onChange(of: stageStore?.revision ?? 0) { _, _ in
                if !controller.findQuery.isEmpty && !isPaginatingToMatch {
                    scheduleStreamingRecompute(delayNs: 250_000_000)
                }
            }
            .onDisappear {
                resetFindState()
            }
        }
    }

    private func resetFindState() {
        cancelAllFindTasks()
        loadedMatches = []
        unloadedMatches = []
        isSearchingRemote = false
        isPaginatingToMatch = false
    }

    private func cancelAllFindTasks() {
        queryDebounceTask?.cancel()
        queryDebounceTask = nil
        streamingRecomputeTask?.cancel()
        streamingRecomputeTask = nil
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        paginateJumpTask?.cancel()
        paginateJumpTask = nil
    }

    private func applyMatchesSynchronously(query: String, autoScroll: Bool, triggerRemote: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            remoteSearchTask?.cancel()
            remoteSearchTask = nil
            loadedMatches = []
            unloadedMatches = []
            isSearchingRemote = false
            controller.effectiveHighlightQuery = ""
            if !controller.matchingFindTurnKeys.isEmpty {
                controller.matchingFindTurnKeys = []
            }
            controller.activeFindMatchIndex = 0
            controller.highlightedTurnKey = nil
            return
        }

        let currentCombined = combinedMatches
        let previousMatchId: String? = currentCombined.indices.contains(controller.activeFindMatchIndex)
            ? currentCombined[controller.activeFindMatchIndex].id
            : nil
        let previousTurnKey: String? = currentCombined.indices.contains(controller.activeFindMatchIndex)
            ? currentCombined[controller.activeFindMatchIndex].turnKey
            : nil

        let turns = stageStore?.turns ?? []
        let built = Self.buildLoadedOccurrenceMatches(
            query: trimmed,
            in: turns,
            stageStore: stageStore
        )
        loadedMatches = built.matches
        if controller.matchingFindTurnKeys != built.matchingTurnKeys {
            controller.matchingFindTurnKeys = built.matchingTurnKeys
        }

        if !unloadedMatches.isEmpty {
            let oldestSeq = stageStore?.oldestLoadedSeq ?? 0
            let hasOlder = stageStore?.effectiveHasOlderHistory ?? false
            unloadedMatches = hasOlder
                ? unloadedMatches
                    .filter { hit in
                        (oldestSeq == 0 || hit.seq < oldestSeq)
                            && OrbitMacStageConversationView.resolveExactTurnKey(forSeq: hit.seq, in: turns) == nil
                    }
                    .sorted { $0.seq < $1.seq }
                : []
        }

        controller.effectiveHighlightQuery = query
        let nextCombined = unloadedMatches + loadedMatches

        if autoScroll {
            if !loadedMatches.isEmpty {
                let firstLoadedIdx = unloadedMatches.count
                controller.activeFindMatchIndex = firstLoadedIdx
                if let turnKey = loadedMatches.first?.turnKey {
                    controller.requestScrollToTurn(turnKey, highlight: true)
                }
            } else {
                controller.activeFindMatchIndex = 0
                controller.highlightedTurnKey = nil
            }
        } else {
            if let previousMatchId,
               let preservedIdx = nextCombined.firstIndex(where: { $0.id == previousMatchId }) {
                controller.activeFindMatchIndex = preservedIdx
            } else if let previousTurnKey,
                      let preservedIdx = nextCombined.firstIndex(where: { $0.turnKey == previousTurnKey }) {
                controller.activeFindMatchIndex = preservedIdx
            } else if !nextCombined.isEmpty {
                controller.activeFindMatchIndex = min(controller.activeFindMatchIndex, nextCombined.count - 1)
            } else {
                controller.activeFindMatchIndex = 0
                controller.highlightedTurnKey = nil
            }
        }

        if triggerRemote {
            scheduleRemoteHistorySearch(query: trimmed)
        }
    }

    private func scheduleRemoteHistorySearch(query: String) {
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        guard let scope,
              let stageStore,
              stageStore.effectiveHasOlderHistory else {
            unloadedMatches = []
            isSearchingRemote = false
            return
        }

        isSearchingRemote = true
        let expectedScope = scope
        remoteSearchTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 140_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, controller.isFindOpen else {
                isSearchingRemote = false
                return
            }

            let hits = await store.searchMessagesCombined(
                query: query,
                hostId: expectedScope.hostId,
                agentId: expectedScope.agentId,
                limit: 60
            )
            guard !Task.isCancelled,
                  controller.isFindOpen,
                  controller.findQuery.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
                isSearchingRemote = false
                return
            }

            let currentCombined = combinedMatches
            let previousMatchId: String? = currentCombined.indices.contains(controller.activeFindMatchIndex)
                ? currentCombined[controller.activeFindMatchIndex].id
                : nil

            let turns = self.stageStore?.turns ?? []
            let oldestSeq = self.stageStore?.oldestLoadedSeq ?? 0
            let hasOlder = self.stageStore?.effectiveHasOlderHistory ?? false

            var seenSeqs = Set<UInt64>()
            var earlier: [OrbitStageCombinedFindMatch] = []
            if hasOlder {
                for hit in hits where hit.hostId == expectedScope.hostId && hit.agentId == expectedScope.agentId {
                    guard hit.seq > 0 else { continue }
                    guard oldestSeq == 0 || hit.seq < oldestSeq else { continue }
                    guard OrbitMacStageConversationView.resolveExactTurnKey(forSeq: hit.seq, in: turns) == nil else {
                        continue
                    }
                    guard seenSeqs.insert(hit.seq).inserted else { continue }
                    earlier.append(
                        OrbitStageCombinedFindMatch(
                            id: "remote:\(hit.seq)",
                            turnKey: nil,
                            seq: hit.seq,
                            occurrenceInTurn: 0,
                            isLoaded: false,
                            snippet: hit.snippet
                        )
                    )
                }
            }
            // Order unloaded hits strictly ascending by `seq` so `unloadedMatches + loadedMatches`
            // forms a single monotonic chronological sequence across pagination boundaries!
            earlier.sort { $0.seq < $1.seq }
            unloadedMatches = earlier
            isSearchingRemote = false

            let nextCombined = unloadedMatches + loadedMatches
            if nextCombined.isEmpty {
                controller.activeFindMatchIndex = 0
            } else if let previousMatchId,
                      let preservedIdx = nextCombined.firstIndex(where: { $0.id == previousMatchId }) {
                controller.activeFindMatchIndex = preservedIdx
            } else if controller.activeFindMatchIndex >= nextCombined.count {
                controller.activeFindMatchIndex = nextCombined.count - 1
            }
        }
    }

    private func scheduleQueryDebounce(query: String, autoScroll: Bool, delayNs: UInt64) {
        queryDebounceTask?.cancel()
        queryDebounceTask = nil
        streamingRecomputeTask?.cancel()
        streamingRecomputeTask = nil
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            applyMatchesSynchronously(query: query, autoScroll: autoScroll, triggerRemote: false)
            return
        }
        queryDebounceTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard !Task.isCancelled, controller.isFindOpen else { return }
            queryDebounceTask = nil
            applyMatchesSynchronously(query: query, autoScroll: autoScroll, triggerRemote: true)
        }
    }

    private func scheduleStreamingRecompute(delayNs: UInt64) {
        guard queryDebounceTask == nil, streamingRecomputeTask == nil else { return }
        streamingRecomputeTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            streamingRecomputeTask = nil
            guard !Task.isCancelled, controller.isFindOpen, queryDebounceTask == nil else { return }
            applyMatchesSynchronously(query: controller.findQuery, autoScroll: false, triggerRemote: false)
        }
    }

    private func stepFindMatch(delta: Int) {
        let isFreshQuery = controller.effectiveHighlightQuery != controller.findQuery
        if isFreshQuery {
            queryDebounceTask?.cancel()
            queryDebounceTask = nil
            streamingRecomputeTask?.cancel()
            streamingRecomputeTask = nil
            applyMatchesSynchronously(query: controller.findQuery, autoScroll: false, triggerRemote: true)
        }
        let matches = combinedMatches
        guard !matches.isEmpty else { return }
        let count = matches.count
        let firstLoadedOrStart = loadedMatches.isEmpty ? 0 : unloadedMatches.count
        let next = isFreshQuery
            ? (delta >= 0 ? firstLoadedOrStart : count - 1)
            : (controller.activeFindMatchIndex + delta + count) % count
        controller.activeFindMatchIndex = next
        let chosen = matches[next]

        if let turnKey = chosen.turnKey, chosen.isLoaded {
            controller.requestScrollToTurn(turnKey, highlight: true)
            return
        }

        paginateToUnloadedMatch(chosen)
    }

    private func paginateToUnloadedMatch(_ match: OrbitStageCombinedFindMatch) {
        paginateJumpTask?.cancel()
        guard let stageStore, let core = store.session?.core else { return }
        let targetSeq = match.seq
        let activeQuery = controller.findQuery

        isPaginatingToMatch = true
        paginateJumpTask = Task { @MainActor in
            defer {
                isPaginatingToMatch = false
            }
            _ = await stageStore.paginateUntilSeqLoaded(
                targetSeq: targetSeq,
                maxPages: 30,
                core: core
            )
            guard !Task.isCancelled, controller.isFindOpen else { return }

            applyMatchesSynchronously(query: activeQuery, autoScroll: false, triggerRemote: false)
            if let resolvedKey = OrbitMacStageConversationView.resolveTurnKey(
                forSeq: targetSeq,
                in: stageStore.turns
            ) {
                let nextCombined = combinedMatches
                if let combinedIdx = nextCombined.firstIndex(where: { $0.isLoaded && $0.turnKey == resolvedKey }) {
                    controller.activeFindMatchIndex = combinedIdx
                }
                await OrbitMacStageConversationView.yieldForNextLayoutPass()
                guard !Task.isCancelled else { return }
                controller.requestScrollToTurn(resolvedKey, highlight: true)
            }
        }
    }

    private static func buildLoadedOccurrenceMatches(
        query: String,
        in turns: [FfiStageTurn],
        stageStore: OrbitStageStore?
    ) -> (matches: [OrbitStageCombinedFindMatch], matchingTurnKeys: Set<String>) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !turns.isEmpty else { return ([], []) }

        if let stageStore {
            let cap = 25
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            var out: [OrbitStageCombinedFindMatch] = []
            var keys = Set<String>()

            for turn in turns {
                let haystack = stageStore.turnSearchText(for: turn)
                guard !haystack.isEmpty else { continue }
                var count = 0
                var firstSnippet = ""
                var searchStart = haystack.startIndex
                while count < cap,
                      let range = haystack.range(of: trimmed, options: options, range: searchStart..<haystack.endIndex) {
                    if count == 0 {
                        let snippetLower = haystack.index(range.lowerBound, offsetBy: -24, limitedBy: haystack.startIndex) ?? haystack.startIndex
                        let snippetUpper = haystack.index(range.upperBound, offsetBy: 56, limitedBy: haystack.endIndex) ?? haystack.endIndex
                        let rawSlice = String(haystack[snippetLower..<snippetUpper])
                            .replacingOccurrences(of: "\n", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        firstSnippet = rawSlice.count > 80 ? String(rawSlice.prefix(79)) + "…" : rawSlice
                    }
                    count += 1
                    searchStart = range.upperBound
                }
                if count > 0 {
                    keys.insert(turn.key)
                    for occ in 0..<count {
                        out.append(
                            OrbitStageCombinedFindMatch(
                                id: "loaded:\(turn.key):\(occ)",
                                turnKey: turn.key,
                                seq: turn.anchorSeq,
                                occurrenceInTurn: occ,
                                isLoaded: true,
                                snippet: firstSnippet
                            )
                        )
                    }
                }
            }
            return (out, keys)
        }

        let summaries = OrbitMacStageLogic.findMatchesWithOccurrences(
            query: trimmed,
            in: turns,
            maxOccurrencesPerTurn: 25
        )
        guard !summaries.isEmpty else { return ([], []) }
        var out: [OrbitStageCombinedFindMatch] = []
        out.reserveCapacity(summaries.count * 2)
        var keys = Set<String>()
        keys.reserveCapacity(summaries.count)

        for summary in summaries {
            keys.insert(summary.turnKey)
            for occ in 0..<max(1, summary.occurrenceCount) {
                out.append(
                    OrbitStageCombinedFindMatch(
                        id: "loaded:\(summary.turnKey):\(occ)",
                        turnKey: summary.turnKey,
                        seq: summary.anchorSeq,
                        occurrenceInTurn: occ,
                        isLoaded: true,
                        snippet: summary.preview
                    )
                )
            }
        }
        return (out, keys)
    }
}

// MARK: - Native macOS Floating `⌘F` Find Bar (Weak Focus Restoration & Key-Window Verification)

@MainActor
private final class OrbitWeakFirstResponderBox {
    weak var responder: NSResponder?
    weak var window: NSWindow?
}

struct OrbitMacStageFindBar: View {
    @Binding var query: String
    let focusNonce: Int
    let activeIndex: Int
    let totalMatches: Int
    let unloadedCount: Int
    let isSearchingRemote: Bool
    let isPaginatingToMatch: Bool
    let onStep: (Int) -> Void
    let onClose: () -> Void

    @Environment(\.orbitPalette) private var palette
    @FocusState private var isFieldFocused: Bool
    @State private var responderBox = OrbitWeakFirstResponderBox()

    init(
        query: Binding<String>,
        focusNonce: Int,
        activeIndex: Int,
        totalMatches: Int,
        unloadedCount: Int = 0,
        isSearchingRemote: Bool = false,
        isPaginatingToMatch: Bool = false,
        onStep: @escaping (Int) -> Void,
        onClose: @escaping () -> Void
    ) {
        self._query = query
        self.focusNonce = focusNonce
        self.activeIndex = activeIndex
        self.totalMatches = totalMatches
        self.unloadedCount = unloadedCount
        self.isSearchingRemote = isSearchingRemote
        self.isPaginatingToMatch = isPaginatingToMatch
        self.onStep = onStep
        self.onClose = onClose
    }

    private var counterLabel: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if totalMatches == 0 {
            return isSearchingRemote ? OrbitL10n.tr("Searching…") : OrbitL10n.tr("0 of 0")
        }
        let displayPos = min(max(activeIndex, 0) + 1, totalMatches)
        if unloadedCount > 0 {
            return OrbitL10n.fmt("%d of %d (%d in earlier history)", displayPos, totalMatches, unloadedCount)
        }
        return OrbitL10n.fmt("%d of %d", displayPos, totalMatches)
    }

    private var isComposingMarkedText: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    var body: some View {
        HStack(spacing: 6) {
            if isSearchingRemote || isPaginatingToMatch {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 13, height: 13)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
            }

            TextField(OrbitL10n.tr("Find in conversation…"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isFieldFocused)
                .onSubmit {
                    guard !isComposingMarkedText else { return }
                    let shiftPressed = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    onStep(shiftPressed ? -1 : 1)
                }
                .onKeyPress(.upArrow) {
                    guard !isComposingMarkedText, totalMatches > 0 else { return .ignored }
                    onStep(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard !isComposingMarkedText, totalMatches > 0 else { return .ignored }
                    onStep(1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !isComposingMarkedText else { return .ignored }
                    closeAndRestoreFocus()
                    return .handled
                }
                .onExitCommand {
                    guard !isComposingMarkedText else { return }
                    closeAndRestoreFocus()
                }
                .frame(minWidth: 160, maxWidth: 210)

            if !counterLabel.isEmpty {
                Text(counterLabel)
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(
                        (totalMatches == 0 && !isSearchingRemote)
                            ? palette.removed
                            : palette.fgSecondary
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Rectangle()
                .fill(palette.borderDefault)
                .frame(width: 0.5, height: 14)

            Button {
                onStep(-1)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(totalMatches == 0 || isPaginatingToMatch)
            .help(OrbitL10n.tr("Previous match"))

            Button {
                onStep(1)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(totalMatches == 0 || isPaginatingToMatch)
            .help(OrbitL10n.tr("Next match"))

            Button {
                closeAndRestoreFocus()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Close"))
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .orbitLiquidGlassSurface(cornerRadius: 12)
        .onAppear {
            if responderBox.responder == nil, let keyWin = NSApp.keyWindow {
                responderBox.window = keyWin
                responderBox.responder = keyWin.firstResponder
            }
            isFieldFocused = true
        }
        .onChange(of: focusNonce) { _, _ in
            isFieldFocused = true
        }
    }

    private func closeAndRestoreFocus() {
        let responderToRestore = responderBox.responder
        let windowToRestore = responderBox.window
        responderBox.responder = nil
        responderBox.window = nil
        onClose()
        if let responderToRestore, let windowToRestore {
            DispatchQueue.main.async {
                guard windowToRestore === NSApp.keyWindow else { return }
                if let view = responderToRestore as? NSView, view.window !== windowToRestore {
                    return
                }
                windowToRestore.makeFirstResponder(responderToRestore)
            }
        }
    }
}
