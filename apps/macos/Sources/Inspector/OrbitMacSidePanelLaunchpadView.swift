import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Side Panel Launchpad (`⌘T` / `+` Omnibox, Conditional Workspace Services & Scoped Discovery)

struct OrbitMacSidePanelLaunchpadView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0
    let onDismissLaunchpad: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var omniboxQuery: String = ""
    @State private var selectedResultIndex: Int = 0
    @State private var prefetchedPaths: Set<String> = []
    @FocusState private var omniboxFocused: Bool

    private struct LaunchpadTile: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let badge: String?
        let badgePositive: Bool
        let action: () -> Void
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
        if sc.hostId == (store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId),
           OrbitPathLogic.areCanonicalPathsEqual(sc.rawCwd, store.activeCwd) {
            return store.activeWorkspaceScripts
        }
        return []
    }

    private var scopedDetectedLocalUrls: [String] {
        let sc = scope
        guard !sc.hostId.isEmpty, !sc.agentId.isEmpty else {
            return store.activeStageStore?.insights?.detectedLocalUrls ?? []
        }
        let sessionScope = OrbitSessionScopeKey(hostId: sc.hostId, agentId: sc.agentId)
        return store.stagePool.existingStore(for: sessionScope)?.insights?.detectedLocalUrls
            ?? store.activeStageStore?.insights?.detectedLocalUrls
            ?? []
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
            : OrbitMacFilesExplorerLogic.filterFiles(workspaceFiles, query: trimmed, limit: 24)
        let tiles = buildTiles(scope: sc, workspaceFilesCount: workspaceFiles.count)
        let filteredTiles = trimmed.isEmpty
            ? tiles
            : tiles.filter {
                $0.title.localizedCaseInsensitiveContains(trimmed)
                    || $0.subtitle.localizedCaseInsensitiveContains(trimmed)
            }
        let scripts = scopedScripts

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Universal Omnibox (`/btw`, URL, Fuzzy Actions & Cold-Open Reactive Files)
                HStack(spacing: 8) {
                    Image(
                        systemName: btwQuestion != nil
                            ? "bubble.left.and.text.bubble.right"
                            : (detectedUrl != nil ? "globe" : "magnifyingglass")
                    )
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(btwQuestion != nil || detectedUrl != nil ? palette.accentSky : palette.fgMuted)

                    TextField(
                        OrbitL10n.tr("Search files, open URL, or type /btw question…"),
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
                            filteredTiles: filteredTiles
                        )
                        if total > 0 {
                            selectedResultIndex = (selectedResultIndex + 1) % total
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
                            filteredTiles: filteredTiles
                        )
                        if total > 0 {
                            selectedResultIndex = (selectedResultIndex - 1 + total) % total
                            return .handled
                        }
                        return .ignored
                    }
                    .onKeyPress(.escape) {
                        if !omniboxQuery.isEmpty {
                            omniboxQuery = ""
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
                            filteredTiles: filteredTiles,
                            scope: sc
                        )
                    }

                    if !omniboxQuery.isEmpty {
                        Button {
                            omniboxQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

                // Direct Omnibox Dispatch Banner (`/btw` or URL)
                if let btwQuestion, !btwQuestion.isEmpty {
                    Button {
                        dispatchBtw(btwQuestion, scope: sc)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.accentSky)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OrbitL10n.tr("Ask /btw Side Question"))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(btwQuestion)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("↵")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .padding(10)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                } else if let detectedUrl {
                    Button {
                        openBrowser(url: detectedUrl, scope: sc)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "globe")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.direct)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OrbitL10n.tr("Open in Sandboxed Browser"))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(detectedUrl)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("↵")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .padding(10)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }

                // Matching Workspace Files when Searching (Reactive even during cold-open load!)
                if !trimmed.isEmpty {
                    if !matchedFiles.isEmpty {
                        sectionHeader(OrbitL10n.tr("Workspace Files"))

                        VStack(spacing: 3) {
                            let fileOffset = (btwQuestion != nil || detectedUrl != nil) ? 1 : 0
                            ForEach(Array(matchedFiles.prefix(12).enumerated()), id: \.element) { idx, path in
                                let isHighlighted = selectedResultIndex == (fileOffset + idx)
                                OrbitLaunchpadHoverButton(
                                    isHighlighted: isHighlighted,
                                    cornerRadius: 7,
                                    palette: palette,
                                    onHoverChanged: { hovering in
                                        if hovering {
                                            prefetchFileIfNeeded(path: path, scope: sc)
                                        }
                                    },
                                    action: {
                                        onDismissLaunchpad()
                                        sc.openFileAtLocation(path: path, store: store)
                                    }
                                ) {
                                    HStack(spacing: 7) {
                                        Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        Text(OrbitPathLogic.basename(path))
                                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(OrbitPathLogic.shortPath(path))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                            }
                        }
                    } else if filesPhase == .loading && !sc.isHomeOrInvalidCwd {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(OrbitL10n.tr("Indexing workspace files…"))
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.horizontal, 4)
                    }
                }

                // Quiet Precision Workbench Surface Grid
                if !filteredTiles.isEmpty {
                    sectionHeader(OrbitL10n.tr("Workbench"))

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                        spacing: 8
                    ) {
                        ForEach(filteredTiles) { tile in
                            OrbitLaunchpadHoverButton(
                                isHighlighted: false,
                                cornerRadius: 9,
                                palette: palette,
                                action: tile.action
                            ) {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 6) {
                                        Image(systemName: tile.icon)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(palette.fgSecondary)
                                        Spacer(minLength: 4)
                                        if let badge = tile.badge, !badge.isEmpty {
                                            Text(badge)
                                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                                .monospacedDigit()
                                                .foregroundStyle(tile.badgePositive ? palette.direct : palette.fgMuted)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(
                                                    tile.badgePositive ? palette.direct.opacity(0.12) : palette.subtleFill,
                                                    in: Capsule()
                                                )
                                                .lineLimit(1)
                                        }
                                    }
                                    Text(tile.title)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Text(tile.subtitle)
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                }

                // Conditional Inline Workspace Scripts Section (ONLY rendered when scripts exist; 0pt otherwise!)
                if trimmed.isEmpty && !scripts.isEmpty {
                    WorkspaceScriptsSection(
                        store: store,
                        scripts: scripts,
                        scope: sc,
                        palette: palette,
                        onOpenBrowser: { url in openBrowser(url: url, scope: sc) }
                    )
                }

                // Recent / Modified Files Section
                let recentFiles = recentTouchedFiles(scope: sc)
                if trimmed.isEmpty && !recentFiles.isEmpty {
                    sectionHeader(OrbitL10n.tr("Recent & Modified Files"))

                    VStack(spacing: 4) {
                        ForEach(recentFiles.prefix(8), id: \.path) { item in
                            OrbitLaunchpadHoverButton(
                                isHighlighted: false,
                                cornerRadius: 7,
                                palette: palette,
                                onHoverChanged: { hovering in
                                    if hovering {
                                        prefetchFileIfNeeded(path: item.path, scope: sc)
                                    }
                                },
                                action: {
                                    onDismissLaunchpad()
                                    sc.openFileAtLocation(path: item.path, store: store)
                                }
                            ) {
                                HStack(spacing: 7) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(item.path)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                    Text(OrbitPathLogic.basename(item.path))
                                        .font(.system(size: 13, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    if item.additions > 0 || item.deletions > 0 {
                                        Text("+\(item.additions)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.added)
                                        Text("-\(item.deletions)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.removed)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
        .background(palette.canvas)
        .onAppear {
            requestLaunchpadData(scope: sc)
            omniboxFocused = true
        }
        .onChange(of: "\(sc.hostId)::\(sc.validCwd ?? "")::\(sc.workspaceId ?? "")") { _, _ in
            requestLaunchpadData(scope: scope)
        }
        .onChange(of: omniboxQuery) { _, _ in
            selectedResultIndex = 0
        }
    }

    @ViewBuilder
    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(palette.fgMuted)
    }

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

    private func buildTiles(scope: OrbitInspectorTabScopeContext, workspaceFilesCount: Int) -> [LaunchpadTile] {
        let review = store.gitReview(hostId: scope.hostId, cwd: scope.validCwd, staged: false)
        let diffFiles = review?.diffFiles ?? []
        let totalAdd = diffFiles.reduce(0) { $0 + Int($1.additions) }
        let totalDel = diffFiles.reduce(0) { $0 + Int($1.deletions) }
        let reviewBadge: String? = (totalAdd > 0 || totalDel > 0)
            ? "+\(totalAdd)/-\(totalDel)"
            : (review?.changedFiles.isEmpty == false ? "\(review?.changedFiles.count ?? 0)" : nil)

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

        var tiles: [LaunchpadTile] = [
            LaunchpadTile(
                id: "review",
                title: OrbitL10n.tr("Git Review"),
                subtitle: OrbitL10n.tr("Diffs, hunks & commit"),
                icon: "arrow.left.arrow.right",
                badge: reviewBadge,
                badgePositive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.review, title: OrbitL10n.tr("Review"), store: store)
            },
            LaunchpadTile(
                id: "files",
                title: OrbitL10n.tr("Files"),
                subtitle: OrbitL10n.tr("Browse & edit workspace"),
                icon: "folder",
                badge: workspaceFilesCount > 0 ? "\(workspaceFilesCount)" : nil,
                badgePositive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.files, title: OrbitL10n.tr("Files"), store: store)
            },
            LaunchpadTile(
                id: "terminal",
                title: OrbitL10n.tr("Terminal"),
                subtitle: OrbitL10n.tr("Persistent shim shells"),
                icon: "terminal",
                badge: terminalCount > 0 ? "\(terminalCount)" : nil,
                badgePositive: terminalCount > 0
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"), store: store)
            },
            LaunchpadTile(
                id: "sideQuestion",
                title: OrbitL10n.tr("Side Question"),
                subtitle: OrbitL10n.tr("Read-only /btw thread"),
                icon: "bubble.left.and.text.bubble.right",
                badge: anyBtwStreaming ? OrbitL10n.tr("Live") : nil,
                badgePositive: anyBtwStreaming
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
            LaunchpadTile(
                id: "board",
                title: OrbitL10n.tr("Mission Board"),
                subtitle: OrbitL10n.tr("Shared BOARD.md & peers"),
                icon: "rectangle.3.group",
                badge: board.map { "r\($0.revision)" },
                badgePositive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.board, title: OrbitL10n.tr("Board"), store: store)
            },
            LaunchpadTile(
                id: "artifacts",
                title: OrbitL10n.tr("Artifacts"),
                subtitle: OrbitL10n.tr("MCP Apps, SVG & previews"),
                icon: "sparkles.rectangle.stack",
                badge: artifacts.isEmpty ? nil : "\(artifacts.count)",
                badgePositive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.artifacts, title: OrbitL10n.tr("Artifacts"), store: store)
            },
            LaunchpadTile(
                id: "browser",
                title: OrbitL10n.tr("Browser"),
                subtitle: OrbitL10n.tr("Preview & live CDP"),
                icon: "globe",
                badge: liveEndpoint?.badge,
                badgePositive: liveEndpoint != nil
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: liveEndpoint?.url, store: store)
            },
            LaunchpadTile(
                id: "overview",
                title: OrbitL10n.tr("Overview"),
                subtitle: OrbitL10n.tr("Session metadata & diffs"),
                icon: "list.bullet",
                badge: review?.branch,
                badgePositive: false
            ) {
                onDismissLaunchpad()
                scope.openInspectorTab(.overview, title: OrbitL10n.tr("Overview"), store: store)
            },
        ]

        // Only expose Scripts tile when workspace scripts actually exist!
        if !scripts.isEmpty {
            tiles.append(
                LaunchpadTile(
                    id: "scripts",
                    title: OrbitL10n.tr("Services"),
                    subtitle: OrbitL10n.tr("Dev servers & tunnels"),
                    icon: "play.square.stack",
                    badge: "\(runningScripts.count)/\(scripts.count)",
                    badgePositive: !runningScripts.isEmpty
                ) {
                    onDismissLaunchpad()
                    scope.openInspectorTab(.scripts, title: OrbitL10n.tr("Services"), store: store)
                }
            )
        }

        tiles.append(
            LaunchpadTile(
                id: "quickOpen",
                title: OrbitL10n.tr("Quick Open"),
                subtitle: OrbitL10n.tr("Jump to file or :line"),
                icon: "doc.text.magnifyingglass",
                badge: "⌘P",
                badgePositive: false
            ) {
                NSApp.sendAction(#selector(OrbitMacAppDelegate.openQuickOpenAction(_:)), to: nil, from: nil)
            }
        )

        return tiles
    }

    private func omniboxSelectableCount(
        trimmed: String,
        detectedUrl: String?,
        btwQuestion: String?,
        matchedFiles: [String],
        filteredTiles: [LaunchpadTile]
    ) -> Int {
        guard !trimmed.isEmpty else { return filteredTiles.count }
        var count = 0
        if btwQuestion != nil || detectedUrl != nil { count += 1 }
        count += min(matchedFiles.count, 12)
        count += filteredTiles.count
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
        filteredTiles: [LaunchpadTile],
        scope: OrbitInspectorTabScopeContext
    ) {
        if !trimmed.isEmpty {
            var cursor = selectedResultIndex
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
            let visibleFiles = Array(matchedFiles.prefix(12))
            if cursor >= 0 && cursor < visibleFiles.count {
                onDismissLaunchpad()
                scope.openFileAtLocation(path: visibleFiles[cursor], store: store)
                return
            }
            cursor -= visibleFiles.count
            if cursor >= 0 && cursor < filteredTiles.count {
                filteredTiles[cursor].action()
                return
            }
        }
        if let btwQuestion, !btwQuestion.isEmpty {
            dispatchBtw(btwQuestion, scope: scope)
        } else if let detectedUrl {
            openBrowser(url: detectedUrl, scope: scope)
        } else if let firstFile = matchedFiles.first {
            onDismissLaunchpad()
            scope.openFileAtLocation(path: firstFile, store: store)
        } else if let firstTile = filteredTiles.first {
            firstTile.action()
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

// MARK: - Inline Workspace Scripts Section inside Launchpad (`0pt` when 0 scripts exist)

private struct WorkspaceScriptsSection: View {
    @Bindable var store: OrbitMacAppStore
    let scripts: [FfiWorkspaceScriptInfo]
    let scope: OrbitInspectorTabScopeContext
    let palette: OrbitPalette
    let onOpenBrowser: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.tr("Workspace Services"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button(OrbitL10n.tr("Manage")) {
                    scope.openInspectorTab(.scripts, title: OrbitL10n.tr("Services"), store: store)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
            }

            VStack(spacing: 4) {
                ForEach(scripts, id: \.name) { script in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(
                                script.status == .running
                                    ? palette.direct
                                    : (script.status == .failed ? palette.danger : palette.fgFaint)
                            )
                            .frame(width: 6, height: 6)

                        Text(script.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if let port = script.port {
                            Text(":\(port)")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgMuted)
                        }

                        Spacer(minLength: 4)

                        if script.status == .running,
                           let url = script.proxyUrl ?? script.port.map({ "http://127.0.0.1:\($0)" }) {
                            Button(OrbitL10n.tr("Preview")) {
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
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }

                        Button(script.status == .running ? OrbitL10n.tr("Stop") : OrbitL10n.tr("Start")) {
                            if script.status == .running {
                                store.stopWorkspaceScript(
                                    name: script.name,
                                    hostId: scope.hostId,
                                    workspaceId: scope.workspaceId
                                )
                            } else {
                                store.startWorkspaceScript(
                                    name: script.name,
                                    hostId: scope.hostId,
                                    workspaceId: scope.workspaceId
                                )
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                }
            }
        }
    }
}

// MARK: - Conditional Inspector Header Services & Plugins Popovers (`0pt` when empty!)

struct OrbitInspectorServicesHeaderButton: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.orbitPalette) private var palette
    @State private var showServicesPopover: Bool = false

    private var activeScripts: [FfiWorkspaceScriptInfo] {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: store.sidePanel.activeTab, store: store)
        if let wsId = scope.workspaceId, !wsId.isEmpty {
            let scoped = store.workspaceScripts(hostId: scope.hostId, workspaceId: wsId)
            if !scoped.isEmpty { return scoped }
        }
        return store.activeWorkspaceScripts
    }

    var body: some View {
        let scripts = activeScripts
        // Strictly conditional: 0pt when 0 workspace scripts exist (matching Tauri!)
        if !scripts.isEmpty {
            let runningCount = scripts.filter { $0.status == .running }.count
            Button {
                showServicesPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(runningCount > 0 ? palette.direct : palette.fgFaint)
                        .frame(width: 6, height: 6)
                    Text("\(runningCount)/\(scripts.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(runningCount > 0 ? palette.fgPrimary : palette.fgMuted)
                }
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(
                    showServicesPopover ? palette.activeRowFill : palette.subtleFill,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Workspace Services"))
            .popover(isPresented: $showServicesPopover, arrowEdge: .bottom) {
                OrbitMacInspectorServicesPopover(
                    store: store,
                    preferences: preferences,
                    scripts: scripts
                ) {
                    showServicesPopover = false
                }
            }
        }
    }
}

struct OrbitInspectorPluginsHeaderButton: View {
    @Bindable var store: OrbitMacAppStore
    @Environment(\.orbitPalette) private var palette
    @State private var showPluginsPopover: Bool = false

    var body: some View {
        let hasUiPlugins = store.installedPlugins.contains { plugin in
            plugin.enabled && plugin.manifest.uiSlots.contains(where: {
                $0.slot == .sidePanelTab || $0.slot == .stageCard
            })
        }
        if hasUiPlugins {
            OrbitInspectorIconButton(
                systemName: "puzzlepiece.extension",
                palette: palette,
                isActive: showPluginsPopover,
                size: 22,
                iconSize: 11,
                tooltip: OrbitL10n.tr("Workspace Plugins")
            ) {
                showPluginsPopover.toggle()
            }
            .popover(isPresented: $showPluginsPopover, arrowEdge: .bottom) {
                OrbitMacWorkspacePluginsPopover(store: store)
            }
        }
    }
}

private struct OrbitMacInspectorServicesPopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let scripts: [FfiWorkspaceScriptInfo]
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = OrbitInspectorTabScopeContext.resolve(tab: store.sidePanel.activeTab, store: store)

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(OrbitL10n.tr("Workspace Services"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(OrbitL10n.tr("Open Tab")) {
                    onDismiss()
                    scope.openInspectorTab(.scripts, title: OrbitL10n.tr("Services"), store: store)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
            }

            OrbitMacHairline()

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(scripts, id: \.name) { script in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(statusColor(script.status, palette: palette))
                                    .frame(width: 6, height: 6)
                                Text(script.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                if let port = script.port {
                                    Text(":\(port)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(palette.subtleFill, in: Capsule())
                                }
                                Spacer(minLength: 4)
                                if let tid = script.terminalId, !tid.isEmpty {
                                    Button(OrbitL10n.tr("Logs")) {
                                        onDismiss()
                                        scope.openInspectorTab(.terminal, title: script.name, targetId: tid, store: store)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                                Button(script.status == .running ? OrbitL10n.tr("Stop") : OrbitL10n.tr("Start")) {
                                    if script.status == .running {
                                        store.stopWorkspaceScript(
                                            name: script.name,
                                            hostId: scope.hostId,
                                            workspaceId: scope.workspaceId
                                        )
                                    } else {
                                        store.startWorkspaceScript(
                                            name: script.name,
                                            hostId: scope.hostId,
                                            workspaceId: scope.workspaceId
                                        )
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }

                            if script.status == .running,
                               let targetUrl = script.proxyUrl ?? script.port.map({ "http://127.0.0.1:\($0)" }) {
                                HStack(spacing: 6) {
                                    Button {
                                        openServiceUrl(script: script, fallbackUrl: targetUrl, scope: scope)
                                    } label: {
                                        Label(targetUrl, systemImage: scope.isLocalHost ? "globe" : "lock.shield")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.plain)
                                    Spacer()
                                    OrbitInspectorIconButton(
                                        systemName: "doc.on.doc",
                                        palette: palette,
                                        size: 20,
                                        iconSize: 10,
                                        tooltip: OrbitL10n.tr("Copy URL")
                                    ) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(targetUrl, forType: .string)
                                        store.showToast(OrbitL10n.tr("Copied service URL"), style: .info)
                                    }
                                }
                            } else {
                                Text(script.command)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                            }

                            if let err = script.lastError, !err.isEmpty {
                                Text(err)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.danger)
                                    .lineLimit(2)
                            }
                        }
                        .padding(8)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
    }

    private func statusColor(_ status: FfiWorkspaceScriptStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .running: return palette.direct
        case .failed: return palette.danger
        case .stopped: return palette.fgFaint
        }
    }

    private func openServiceUrl(
        script: FfiWorkspaceScriptInfo,
        fallbackUrl: String,
        scope: OrbitInspectorTabScopeContext
    ) {
        onDismiss()
        if !scope.isLocalHost, !scope.hostId.isEmpty, let port = script.port {
            Task { @MainActor in
                let proxyHost = script.proxyUrl.flatMap { URL(string: $0)?.host }
                if let tunneled = await store.openRemotePreviewTunnel(
                    hostId: scope.hostId,
                    port: port,
                    proxyHost: proxyHost
                ) {
                    scope.openInspectorTab(.browser, title: script.name, targetId: tunneled, store: store)
                }
            }
        } else {
            scope.openInspectorTab(.browser, title: script.name, targetId: fallbackUrl, store: store)
        }
    }
}

// MARK: - Subtle Launchpad Hover Row/Tile Primitive

private struct OrbitLaunchpadHoverButton<Label: View>: View {
    let isHighlighted: Bool
    let cornerRadius: CGFloat
    let palette: OrbitPalette
    var onHoverChanged: ((Bool) -> Void)? = nil
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            label()
                .background(
                    isHighlighted
                        ? palette.activeRowFill
                        : (isHovered ? palette.subtleFill : palette.elevated),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            isHighlighted || isHovered ? palette.borderStrong : palette.hairline,
                            lineWidth: 0.5
                        )
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            onHoverChanged?(hovering)
        }
    }
}
