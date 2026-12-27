import Foundation
import SwiftUI
import UIKit

// MARK: - Workspace CWD, Permissions, Responsive Geometry, Git Diff & Tap-to-Quote

extension OrbitIosStore {

    public func inspectGitDiff(inCwd cwd: String, hostId: String? = nil) {
        let targetHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hid = targetHost, !hid.isEmpty, hid != selectedHostId {
            switchSelectedHostAtomicallyForNavigation(hid, targetCwd: cwd)
        }
        isDrawerOpen = false
        if !cwd.isEmpty {
            updateActiveWorkspaceCwd(cwd)
        }
        hapticLight()
        openGitDiff()
    }

    public func copyPathToClipboard(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        refreshPasteboardAvailability()
        hapticLight()
        showToast(OrbitL10n.tr("Copied path"))
    }

    public func setDraftUseWorktree(_ useWorktree: Bool) {
        draftUseWorktree = useWorktree
        UserDefaults.standard.set(useWorktree, forKey: Self.draftUseWorktreeDefaultsKey)
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(defaultUseWorktree: useWorktree))
        hapticLight()
    }

    public func selectWorkspaceDirectory(_ cwd: String, hostId: String? = nil) {
        let clean = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let targetHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hid = targetHost, !hid.isEmpty, hid != selectedHostId {
            switchSelectedHostAtomicallyForNavigation(hid, targetCwd: clean)
        }
        if isDraftNewSession {
            saveCurrentComposerDraft()
            flushPersistedComposerDraftsNow()
        }
        updateActiveWorkspaceCwd(clean)
        if isDraftNewSession {
            restoreComposerDraftForCurrentScope()
            hydrateRemoteSyncedComposerDraft(hostId: selectedHostId, agentId: nil)
        }
        hapticLight()
    }

    @discardableResult
    func updateActiveWorkspaceCwd(_ cwd: String, deferNetworkRefresh: Bool = false) -> Bool {
        guard !cwd.isEmpty else { return false }
        let changed = !OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd)
        if activeCwd != cwd {
            activeCwd = cwd
        }
        if changed && draftWorktreeRepoPath != nil {
            draftWorktreeRepoPath = nil
        }
        guard changed, let hid = selectedHostId, core != nil else { return false }
        let loadGitNow = isPadDiffInspectorVisible || activeSheet?.isGitDiff == true
        let loadFilesNow = (isPadDiffInspectorVisible && padInspectorTab == .files)
            || activeSheet?.isWorkspaceFiles == true
        if !loadGitNow { isGitReviewStale = true }
        if !loadFilesNow { isWorkspaceFilesStale = true }
        if deferNetworkRefresh {
            return true
        }
        dispatchWorkspaceCwdRefresh(hostId: hid, cwd: cwd)
        return false
    }

    func dispatchWorkspaceCwdRefresh(hostId hid: String, cwd: String) {
        guard let core else { return }
        let staged = gitStagedMode
        let dirs = activeExtraDirs
        let loadGitNow = isPadDiffInspectorVisible || activeSheet?.isGitDiff == true
        let loadFilesNow = (isPadDiffInspectorVisible && padInspectorTab == .files)
            || activeSheet?.isWorkspaceFiles == true
        coreReadQueue.async { [weak self] in
            core.fetchGitStatus(hostId: hid, cwd: cwd)
            core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: staged)
            core.fetchWorkspaceFiles(hostId: hid, cwd: cwd)
            core.requestGitReposInspection(hostId: hid, path: cwd, extraDirs: dirs)
            let nextReview = loadGitNow ? core.gitReview(hostId: hid, cwd: cwd, path: nil) : nil
            let nextFiles = loadFilesNow ? core.workspaceFiles(hostId: hid, cwd: cwd) : nil
            Task { @MainActor [weak self] in
                guard let self, self.core === core, self.selectedHostId == hid,
                      OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                if let nextReview {
                    self.applyGitReviewSnapshot(nextReview)
                }
                if let nextFiles {
                    self.applyWorkspaceFiles(nextFiles, hostId: hid, cwd: cwd)
                }
                self.refreshSidebar()
            }
        }
    }

    // MARK: - Tool Step Descriptor & Approvals / Questions

    public func describeTool(_ item: FfiTimelineItem, cwd: String? = nil) -> FfiToolStepDescriptor? {
        if case let .toolCall(_, _, _, _, _, _, _, stepDescriptor, _, _) = item,
           let precomputed = stepDescriptor {
            return precomputed
        }
        let effectiveCwd: String
        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effectiveCwd = cwd
        } else {
            effectiveCwd = activeCwd
        }
        return core?.describeToolItem(item: item, cwd: effectiveCwd)
    }

    public func resolvePermission(
        hostId: String? = nil,
        agentId: String? = nil,
        requestId: String,
        decision: String,
        onComplete: ((Bool, String?) -> Void)? = nil
    ) {
        if requestId.hasPrefix("demo-perm-") {
            demoPendingPermissions.removeAll { item in
                if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item {
                    return rid == requestId
                }
                return false
            }
            hapticMedium()
            showToast(OrbitL10n.fmt("Decision: %@", OrbitFormatters.decisionLabel(decision)))
            onComplete?(true, nil)
            return
        }
        let resolvedHost = (hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? hostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        let resolvedAgent = (agentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? agentId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedAgentId
        guard let hid = resolvedHost, let aid = resolvedAgent, let core else {
            onComplete?(false, "Host or conversation is no longer active.")
            return
        }
        hapticMedium()
        coreWriteQueue.async { [weak self] in
            core.resolvePermission(
                hostId: hid,
                agentId: aid,
                permissionRequestId: requestId,
                decision: decision
            )
            Task { @MainActor [weak self] in
                guard let self, self.core === core else {
                    onComplete?(false, nil)
                    return
                }
                self.reloadAgentStage(hostId: hid, agentId: aid)
                self.timelineChangedSubject.send((hostId: hid, agentId: aid))
                self.refreshGlobalPendingDecisions()
                onComplete?(true, nil)
            }
        }
    }

    public func answerQuestion(
        hostId: String? = nil,
        agentId: String? = nil,
        requestId: String,
        answers: [[String]],
        onComplete: ((Bool, String?) -> Void)? = nil
    ) {
        if requestId.hasPrefix("demo-question-") {
            demoPendingQuestions.removeAll { item in
                if case let .questionRequest(_, rid, _, _, _) = item {
                    return rid == requestId
                }
                return false
            }
            hapticMedium()
            showToast(OrbitL10n.tr("Submitted response"))
            onComplete?(true, nil)
            return
        }
        let resolvedHost = (hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? hostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        let resolvedAgent = (agentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? agentId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedAgentId
        guard let hid = resolvedHost, let aid = resolvedAgent, let core else {
            onComplete?(false, "Host or conversation is no longer active.")
            return
        }
        hapticMedium()
        coreWriteQueue.async { [weak self] in
            core.answerQuestion(
                hostId: hid,
                agentId: aid,
                questionRequestId: requestId,
                answers: answers
            )
            Task { @MainActor [weak self] in
                guard let self, self.core === core else {
                    onComplete?(false, nil)
                    return
                }
                self.reloadAgentStage(hostId: hid, agentId: aid)
                self.timelineChangedSubject.send((hostId: hid, agentId: aid))
                self.refreshGlobalPendingDecisions()
                onComplete?(true, nil)
            }
        }
    }

    // MARK: - Responsive Geometry, Git Diff & Tap-to-Quote

    public func togglePadSidebarCollapsed() {
        isPadSidebarCollapsed.toggle()
        if canShowInlineDiffInspector && isInspectorSheetDestination(activeSheet) {
            promoteActiveSheetToInlineInspector()
        }
    }

    public func updateContainerWidth(_ width: CGFloat) {
        guard width > 0 else { return }
        let estimatedHeight: Double = resolvedViewportLayout.layoutClass == .compactLandscape
            ? 420
            : max(Double(width), 852)
        updateViewportGeometry(
            OrbitViewportGeometry(
                width: Double(width),
                height: estimatedHeight,
                horizontalSizeClass: width >= 580 ? .regular : .compact,
                verticalSizeClass: estimatedHeight >= 540 ? .regular : .compact
            )
        )
    }

    public func updateViewportGeometry(_ geometry: OrbitViewportGeometry) {
        guard geometry.width > 0 else { return }
        let width = CGFloat(geometry.width)
        if abs(containerWidth - width) > 0.5 {
            containerWidth = width
        }

        let previousLayout = resolvedViewportLayout
        let nextLayout = OrbitViewportLayoutClassifier.classify(geometry)
        let layoutChanged = nextLayout != previousLayout
        if layoutChanged {
            resolvedViewportLayout = nextLayout
        }

        if let hid = selectedHostId, let aid = selectedAgentId, !isDraftNewSession {
            sidePanelScopeStore.setActiveScope(hostId: hid, agentId: aid)
        }

        maybeOpenPendingLaunchPadDiff()

        let hasOpenSheetInspector = isInspectorSheetDestination(activeSheet)
            || pendingSheetDestinations.contains(where: { isInspectorSheetDestination($0) })
            || subagentInspectorTarget != nil
        let hasOpenInlineInspector = isPadDiffInspectorVisible || inlineSubagentInspectorTarget != nil
        if let transition = OrbitViewportLayoutClassifier.resolveInspectorTransition(
            from: previousLayout,
            to: nextLayout,
            hasOpenInspector: hasOpenSheetInspector || hasOpenInlineInspector
        ), transition.didChangePresentation {
            handleInspectorPresentationTransition(to: transition.presentation)
        } else if canShowInlineDiffInspector && activeSheet?.isGitDiff == true && !explicitDiffSheetRequested {
            promoteActiveSheetToInlineInspector()
        }
    }

    public func openSubagentInspector(_ target: OrbitSubagentInspectorTarget) {
        if canShowInlineDiffInspector {
            promoteSubagentToInlineInspector(target)
        } else {
            inlineSubagentInspectorTarget = nil
            subagentInspectorTarget = target
        }
    }

    public func promoteSubagentToInlineInspector(_ target: OrbitSubagentInspectorTarget) {
        inlineSubagentInspectorTarget = target
        padInspectorTab = .subagent
        syncSidePanelScopeOpenTab(.subagent, title: target.title, targetId: target.id)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            isPadDiffInspectorVisible = true
        }
    }

    public func closeInlineInspector() {
        isPadDiffInspectorVisible = false
        inlineSubagentInspectorTarget = nil
        if let scope = activeSessionScopeKey {
            sidePanelScopeStore.setOpen(false, in: scope)
        }
    }

    public func syncSidePanelScopeOpenTab(_ tab: OrbitPadInspectorTab, title: String? = nil, targetId: String? = nil) {
        guard let scope = activeSessionScopeKey else { return }
        sidePanelScopeStore.setActiveScope(hostId: scope.hostId, agentId: scope.agentId)
        let tabId = targetId.map { "\(tab.rawValue):\($0)" } ?? tab.rawValue
        sidePanelScopeStore.openTab(
            OrbitSidePanelTab(
                id: tabId,
                kind: tab.sidePanelKind,
                title: title ?? tab.label,
                targetId: targetId
            ),
            in: scope
        )
    }

    var activeSessionScopeKey: OrbitSessionScopeKey? {
        guard !isDraftNewSession, let hid = selectedHostId, let aid = selectedAgentId else { return nil }
        let key = OrbitSessionScopeKey(hostId: hid, agentId: aid)
        return key.isValid ? key : nil
    }

    func isInspectorSheetDestination(_ destination: OrbitSheetDestination?) -> Bool {
        guard let destination else { return false }
        switch destination {
        case .gitDiff:
            return !explicitDiffSheetRequested
        case .sessionOverview, .workspaceFiles, .sideQuestion:
            return true
        case let .workspaceBoard(workspaceId, hostId):
            let resolvedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveHost = (resolvedHost?.isEmpty == false) ? resolvedHost : selectedHostId
            return effectiveHost == selectedHostId && activeWorkspace?.workspaceId == workspaceId
        default:
            return false
        }
    }

    func handleInspectorPresentationTransition(to mode: OrbitInspectorPresentationMode) {
        switch mode {
        case .inlineBookPane, .inlineSplitInspector:
            guard canShowInlineDiffInspector else { return }
            if let subagent = subagentInspectorTarget {
                subagentInspectorTarget = nil
                promoteSubagentToInlineInspector(subagent)
            } else if isInspectorSheetDestination(activeSheet) {
                promoteActiveSheetToInlineInspector()
            } else if let idx = pendingSheetDestinations.firstIndex(where: { isInspectorSheetDestination($0) }) {
                let queued = pendingSheetDestinations.remove(at: idx)
                promoteDestinationToInlineInspector(queued)
            }
        case .sheet:
            guard isPadDiffInspectorVisible || inlineSubagentInspectorTarget != nil else { return }
            let activeTab = padInspectorTab
            let inlineSubagent = inlineSubagentInspectorTarget
            isPadDiffInspectorVisible = false
            inlineSubagentInspectorTarget = nil
            switch activeTab {
            case .subagent:
                if let inlineSubagent {
                    subagentInspectorTarget = inlineSubagent
                }
            case .diff:
                presentSheetSafely(.gitDiff(hostId: selectedHostId, rootCwd: activeCwd))
            case .overview:
                presentSheetSafely(.sessionOverview)
            case .files:
                presentSheetSafely(.workspaceFiles(initialPath: activeWorkspaceFilePath, hostId: selectedHostId, rootCwd: activeCwd))
            case .board:
                if let wsId = activeWorkspace?.workspaceId {
                    presentSheetSafely(.workspaceBoard(workspaceId: wsId, hostId: selectedHostId))
                } else {
                    presentSheetSafely(.sessionOverview)
                }
            case .sideQuestion:
                presentSheetSafely(.sideQuestion)
            }
        }
    }

    func promoteActiveSheetToInlineInspector() {
        guard let sheet = activeSheet, isInspectorSheetDestination(sheet) else { return }
        activeSheet = nil
        promoteDestinationToInlineInspector(sheet)
    }

    func promoteDestinationToInlineInspector(_ sheet: OrbitSheetDestination) {
        switch sheet {
        case .gitDiff:
            padInspectorTab = .diff
            syncSidePanelScopeOpenTab(.diff)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        case .sessionOverview:
            padInspectorTab = .overview
            syncSidePanelScopeOpenTab(.overview)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        case .workspaceFiles:
            padInspectorTab = .files
            syncSidePanelScopeOpenTab(.files, targetId: activeWorkspaceFilePath)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        case let .workspaceBoard(workspaceId, hostId):
            let resolvedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveHost = (resolvedHost?.isEmpty == false) ? resolvedHost : selectedHostId
            guard effectiveHost == selectedHostId && activeWorkspace?.workspaceId == workspaceId else { return }
            padInspectorTab = .board
            syncSidePanelScopeOpenTab(.board, targetId: workspaceId)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        case .sideQuestion:
            padInspectorTab = .sideQuestion
            syncSidePanelScopeOpenTab(.sideQuestion)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        default:
            break
        }
    }

    func maybeOpenPendingLaunchPadDiff() {
        guard pendingLaunchPadDiff, canShowInlineDiffInspector || containerWidth > 0,
              !hosts.isEmpty, selectedHostId != nil,
              selectedAgentId != nil || !OrbitPathLogic.areCanonicalPathsEqual(activeCwd, "~"),
              !OrbitPathLogic.normalizePath(activeCwd).isEmpty else { return }
        if selectedAgentId != nil, activeAgent == nil { return }
        if selectedAgentId == nil, pendingRestoreAgentId != nil { return }
        #if DEBUG
        if debugSelectAgentId != nil || (autoSelectLatestAgentOnLoad && selectedAgentId == nil
            && selectedHostDetail == nil) { return }
        #endif
        pendingLaunchPadDiff = false
        openGitDiff()
    }

    public func openGitDiff(
        focusFilePath: String? = nil,
        preferSheet: Bool = false,
        hostId: String? = nil,
        rootCwd: String? = nil
    ) {
        let explicitHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicitHost?.isEmpty == false) ? explicitHost : selectedHostId
        let explicitCwd = rootCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCwd = (explicitCwd?.isEmpty == false) ? explicitCwd! : activeCwd
        let matchesSelectedScope = (resolvedHost == nil || resolvedHost == selectedHostId)
            && OrbitPathLogic.areCanonicalPathsEqual(resolvedCwd, activeCwd)

        jumpToDiffFilePath = focusFilePath
        if !preferSheet {
            explicitDiffSheetRequested = false
        }
        if matchesSelectedScope {
            refreshGitReview()
        }
        if matchesSelectedScope && !preferSheet && canShowInlineDiffInspector {
            if activeSheet?.isGitDiff == true {
                activeSheet = nil
            }
            padInspectorTab = .diff
            syncSidePanelScopeOpenTab(.diff, targetId: focusFilePath)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            if matchesSelectedScope {
                isPadDiffInspectorVisible = false
            }
            presentSheetSafely(.gitDiff(hostId: resolvedHost, rootCwd: resolvedCwd))
        }
    }

    public func reconnectHost(_ hostId: String) {
        let name = hosts.first(where: { $0.hostId == hostId })?.displayName ?? "host"
        if let core {
            coreWriteQueue.async {
                core.connectHost(hostId: hostId)
                core.refreshHost(hostId: hostId)
                core.refreshQuotas(hostId: hostId)
            }
        }
        reloadFleet()
        if selectedHostId == hostId {
            reloadHostDetail(hostId)
        }
        hapticLight()
        showToast(OrbitL10n.fmt("Reconnecting to %@…", name))
    }

    public func reconnectActiveHost() {
        guard let hid = selectedHostId else { return }
        reconnectHost(hid)
    }

    public func copyAssistantReply(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        refreshPasteboardAvailability()
        hapticLight()
        showToast(OrbitL10n.tr("Copied response"))
    }

    public func quoteAssistantReply(turnKey: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let previewSource = trimmed.prefix(512)
        var firstLine = ""
        for rawLine in previewSource.split(separator: "\n", omittingEmptySubsequences: false) {
            var s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            while s.hasPrefix("#") {
                s.removeFirst()
            }
            s = s.trimmingCharacters(in: .whitespaces)
            let stripped = String(s.unicodeScalars.filter { scalar in
                scalar != "*" && scalar != "`" && scalar != "_"
            }).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                firstLine = stripped
                break
            }
        }
        if firstLine.isEmpty {
            firstLine = "Assistant reply"
        }
        let shortPreview = firstLine.count > 28 ? String(firstLine.prefix(28)) + "…" : firstLine
        let chipLabel = "\"\(shortPreview)\""
        let excerpt = trimmed.count > 800 ? String(trimmed.prefix(800)) + "…" : trimmed
        let uniqueId = OrbitComposerLogic.nextUniqueQuoteId(
            existingIds: attachedContexts.map(\.id),
            baseTurnKey: turnKey
        )
        let item = ComposerContextItem.assistantQuote(id: uniqueId, label: chipLabel, excerpt: excerpt)
        attachedContexts.append(item)
        requestComposerFocus()
        hapticLight()
        showToast(OrbitL10n.tr("Quoted into composer"))
    }

    public func pullToRefreshStage() async {
        hapticLight()
        reloadFleet()
        if let hid = selectedHostId {
            let aid = selectedAgentId
            let hostState = connectionState(forHostId: hid)
            let shouldConnect = OrbitFormatters.shouldConnectHostOnRefresh(hostState)
            let isOnline = hostState.map(OrbitFormatters.isHostOnline) ?? false
            if let core {
                coreWriteQueue.async {
                    if shouldConnect {
                        core.connectHost(hostId: hid)
                    } else if isOnline {
                        core.refreshHost(hostId: hid)
                        if let aid {
                            core.openAgentTimeline(hostId: hid, agentId: aid)
                        }
                    }
                }
            }
            if isOnline {
                refreshGitReview()
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            reloadHostDetail(hid)
            if let aid {
                reloadAgentStage(hostId: hid, agentId: aid)
            }
        }
    }

    func gitDiffCacheKey(hostId: String, cwd: String) -> String {
        "\(hostId)::\(OrbitPathLogic.normalizePath(cwd))"
    }

    func applyGitReviewSnapshot(_ snapshot: FfiGitReview, stagedHint: Bool? = nil) {
        var previous = gitReview
        previous?.revision = snapshot.revision
        previous?.diffRevision = snapshot.diffRevision
        previous?.statusRevision = snapshot.statusRevision
        if previous != snapshot {
            gitReview = snapshot
        }
        let cacheKey = gitDiffCacheKey(hostId: snapshot.hostId, cwd: snapshot.cwd)
        let isStaged = stagedHint ?? gitStagedMode
        var filesToCache: [FfiDiffFile]?
        if !snapshot.diffFiles.isEmpty {
            filesToCache = snapshot.diffFiles
        } else if snapshot.rawDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if isStaged && !snapshot.changedFiles.contains(where: { $0.staged })
                || !isStaged && !snapshot.changedFiles.contains(where: { !$0.staged && !$0.untracked }) {
                filesToCache = []
            }
        }
        guard let filesToCache else { return }
        var staged = gitStagedDiffCache
        var unstaged = gitUnstagedDiffCache
        if isStaged { staged[cacheKey] = filesToCache }
        else { unstaged[cacheKey] = filesToCache }
        gitDiffRecency.removeAll { $0 == cacheKey }
        gitDiffRecency.append(cacheKey)
        if gitDiffRecency.count > 16 {
            let oldest = gitDiffRecency.removeFirst()
            staged.removeValue(forKey: oldest)
            unstaged.removeValue(forKey: oldest)
        }
        if gitStagedDiffCache != staged { gitStagedDiffCache = staged }
        if gitUnstagedDiffCache != unstaged { gitUnstagedDiffCache = unstaged }
    }

    /// Merges staged, unstaged, and untracked changes accurately per `OrbitGitReviewScope`.
    public func effectiveGitDiffFiles(for scope: OrbitGitReviewScope) -> [FfiDiffFile] {
        guard let review = activeScopedGitReview else {
            if scope != .staged,
               selectedAgentId != nil,
               agentStageHostId == selectedHostId,
               let sessionDiffs = agentStage?.sessionTurnDiffs,
               !sessionDiffs.isEmpty {
                return sessionDiffs
            }
            return []
        }
        let key = gitDiffCacheKey(hostId: review.hostId, cwd: review.cwd)
        let stagedFiles = gitStagedDiffCache[key] ?? (gitStagedMode ? review.diffFiles : [])
        let unstagedFiles = gitUnstagedDiffCache[key] ?? (!gitStagedMode ? review.diffFiles : [])

        func syntheticEntry(for entry: FfiGitFileEntry) -> FfiDiffFile {
            let label = entry.untracked ? "Untracked file — stage or open in Files to preview" : "Changed file (\(entry.status))"
            return FfiDiffFile(
                path: entry.path,
                additions: entry.untracked ? 1 : 0,
                deletions: 0,
                lines: [
                    FfiDiffLine(
                        kind: .hunkHeader,
                        oldLine: nil,
                        newLine: nil,
                        content: label
                    )
                ]
            )
        }

        switch scope {
        case .staged:
            var seen = Set(stagedFiles.map(\.path))
            var merged = stagedFiles
            for entry in review.changedFiles where entry.staged && !seen.contains(entry.path) {
                seen.insert(entry.path)
                merged.append(syntheticEntry(for: entry))
            }
            return merged
        case .workingTree:
            var seen = Set(unstagedFiles.map(\.path))
            var merged = unstagedFiles
            for entry in review.changedFiles where (!entry.staged || entry.untracked) && !seen.contains(entry.path) {
                seen.insert(entry.path)
                merged.append(syntheticEntry(for: entry))
            }
            return merged
        case .all:
            var mergedByPath: [String: FfiDiffFile] = [:]
            var orderedPaths: [String] = []
            for file in unstagedFiles {
                mergedByPath[file.path] = file
                orderedPaths.append(file.path)
            }
            for file in stagedFiles {
                if let existing = mergedByPath[file.path] {
                    mergedByPath[file.path] = FfiDiffFile(
                        path: file.path,
                        additions: existing.additions + file.additions,
                        deletions: existing.deletions + file.deletions,
                        lines: existing.lines + file.lines
                    )
                } else {
                    mergedByPath[file.path] = file
                    orderedPaths.append(file.path)
                }
            }
            for entry in review.changedFiles where mergedByPath[entry.path] == nil {
                mergedByPath[entry.path] = syntheticEntry(for: entry)
                orderedPaths.append(entry.path)
            }
            let out = orderedPaths.compactMap { mergedByPath[$0] }
            if out.isEmpty, let sessionDiffs = agentStage?.sessionTurnDiffs, !sessionDiffs.isEmpty {
                return sessionDiffs
            }
            return out
        }
    }

    public func pullToRefreshGitDiff() async {
        hapticLight()
        if let hid = selectedHostId {
            let hostState = connectionState(forHostId: hid)
            if OrbitFormatters.shouldConnectHostOnRefresh(hostState) {
                if let core {
                    coreWriteQueue.async {
                        core.connectHost(hostId: hid)
                    }
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                if hosts.contains(where: { $0.hostId == hid }) {
                    reloadHostDetail(hid)
                }
                return
            }
            if let hostState, !OrbitFormatters.isHostOnline(hostState) {
                return
            }
        }
        refreshGitReview()
        try? await Task.sleep(nanoseconds: 250_000_000)
        if let hid = selectedHostId, let core {
            let cwd = activeCwd
            let isStaged = gitStagedMode
            let hostEpoch = hostSelectionEpoch
            coreReadQueue.async { [weak self] in
                let nextReview = core.gitReview(hostId: hid, cwd: cwd, path: nil)
                Task { @MainActor [weak self] in
                    guard let self,
                          self.core === core,
                          self.hostSelectionEpoch == hostEpoch,
                          self.selectedHostId == hid,
                          OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                    self.applyGitReviewSnapshot(nextReview, stagedHint: isStaged)
                }
            }
        }
    }

    public func setGitStagedFilter(_ staged: Bool) {
        gitStagedMode = staged
        refreshGitReview()
        hapticLight()
    }

    public func refreshGitReview() {
        guard let hid = selectedHostId, let core else { return }
        isGitReviewStale = false
        let cwd = activeCwd
        let scope = gitReviewScope
        let stagedFlag = gitStagedMode
        coreReadQueue.async { [weak self] in
            core.fetchGitStatus(hostId: hid, cwd: cwd)
            if scope == .all {
                // Fetch staged diff first to populate staged cache, then unstaged so workingTree stays warm
                core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: true)
                let stagedReview = core.gitReview(hostId: hid, cwd: cwd, path: nil)
                core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: false)
                let unstagedReview = core.gitReview(hostId: hid, cwd: cwd, path: nil)
                Task { @MainActor [weak self] in
                    guard let self, self.core === core, self.selectedHostId == hid,
                          OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                    self.applyGitReviewSnapshot(stagedReview, stagedHint: true)
                    self.applyGitReviewSnapshot(unstagedReview, stagedHint: false)
                }
            } else {
                core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: stagedFlag)
                let nextReview = core.gitReview(hostId: hid, cwd: cwd, path: nil)
                Task { @MainActor [weak self] in
                    guard let self, self.core === core, self.selectedHostId == hid,
                          OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                    self.applyGitReviewSnapshot(nextReview, stagedHint: stagedFlag)
                }
            }
        }
    }

    public func quoteDiffLine(path: String, line: FfiDiffLine) {
        let lineNo = line.newLine ?? line.oldLine
        let snippetId = "\(path):\(lineNo ?? 0):\(line.content.hashValue)"
        guard !quotedDiffSnippets.contains(where: { $0.id == snippetId }) else {
            showToast(OrbitL10n.tr("Line already quoted"))
            return
        }
        let snippet = QuotedDiffSnippet(
            id: snippetId,
            path: path,
            lineNumber: lineNo,
            kind: line.kind,
            content: line.content
        )
        quotedDiffSnippets.append(snippet)
        hapticLight()
        showToast(OrbitL10n.fmt("Quoted %@ into composer", snippet.chipLabel))
    }
}
