import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Minimalist Side Panel Launchpad (`⌘T` / `+` — macOS 26 Tahoe Liquid Glass + Codex / Claude Desktop Clarity)

struct OrbitMacSidePanelLaunchpadView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0
    let onDismissLaunchpad: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var omniboxQuery: String = ""
    /// Strictly `nil` at rest while query is empty so focusing the search capsule NEVER falsely
    /// highlights the first row (`Review`). Engages only on explicit `↓`/`↑` or active search query.
    @State private var selectedResultIndex: Int? = nil
    @State private var prefetchedPaths: Set<String> = []
    @FocusState private var omniboxFocused: Bool

    enum EntryTier: Equatable {
        case primary
        case secondary
        case searchOnly
    }

    struct LaunchpadEntry: Identifiable {
        let id: String
        let tier: EntryTier
        let title: String
        let keywords: String
        let icon: String
        let trailingText: String?
        let trailingAdditions: Int
        let trailingDeletions: Int
        let trailingLive: Bool
        let action: () -> Void
    }

    static let primaryRestingEntryIds: [String] = ["review", "files", "terminal", "browser"]
    static let secondaryRestingEntryIds: [String] = ["sideQuestion", "board", "artifacts"]

    /// Pure keyboard-selection resolver for resting vs searching states (tested directly).
    static func defaultSelectionIndex(forQuery query: String) -> Int? {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : 0
    }

    static func nextSelectionIndex(current: Int?, delta: Int, totalCount: Int) -> Int? {
        guard totalCount > 0 else { return nil }
        guard let current else {
            return delta >= 0 ? 0 : (totalCount - 1)
        }
        return (current + delta + totalCount) % totalCount
    }

    private var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var scopedScripts: [FfiWorkspaceScriptInfo] {
        let sc = scope
        if let wsId = sc.workspaceId, !wsId.isEmpty {
            let keyed = store.workspaceScripts(hostId: sc.hostId, workspaceId: wsId)
            if !keyed.isEmpty { return keyed }
        }
        if sc.matchesActiveStoreHostAndCwd(store),
           sc.workspaceId == nil || sc.workspaceId == store.activeWorkspaceId {
            return store.activeWorkspaceScripts
        }
        return []
    }

    private var scopedDetectedLocalUrls: [String] {
        let sc = scope
        if !sc.hostId.isEmpty, !sc.agentId.isEmpty {
            let sessionScope = OrbitSessionScopeKey(hostId: sc.hostId, agentId: sc.agentId)
            if let urls = store.stagePool.existingStore(for: sessionScope)?.insights?.detectedLocalUrls {
                return urls
            }
        }
        if sc.matchesActiveStoreHost(store),
           (sc.agentId.isEmpty || sc.agentId == store.activeScope?.agentId) {
            return store.activeStageStore?.insights?.detectedLocalUrls ?? []
        }
        return []
    }

    var body: some View {
        let sc = scope
        let workspaceFiles = store.workspaceFiles(hostId: sc.hostId, cwd: sc.validCwd)
        let filesPhase = store.workspaceFilesPhase(hostId: sc.hostId, cwd: sc.validCwd)
        let trimmed = omniboxQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let detectedUrl = Self.detectBrowserURL(from: trimmed)
        let btwQuestion = Self.extractBtwQuestion(from: trimmed)
        let matchedFiles: [String] = trimmed.isEmpty
            ? []
            : OrbitMacFilesExplorerLogic.filterFiles(workspaceFiles, query: trimmed, limit: 10)
        let allEntries = buildEntries(scope: sc, workspaceFilesCount: workspaceFiles.count)
        let primaryEntries = allEntries.filter { $0.tier == .primary }
        let secondaryEntries = allEntries.filter { $0.tier == .secondary }
        let restingSelectableEntries = primaryEntries + secondaryEntries
        let filteredEntries: [LaunchpadEntry] = trimmed.isEmpty
            ? restingSelectableEntries
            : allEntries.filter {
                $0.title.localizedCaseInsensitiveContains(trimmed)
                    || $0.keywords.localizedCaseInsensitiveContains(trimmed)
            }
        let scripts = scopedScripts
        let recentFiles = trimmed.isEmpty ? Array(recentTouchedFiles(scope: sc).prefix(5)) : []

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 1. Native macOS 26 Tahoe Floating Liquid Glass Search Capsule
                omniboxField(
                    trimmed: trimmed,
                    detectedUrl: detectedUrl,
                    btwQuestion: btwQuestion,
                    matchedFiles: matchedFiles,
                    filteredEntries: filteredEntries,
                    scope: sc
                )

                if !trimmed.isEmpty {
                    searchResultsContent(
                        trimmed: trimmed,
                        detectedUrl: detectedUrl,
                        btwQuestion: btwQuestion,
                        matchedFiles: matchedFiles,
                        filteredEntries: filteredEntries,
                        filesPhase: filesPhase,
                        scope: sc
                    )
                } else {
                    restingHomeContent(
                        primaryEntries: primaryEntries,
                        secondaryEntries: secondaryEntries,
                        recentFiles: recentFiles,
                        scripts: scripts,
                        scope: sc
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .orbitGlassScrollEdgeEffect(.top)
        .background(palette.canvas)
        .onAppear {
            requestLaunchpadData(scope: sc)
            selectedResultIndex = Self.defaultSelectionIndex(forQuery: omniboxQuery)
            omniboxFocused = true
        }
        .onChange(of: "\(sc.hostId)::\(sc.validCwd ?? "")::\(sc.workspaceId ?? "")") { _, _ in
            requestLaunchpadData(scope: scope)
        }
        .onChange(of: omniboxQuery) { _, nextQuery in
            selectedResultIndex = Self.defaultSelectionIndex(forQuery: nextQuery)
        }
        .onChange(of: omniboxFocused) { _, focused in
            if !focused && omniboxQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                selectedResultIndex = nil
            }
        }
    }

    // MARK: - Native Liquid Glass Omnibox

    @ViewBuilder
    private func omniboxField(
        trimmed: String,
        detectedUrl: String?,
        btwQuestion: String?,
        matchedFiles: [String],
        filteredEntries: [LaunchpadEntry],
        scope: OrbitInspectorTabScopeContext
    ) -> some View {
        let leadingSymbol: String = {
            if btwQuestion != nil { return OrbitMacInspectorView.iconName(for: .sideQuestion) }
            if detectedUrl != nil { return OrbitMacInspectorView.iconName(for: .browser) }
            return "magnifyingglass"
        }()

        HStack(spacing: 8) {
            Image(systemName: leadingSymbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(btwQuestion != nil || detectedUrl != nil ? palette.accentSky : palette.fgMuted)
                .frame(width: 16)

            TextField(
                OrbitL10n.tr("Search files, URL, or /btw…"),
                text: $omniboxQuery
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(palette.fgPrimary)
            .focused($omniboxFocused)
            .onKeyPress(.downArrow) {
                let total = omniboxSelectableCount(
                    trimmed: trimmed,
                    detectedUrl: detectedUrl,
                    btwQuestion: btwQuestion,
                    matchedFiles: matchedFiles,
                    filteredEntries: filteredEntries
                )
                if let next = Self.nextSelectionIndex(current: selectedResultIndex, delta: 1, totalCount: total) {
                    selectedResultIndex = next
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.upArrow) {
                let total = omniboxSelectableCount(
                    trimmed: trimmed,
                    detectedUrl: detectedUrl,
                    btwQuestion: btwQuestion,
                    matchedFiles: matchedFiles,
                    filteredEntries: filteredEntries
                )
                if let next = Self.nextSelectionIndex(current: selectedResultIndex, delta: -1, totalCount: total) {
                    selectedResultIndex = next
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.escape) {
                if !omniboxQuery.isEmpty {
                    omniboxQuery = ""
                    selectedResultIndex = nil
                    return .handled
                } else if selectedResultIndex != nil {
                    selectedResultIndex = nil
                    return .handled
                } else if !store.sidePanel.tabs.isEmpty {
                    onDismissLaunchpad()
                    return .handled
                }
                return .ignored
            }
            .onSubmit {
                executeOmnibox(
                    trimmed: trimmed,
                    detectedUrl: detectedUrl,
                    btwQuestion: btwQuestion,
                    matchedFiles: matchedFiles,
                    filteredEntries: filteredEntries,
                    scope: scope
                )
            }

            if !omniboxQuery.isEmpty {
                Button {
                    omniboxQuery = ""
                    selectedResultIndex = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .orbitLiquidGlassCapsule(interactive: false)
        .overlay(
            Capsule()
                .strokeBorder(
                    omniboxFocused ? palette.borderStrong.opacity(0.45) : Color.clear,
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
        )
    }

    // MARK: - Resting Home (Zero Dividers, Zero False Focus, Laser-Aligned 18pt Icon Rail)

    @ViewBuilder
    private func restingHomeContent(
        primaryEntries: [LaunchpadEntry],
        secondaryEntries: [LaunchpadEntry],
        recentFiles: [(path: String, additions: UInt32, deletions: UInt32)],
        scripts: [FfiWorkspaceScriptInfo],
        scope: OrbitInspectorTabScopeContext
    ) -> some View {
        // 1. Primary 4 Core Tools
        VStack(spacing: 2) {
            ForEach(Array(primaryEntries.enumerated()), id: \.element.id) { idx, entry in
                entryRow(
                    entry,
                    isHighlighted: selectedResultIndex == idx,
                    isPrimary: true
                )
            }
        }

        // 2. Conditional Modified Files (max 5 borderless rows)
        if !recentFiles.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                sectionLabel(OrbitL10n.tr("Modified"))
                VStack(spacing: 1) {
                    ForEach(recentFiles, id: \.path) { item in
                        OrbitLaunchpadQuietRow(
                            isHighlighted: false,
                            palette: palette,
                            onHoverChanged: { hovering in
                                if hovering {
                                    prefetchFileIfNeeded(path: item.path, scope: scope)
                                }
                            },
                            action: {
                                onDismissLaunchpad()
                                scope.openFileAtLocation(path: item.path, store: store)
                            }
                        ) {
                            HStack(spacing: 10) {
                                Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(item.path)))
                                    .font(.system(size: 13, weight: .regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 18)
                                Text(OrbitPathLogic.basename(item.path))
                                    .font(.system(size: 12.5, weight: .regular, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                if item.additions > 0 || item.deletions > 0 {
                                    HStack(spacing: 4) {
                                        if item.additions > 0 {
                                            Text("+\(item.additions)")
                                                .foregroundStyle(palette.added)
                                        }
                                        if item.deletions > 0 {
                                            Text("-\(item.deletions)")
                                                .foregroundStyle(palette.removed)
                                        }
                                    }
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .monospacedDigit()
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                        }
                    }
                }
            }
            .padding(.top, 4)
        }

        // 3. Conditional Workspace Services (0pt when unconfigured)
        if !scripts.isEmpty {
            WorkspaceScriptsSection(
                store: store,
                scripts: scripts,
                scope: scope,
                palette: palette,
                onOpenBrowser: { url in openBrowser(url: url, scope: scope) }
            )
            .padding(.top, 4)
        }

        // 4. Secondary Tools (`More`)
        if !secondaryEntries.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                sectionLabel(OrbitL10n.tr("More"))
                VStack(spacing: 1) {
                    ForEach(Array(secondaryEntries.enumerated()), id: \.element.id) { idx, entry in
                        entryRow(
                            entry,
                            isHighlighted: selectedResultIndex == (primaryEntries.count + idx),
                            isPrimary: false
                        )
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    // MARK: - Search Results Mode

    @ViewBuilder
    private func searchResultsContent(
        trimmed: String,
        detectedUrl: String?,
        btwQuestion: String?,
        matchedFiles: [String],
        filteredEntries: [LaunchpadEntry],
        filesPhase: OrbitLoadPhase,
        scope: OrbitInspectorTabScopeContext
    ) -> some View {
        let hasDirectBanner = (btwQuestion?.isEmpty == false) || (detectedUrl != nil)

        if let btwQuestion, !btwQuestion.isEmpty {
            OrbitLaunchpadQuietRow(
                isHighlighted: selectedResultIndex == 0,
                palette: palette,
                action: { dispatchBtw(btwQuestion, scope: scope) }
            ) {
                HStack(spacing: 10) {
                    Image(systemName: OrbitMacInspectorView.iconName(for: .sideQuestion))
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(palette.accentSky)
                        .frame(width: 18)
                    Text(OrbitL10n.tr("Ask /btw"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(btwQuestion)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text("↵")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
            }
        } else if let detectedUrl {
            OrbitLaunchpadQuietRow(
                isHighlighted: selectedResultIndex == 0,
                palette: palette,
                action: { openBrowser(url: detectedUrl, scope: scope) }
            ) {
                HStack(spacing: 10) {
                    Image(systemName: OrbitMacInspectorView.iconName(for: .browser))
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(palette.direct)
                        .frame(width: 18)
                    Text(OrbitL10n.tr("Open URL"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(detectedUrl)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text("↵")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
            }
        }

        if !matchedFiles.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                sectionLabel(OrbitL10n.tr("Files"))
                VStack(spacing: 1) {
                    let fileOffset = hasDirectBanner ? 1 : 0
                    ForEach(Array(matchedFiles.enumerated()), id: \.element) { idx, path in
                        OrbitLaunchpadQuietRow(
                            isHighlighted: selectedResultIndex == (fileOffset + idx),
                            palette: palette,
                            onHoverChanged: { hovering in
                                if hovering {
                                    prefetchFileIfNeeded(path: path, scope: scope)
                                }
                            },
                            action: {
                                onDismissLaunchpad()
                                scope.openFileAtLocation(path: path, store: store)
                            }
                        ) {
                            HStack(spacing: 10) {
                                Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                    .font(.system(size: 13, weight: .regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 18)
                                Text(OrbitPathLogic.basename(path))
                                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(OrbitPathLogic.shortPath(path))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                        }
                    }
                }
            }
        } else if filesPhase == .loading && !scope.isHomeOrInvalidCwd {
            HStack(spacing: 8) {
                OrbitMacActivitySpinner(.inline)
                Text(OrbitL10n.tr("Indexing workspace files…"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, 10)
        }

        if !filteredEntries.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                sectionLabel(OrbitL10n.tr("Workbench"))
                VStack(spacing: 1) {
                    let entryOffset = (hasDirectBanner ? 1 : 0) + matchedFiles.count
                    ForEach(Array(filteredEntries.enumerated()), id: \.element.id) { idx, entry in
                        entryRow(
                            entry,
                            isHighlighted: selectedResultIndex == (entryOffset + idx),
                            isPrimary: false
                        )
                    }
                }
            }
        }

        if !hasDirectBanner && matchedFiles.isEmpty && filteredEntries.isEmpty && filesPhase != .loading {
            Text(OrbitL10n.tr("No matching files or views"))
                .font(.system(size: 12.5))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 10)
                .padding(.top, 4)
        }
    }

    // MARK: - Unified Row & Section Label Primitives

    @ViewBuilder
    private func entryRow(
        _ entry: LaunchpadEntry,
        isHighlighted: Bool,
        isPrimary: Bool
    ) -> some View {
        OrbitLaunchpadQuietRow(
            isHighlighted: isHighlighted,
            palette: palette,
            action: entry.action
        ) {
            HStack(spacing: 10) {
                Image(systemName: entry.icon)
                    .font(.system(size: isPrimary ? 14 : 13.5, weight: .regular))
                    .foregroundStyle(isPrimary ? palette.fgSecondary : palette.fgMuted)
                    .frame(width: 18)

                Text(entry.title)
                    .font(.system(size: 13, weight: isPrimary ? .medium : .regular))
                    .foregroundStyle(isPrimary ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if entry.trailingAdditions > 0 || entry.trailingDeletions > 0 {
                    HStack(spacing: 4) {
                        if entry.trailingAdditions > 0 {
                            Text("+\(entry.trailingAdditions)")
                                .foregroundStyle(palette.added)
                        }
                        if entry.trailingDeletions > 0 {
                            Text("-\(entry.trailingDeletions)")
                                .foregroundStyle(palette.removed)
                        }
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                    .monospacedDigit()
                } else if let trailing = entry.trailingText, !trailing.isEmpty {
                    HStack(spacing: 5) {
                        if entry.trailingLive {
                            Circle()
                                .fill(palette.direct)
                                .frame(width: 5.5, height: 5.5)
                        }
                        Text(trailing)
                            .font(.system(size: 11.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(entry.trailingLive ? palette.direct : palette.fgFaint)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: isPrimary ? 32 : 30)
        }
    }

    @ViewBuilder
    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.fgMuted)
            .padding(.horizontal, 10)
            .padding(.bottom, 2)
    }

    // MARK: - Scoped Catalog & Data

    private func requestLaunchpadData(scope: OrbitInspectorTabScopeContext) {
        if let validCwd = scope.validCwd {
            store.requestWorkspaceFiles(hostId: scope.hostId, cwd: validCwd)
            store.requestGitReview(hostId: scope.hostId, cwd: validCwd, staged: false)
        }
        if let wsId = scope.workspaceId, !wsId.isEmpty {
            store.requestWorkspaceBoard(hostId: scope.hostId, workspaceId: wsId)
            store.requestWorkspaceScripts(hostId: scope.hostId, workspaceId: wsId)
        }
        if !scope.hostId.isEmpty {
            store.requestArtifacts(hostId: scope.hostId, workspaceId: scope.workspaceId)
        }
    }

    private func recentTouchedFiles(scope: OrbitInspectorTabScopeContext) -> [(path: String, additions: UInt32, deletions: UInt32)] {
        if !scope.hostId.isEmpty, !scope.agentId.isEmpty {
            let sessionScope = OrbitSessionScopeKey(hostId: scope.hostId, agentId: scope.agentId)
            if let turnDiffs = store.stagePool.existingStore(for: sessionScope)?.sessionTurnDiffs, !turnDiffs.isEmpty {
                return turnDiffs.map { ($0.path, $0.additions, $0.deletions) }
            }
        }
        if let gitReview = store.gitReview(hostId: scope.hostId, cwd: scope.validCwd, staged: false),
           !gitReview.diffFiles.isEmpty {
            return gitReview.diffFiles.map { ($0.path, $0.additions, $0.deletions) }
        }
        return []
    }

    private func resolveLiveLocalPreviewEndpoint(scripts: [FfiWorkspaceScriptInfo]) -> (badge: String, url: String)? {
        let runningScripts = scripts.filter { $0.status == .running }
        if let firstRunning = runningScripts.first {
            if let port = firstRunning.port, port > 0 {
                let url = firstRunning.proxyUrl ?? "http://127.0.0.1:\(port)"
                return (":\(port)", url)
            }
            if let proxy = firstRunning.proxyUrl, !proxy.isEmpty {
                let badge = URL(string: proxy)?.port.map { ":\($0)" } ?? OrbitL10n.tr("Live")
                return (badge, proxy)
            }
        }
        for rawUrl in scopedDetectedLocalUrls {
            let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let parsed = URL(string: trimmed) ?? Self.detectBrowserURL(from: trimmed).flatMap(URL.init(string:)) else {
                continue
            }
            if let port = parsed.port, port > 0 {
                return (":\(port)", parsed.absoluteString)
            }
            return (parsed.host ?? OrbitL10n.tr("Live"), parsed.absoluteString)
        }
        return nil
    }

    private func buildEntries(scope: OrbitInspectorTabScopeContext, workspaceFilesCount: Int) -> [LaunchpadEntry] {
        let review = store.gitReview(hostId: scope.hostId, cwd: scope.validCwd, staged: false)
        let diffFiles = review?.diffFiles ?? []
        let totalAdd = diffFiles.reduce(0) { $0 + Int($1.additions) }
        let totalDel = diffFiles.reduce(0) { $0 + Int($1.deletions) }
        let fallbackReviewCount: String? = (totalAdd == 0 && totalDel == 0 && review?.changedFiles.isEmpty == false)
            ? "\(review?.changedFiles.count ?? 0)"
            : nil

        let scripts = scopedScripts
        let runningScripts = scripts.filter { $0.status == .running }
        let liveEndpoint = resolveLiveLocalPreviewEndpoint(scripts: scripts)

        let terminalCount = store.fleet.hostDetailsById[scope.hostId]?.terminals.count ?? 0
        let board = store.workspaceBoard(hostId: scope.hostId, workspaceId: scope.workspaceId)
        let artifacts = store.artifacts(hostId: scope.hostId, workspaceId: scope.workspaceId)

        let prefix = "\(scope.hostId)::\(scope.agentId)::"
        let anyBtwStreaming = store.ui.sideQuestionStreamingByThreadKey.contains { entry in
            entry.key.hasPrefix(prefix) && entry.value
        }

        var entries: [LaunchpadEntry] = [
            // Primary 4 Core Tools
            LaunchpadEntry(
                id: "review",
                tier: .primary,
                title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"),
                keywords: "git review diff changes commit hunk",
                icon: OrbitMacInspectorView.iconName(for: .review),
                trailingText: fallbackReviewCount,
                trailingAdditions: totalAdd,
                trailingDeletions: totalDel,
                trailingLive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.review, title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"), store: store)
            },
            LaunchpadEntry(
                id: "files",
                tier: .primary,
                title: OrbitL10n.tr("Files"),
                keywords: "files explorer tree browse edit code",
                icon: OrbitMacInspectorView.iconName(for: .files),
                trailingText: workspaceFilesCount > 0 ? "\(workspaceFilesCount)" : nil,
                trailingAdditions: 0,
                trailingDeletions: 0,
                trailingLive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.files, title: OrbitL10n.tr("Files"), store: store)
            },
            LaunchpadEntry(
                id: "terminal",
                tier: .primary,
                title: OrbitL10n.tr("Terminal"),
                keywords: "terminal shell pty console bash zsh",
                icon: OrbitMacInspectorView.iconName(for: .terminal),
                trailingText: terminalCount > 0 ? "\(terminalCount)" : nil,
                trailingAdditions: 0,
                trailingDeletions: 0,
                trailingLive: terminalCount > 0
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"), store: store)
            },
            LaunchpadEntry(
                id: "browser",
                tier: .primary,
                title: OrbitL10n.tr("Browser"),
                keywords: "browser preview web localhost cdp url",
                icon: OrbitMacInspectorView.iconName(for: .browser),
                trailingText: liveEndpoint?.badge,
                trailingAdditions: 0,
                trailingDeletions: 0,
                trailingLive: liveEndpoint != nil
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: liveEndpoint?.url, store: store)
            },

            // Quiet Secondary Tools
            LaunchpadEntry(
                id: "sideQuestion",
                tier: .secondary,
                title: OrbitL10n.tr("Side Question"),
                keywords: "btw side question ask thread",
                icon: OrbitMacInspectorView.iconName(for: .sideQuestion),
                trailingText: anyBtwStreaming ? OrbitL10n.tr("Live") : "/btw",
                trailingAdditions: 0,
                trailingDeletions: 0,
                trailingLive: anyBtwStreaming
            ) {
                onDismissLaunchpad()
                let freshThreadKey = Self.allocateFreshBtwThreadKey()
                scope.openInspectorTab(
                    .sideQuestion,
                    title: "/btw",
                    threadKey: freshThreadKey,
                    store: store
                )
            },
            LaunchpadEntry(
                id: "board",
                tier: .secondary,
                title: OrbitL10n.tr("Board"),
                keywords: "mission board notes peers workspace",
                icon: OrbitMacInspectorView.iconName(for: .board),
                trailingText: board.map { "r\($0.revision)" },
                trailingAdditions: 0,
                trailingDeletions: 0,
                trailingLive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.board, title: OrbitL10n.tr("Board"), store: store)
            },
            LaunchpadEntry(
                id: "artifacts",
                tier: .secondary,
                title: OrbitL10n.tr("Artifacts"),
                keywords: "artifacts mcp apps svg html preview",
                icon: OrbitMacInspectorView.iconName(for: .artifacts),
                trailingText: artifacts.isEmpty ? nil : "\(artifacts.count)",
                trailingAdditions: 0,
                trailingDeletions: 0,
                trailingLive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.artifacts, title: OrbitL10n.tr("Artifacts"), store: store)
            },
        ]

        if !scripts.isEmpty {
            entries.append(
                LaunchpadEntry(
                    id: "scripts",
                    tier: .secondary,
                    title: OrbitL10n.tr("Services"),
                    keywords: "services scripts dev server tunnel",
                    icon: OrbitMacInspectorView.iconName(for: .scripts),
                    trailingText: "\(runningScripts.count)/\(scripts.count)",
                    trailingAdditions: 0,
                    trailingDeletions: 0,
                    trailingLive: !runningScripts.isEmpty
                ) {
                    onDismissLaunchpad()
                    scope.openInspectorTab(.scripts, title: OrbitL10n.tr("Services"), store: store)
                }
            )
        }

        // Keep Overview discoverable via keyboard search without cluttering the resting view.
        entries.append(
            LaunchpadEntry(
                id: "overview",
                tier: .searchOnly,
                title: OrbitL10n.tr("Overview"),
                keywords: "overview session metadata summary",
                icon: OrbitMacInspectorView.iconName(for: .overview),
                trailingText: review?.branch,
                trailingAdditions: 0,
                trailingDeletions: 0,
                trailingLive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.overview, title: OrbitL10n.tr("Overview"), store: store)
            }
        )

        return entries
    }

    private func omniboxSelectableCount(
        trimmed: String,
        detectedUrl: String?,
        btwQuestion: String?,
        matchedFiles: [String],
        filteredEntries: [LaunchpadEntry]
    ) -> Int {
        guard !trimmed.isEmpty else { return filteredEntries.count }
        var count = 0
        if btwQuestion != nil || detectedUrl != nil { count += 1 }
        count += matchedFiles.count
        count += filteredEntries.count
        return count
    }

    private func prefetchFileIfNeeded(path: String, scope: OrbitInspectorTabScopeContext) {
        guard !path.isEmpty, prefetchedPaths.insert(path).inserted else { return }
        if prefetchedPaths.count > 48 {
            prefetchedPaths.removeAll(keepingCapacity: true)
            prefetchedPaths.insert(path)
        }
        Task { @MainActor in
            await store.loadFilePreview(path: path, hostId: scope.hostId, cwd: scope.validCwd)
        }
    }

    private func executeOmnibox(
        trimmed: String,
        detectedUrl: String?,
        btwQuestion: String?,
        matchedFiles: [String],
        filteredEntries: [LaunchpadEntry],
        scope: OrbitInspectorTabScopeContext
    ) {
        if !trimmed.isEmpty {
            var cursor = selectedResultIndex ?? 0
            if let btwQuestion, !btwQuestion.isEmpty {
                if cursor == 0 {
                    dispatchBtw(btwQuestion, scope: scope)
                    return
                }
                cursor -= 1
            } else if let detectedUrl {
                if cursor == 0 {
                    openBrowser(url: detectedUrl, scope: scope)
                    return
                }
                cursor -= 1
            }
            if cursor >= 0 && cursor < matchedFiles.count {
                onDismissLaunchpad()
                scope.openFileAtLocation(path: matchedFiles[cursor], store: store)
                return
            }
            cursor -= matchedFiles.count
            if cursor >= 0 && cursor < filteredEntries.count {
                filteredEntries[cursor].action()
                return
            }
            if let btwQuestion, !btwQuestion.isEmpty {
                dispatchBtw(btwQuestion, scope: scope)
            } else if let detectedUrl {
                openBrowser(url: detectedUrl, scope: scope)
            } else if let firstFile = matchedFiles.first {
                onDismissLaunchpad()
                scope.openFileAtLocation(path: firstFile, store: store)
            } else if let firstEntry = filteredEntries.first {
                firstEntry.action()
            }
        } else if let idx = selectedResultIndex, idx >= 0 && idx < filteredEntries.count {
            // Only launch on Enter when the user explicitly arrow-selected a resting row.
            filteredEntries[idx].action()
        }
    }

    static func allocateFreshBtwThreadKey() -> String {
        "btw-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6).lowercased())"
    }

    static func formatBtwTabTitle(for question: String) -> String {
        let singleLine = question
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "/btw" }
        if singleLine.count <= 28 {
            return singleLine
        }
        return "\(singleLine.prefix(27))…"
    }

    private func dispatchBtw(_ question: String, scope: OrbitInspectorTabScopeContext) {
        let cleanQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuestion.isEmpty else { return }
        onDismissLaunchpad()
        let freshThreadKey = Self.allocateFreshBtwThreadKey()
        let tabTitle = Self.formatBtwTabTitle(for: cleanQuestion)
        scope.openInspectorTab(
            .sideQuestion,
            title: tabTitle,
            threadKey: freshThreadKey,
            store: store
        )
        guard !scope.hostId.isEmpty else { return }
        Task { @MainActor in
            await store.askSideQuestionScoped(
                hostId: scope.hostId,
                agentId: scope.agentId,
                threadKey: freshThreadKey,
                question: cleanQuestion
            )
        }
    }

    private func openBrowser(url: String, scope: OrbitInspectorTabScopeContext) {
        onDismissLaunchpad()
        scope.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: url, store: store)
    }

    private static func extractBtwQuestion(from raw: String) -> String? {
        if raw.lowercased().hasPrefix("/btw ") {
            return String(raw.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if raw.hasPrefix("? ") {
            return String(raw.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    static func detectBrowserURL(from raw: String) -> String? {
        guard !raw.isEmpty, !raw.contains(where: \.isWhitespace) else { return nil }
        let lower = raw.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            return raw
        }
        if raw.hasPrefix(":"), let port = UInt16(raw.dropFirst()), port > 0 {
            return "http://127.0.0.1:\(port)"
        }
        if lower.hasPrefix("localhost:") || lower == "localhost"
            || raw.hasPrefix("127.0.0.1:") || raw == "127.0.0.1"
            || raw.hasPrefix("0.0.0.0:") || raw == "0.0.0.0"
            || lower.hasPrefix("[::1]") || lower == "::1" {
            return lower == "::1" ? "http://[::1]" : "http://\(raw)"
        }
        let hostSegment = raw.split(separator: "/", maxSplits: 1).first.map(String.init) ?? raw
        let hostOnly = hostSegment.split(separator: ":", maxSplits: 1).first.map(String.init) ?? hostSegment
        if hostOnly.lowercased().hasSuffix(".localhost") {
            return "http://\(raw)"
        }
        let ipv4Parts = hostOnly.split(separator: ".")
        if ipv4Parts.count == 4, ipv4Parts.allSatisfy({ UInt8($0) != nil }) {
            return "http://\(raw)"
        }
        let domainParts = hostOnly.lowercased().split(separator: ".")
        let knownTlds: Set<String> = [
            "com", "org", "net", "io", "dev", "app", "ai", "co", "gov", "edu",
            "local", "xyz", "me", "gg", "tv", "so", "sh", "cloud",
        ]
        if domainParts.count >= 2,
           let tld = domainParts.last.map(String.init),
           knownTlds.contains(tld),
           !raw.hasPrefix("."),
           !raw.hasPrefix("/") {
            return "https://\(raw)"
        }
        return nil
    }
}

// MARK: - Quiet Inline Workspace Services (`0pt` when unconfigured)

private struct WorkspaceScriptsSection: View {
    @Bindable var store: OrbitMacAppStore
    let scripts: [FfiWorkspaceScriptInfo]
    let scope: OrbitInspectorTabScopeContext
    let palette: OrbitPalette
    let onOpenBrowser: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(OrbitL10n.tr("Services"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button(OrbitL10n.tr("Manage")) {
                    scope.openInspectorTab(.scripts, title: OrbitL10n.tr("Services"), store: store)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgFaint)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 2)

            VStack(spacing: 1) {
                ForEach(scripts, id: \.name) { script in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(
                                script.status == .running
                                    ? palette.direct
                                    : (script.status == .failed ? palette.danger : palette.fgFaint)
                            )
                            .frame(width: 6, height: 6)
                            .frame(width: 18)

                        Text(script.name)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if let port = script.port {
                            Text(":\(port)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgFaint)
                        }

                        Spacer(minLength: 4)

                        if script.status == .running,
                           let url = script.proxyUrl ?? script.port.map({ "http://127.0.0.1:\($0)" }) {
                            OrbitInspectorIconButton(
                                systemName: OrbitMacInspectorView.iconName(for: .browser),
                                palette: palette,
                                size: 22,
                                iconSize: 11.5,
                                tooltip: OrbitL10n.tr("Preview")
                            ) {
                                if !scope.isLocalHost, let port = script.port {
                                    Task { @MainActor in
                                        let proxyHost = script.proxyUrl.flatMap { URL(string: $0)?.host }
                                        if let tunneled = await store.openRemotePreviewTunnel(
                                            hostId: scope.hostId,
                                            port: port,
                                            proxyHost: proxyHost
                                        ) {
                                            onOpenBrowser(tunneled)
                                        }
                                    }
                                } else {
                                    onOpenBrowser(url)
                                }
                            }
                        }

                        if let wsId = scope.workspaceId, !wsId.isEmpty {
                            OrbitInspectorIconButton(
                                systemName: script.status == .running ? "stop.fill" : "play.fill",
                                help: script.status == .running ? OrbitL10n.tr("Stop") : OrbitL10n.tr("Start"),
                                tint: script.status == .running ? palette.danger : palette.direct,
                                palette: palette
                            ) {
                                if script.status == .running {
                                    store.stopWorkspaceScript(
                                        name: script.name,
                                        hostId: scope.hostId,
                                        workspaceId: wsId
                                    )
                                } else {
                                    store.startWorkspaceScript(
                                        name: script.name,
                                        hostId: scope.hostId,
                                        workspaceId: wsId
                                    )
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                }
            }
        }
    }
}

// MARK: - Borderless Quiet Hover Row (Zero Box/Border Clutter at Rest)

private struct OrbitLaunchpadQuietRow<Label: View>: View {
    let isHighlighted: Bool
    let palette: OrbitPalette
    var onHoverChanged: ((Bool) -> Void)? = nil
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    isHighlighted
                        ? palette.activeRowFill
                        : (isHovered ? palette.subtleFill : Color.clear),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
            onHoverChanged?(hovering)
        }
    }
}
