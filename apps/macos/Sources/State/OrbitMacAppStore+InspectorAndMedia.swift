import AppKit
import Foundation

// MARK: - Inspector Tabs, Draft Promotion, File Preview Cache & Scoped Media Resolution

extension OrbitMacAppStore {
    public static func parseStageFileLinkLocation(
        _ rawHref: String,
        cwd: String?
    ) -> (path: String, focusLine: Int?, focusEndLine: Int?, focusColumn: Int?)? {
        var working = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        if working.lowercased().hasPrefix("file://") {
            var hashSuffix: String?
            if let hashIdx = working.lastIndex(of: "#") {
                hashSuffix = String(working[working.index(after: hashIdx)...])
                working = String(working[..<hashIdx])
            }
            if let fileURL = URL(string: working), fileURL.isFileURL {
                working = fileURL.path
            } else {
                let rawBody = String(working.dropFirst("file://".count))
                working = rawBody.removingPercentEncoding ?? rawBody
            }
            if let hashSuffix, !hashSuffix.isEmpty {
                working += "#" + hashSuffix
            }
        }

        var focusLine: Int?
        var focusEndLine: Int?
        var focusColumn: Int?

        if let hashIdx = working.lastIndex(of: "#") {
            let fragment = String(working[working.index(after: hashIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            working = String(working[..<hashIdx])
            let parsedFrag = parseFragmentLineSpec(fragment)
            focusLine = parsedFrag.line
            focusEndLine = parsedFrag.endLine
            focusColumn = parsedFrag.column
        }

        if focusLine == nil {
            let parts = working.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 2 {
                let lastPart = String(parts[parts.count - 1])
                if parts.count >= 3,
                   let col = Int(lastPart), col > 0,
                   let lineRange = parseColonLineToken(String(parts[parts.count - 2])) {
                    let prefix = parts.dropLast(2).joined(separator: ":")
                    if !prefix.isEmpty {
                        working = prefix
                        focusLine = lineRange.line
                        focusEndLine = lineRange.endLine
                        focusColumn = col
                    }
                } else if let lineRange = parseColonLineToken(lastPart) {
                    let prefix = parts.dropLast(1).joined(separator: ":")
                    if !prefix.isEmpty {
                        working = prefix
                        focusLine = lineRange.line
                        focusEndLine = lineRange.endLine
                    }
                }
            }
        }

        let normalized = normalizeWorkspaceFilePath(working, cwd: cwd)
        guard !normalized.isEmpty else { return nil }
        return (normalized, focusLine, focusEndLine, focusColumn)
    }

    private static func parseFragmentLineSpec(
        _ rawFragment: String
    ) -> (line: Int?, endLine: Int?, column: Int?) {
        guard !rawFragment.isEmpty else { return (nil, nil, nil) }
        var upper = rawFragment.uppercased()
        if upper.hasPrefix("LINE=") {
            upper = String(upper.dropFirst(5))
        } else if upper.hasPrefix("L") {
            upper = String(upper.dropFirst())
        }
        if let dashIdx = upper.firstIndex(of: "-") {
            let left = String(upper[..<dashIdx]).replacingOccurrences(of: "L", with: "")
            var right = String(upper[upper.index(after: dashIdx)...]).replacingOccurrences(of: "L", with: "")
            var col: Int?
            if let cIdx = right.firstIndex(of: "C") {
                col = Int(right[right.index(after: cIdx)...])
                right = String(right[..<cIdx])
            }
            if let start = Int(left), start > 0 {
                let end = Int(right)
                return (start, (end ?? 0) > 0 ? end : nil, (col ?? 0) > 0 ? col : nil)
            }
            return (nil, nil, nil)
        }
        var col: Int?
        if let cIdx = upper.firstIndex(of: "C") {
            col = Int(upper[upper.index(after: cIdx)...])
            upper = String(upper[..<cIdx])
        } else if let colonIdx = upper.firstIndex(of: ":") {
            col = Int(upper[upper.index(after: colonIdx)...])
            upper = String(upper[..<colonIdx])
        }
        if let start = Int(upper), start > 0 {
            return (start, nil, (col ?? 0) > 0 ? col : nil)
        }
        return (nil, nil, nil)
    }

    private static func parseColonLineToken(_ token: String) -> (line: Int, endLine: Int?)? {
        let clean = token.uppercased().hasPrefix("L") ? String(token.dropFirst()) : token
        if let dashIdx = clean.firstIndex(of: "-") {
            let startRaw = String(clean[..<dashIdx])
            let endRaw = String(clean[clean.index(after: dashIdx)...]).replacingOccurrences(of: "L", with: "")
            if let start = Int(startRaw), start > 0 {
                let end = Int(endRaw)
                return (start, (end ?? 0) > 0 ? end : nil)
            }
            return nil
        }
        if let start = Int(clean), start > 0 {
            return (start, nil)
        }
        return nil
    }

    public static func normalizeWorkspaceFilePath(_ rawPath: String, cwd: String?) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let cleanCwd: String? = {
            guard let cwd else { return nil }
            let norm = OrbitMacWorkbenchDomainStore.normalizeCwd(cwd)
            return (norm.isEmpty || norm == "~") ? nil : norm
        }()
        return OrbitPathLogic.resolveWorkspaceFilePath(trimmed, rootCwd: cleanCwd)
    }

    public func openStageLink(_ rawTarget: String) {
        openStageLink(rawTarget, in: nil, cwd: nil)
    }

    public func openStageLink(
        _ rawHref: String,
        in explicitScope: OrbitSessionScopeKey?,
        cwd explicitCwd: String?
    ) {
        let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetHostId: String? = {
            if let explicitScope, !explicitScope.hostId.isEmpty {
                return explicitScope.hostId
            }
            return activeInspectorScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        }()
        let targetCwd: String = {
            if let explicitCwd = Self.nonEmptyPath(explicitCwd) {
                return explicitCwd
            }
            if let explicitScope,
               !explicitScope.isDraftScope,
               let resolved = resolvedConversationCwd(hostId: explicitScope.hostId, agentId: explicitScope.agentId),
               !resolved.isEmpty {
                return resolved
            }
            return activeCwd
        }()
        let panelScope = activeInspectorScope ?? explicitScope

        if let url = Self.isAllowedDirectRemoteMediaURL(trimmed) {
            if OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: trimmed) == .image {
                let title = url.lastPathComponent.isEmpty ? trimmed : url.lastPathComponent
                openMediaPreview(
                    pathOrUrl: trimmed,
                    alt: title,
                    mediaKind: "image",
                    hostId: targetHostId,
                    cwd: targetCwd
                )
                return
            }
            let host = url.host?.lowercased() ?? ""
            if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
                openInspectorTab(
                    .browser,
                    title: host,
                    targetId: trimmed,
                    explicitHostId: targetHostId,
                    explicitCwd: targetCwd,
                    in: panelScope
                )
            } else {
                NSWorkspace.shared.open(url)
            }
            return
        }
        if trimmed.lowercased().hasPrefix("mailto:"), let url = URL(string: trimmed) {
            NSWorkspace.shared.open(url)
            return
        }

        guard let parsed = Self.parseStageFileLinkLocation(trimmed, cwd: targetCwd) else { return }
        if openImagePreviewIfImage(path: parsed.path, hostId: targetHostId, cwd: targetCwd) {
            return
        }
        let fileTitle = OrbitPathLogic.basename(parsed.path)
        let displayTitle = fileTitle.isEmpty ? parsed.path : fileTitle
        openInspectorTab(
            .fileViewer,
            title: displayTitle,
            targetId: parsed.path,
            focusLine: parsed.focusLine,
            focusEndLine: parsed.focusEndLine,
            focusColumn: parsed.focusColumn,
            explicitHostId: targetHostId,
            explicitCwd: targetCwd,
            in: panelScope
        )
    }

    @discardableResult
    public func openImagePreviewIfImage(
        path: String,
        hostId explicitHostId: String? = nil,
        cwd explicitCwd: String? = nil
    ) -> Bool {
        guard OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: path) == .image else {
            return false
        }
        let fileTitle = OrbitPathLogic.basename(path)
        let displayTitle = fileTitle.isEmpty ? path : fileTitle
        openMediaPreview(
            pathOrUrl: path,
            alt: displayTitle,
            mediaKind: "image",
            hostId: explicitHostId,
            cwd: explicitCwd
        )
        return true
    }

    public func openSubagentFromStage(childAgentId: String, title: String) {
        guard !childAgentId.isEmpty else { return }
        openInspectorTab(.subagent, title: title.isEmpty ? OrbitL10n.tr("Subagent") : title, targetId: childAgentId)
    }

    public func loadOlderTurnsForActiveStage() {
        guard let core = session?.core, let scope = activeScope else { return }
        let stageStore = stagePool.store(for: scope)
        guard stageStore.effectiveHasOlderHistory, !stageStore.isLoadingOlderTurns else { return }
        Task { @MainActor in
            await stageStore.loadOlderTurns(
                core: core,
                pageSize: OrbitStagePaginationPrewarmer.defaultPageSize
            )
        }
    }

    // MARK: - Inspector & Stage Overview Helpers

    public func toggleOverviewPanel(
        preferences: OrbitMacWindowPreferences,
        openOverride: Bool? = nil
    ) {
        if !stageCanDockOverview {
            let nextPopover = openOverride ?? !isOverviewPopoverOpen
            isOverviewPopoverOpen = nextPopover
        } else {
            isOverviewPopoverOpen = false
            preferences.isOverviewPanelOpen = openOverride ?? !preferences.isOverviewPanelOpen
        }
    }

    public func toggleOrOpenInspectorTab(
        _ kind: OrbitSidePanelTabKind,
        title: String? = nil,
        targetId: String? = nil
    ) {
        guard let scope = activeInspectorScope else { return }
        let isLaunchpadVisible = workbench.isLaunchpadActiveByScopeKey[scope.storageKey] ?? false
        if sidePanel.isOpen,
           !isLaunchpadVisible,
           let active = sidePanel.activeTab,
           active.kind == kind,
           targetId == nil || active.targetId == targetId {
            sidePanel.setOpen(false, in: scope)
            return
        }
        openInspectorTab(kind, title: title, targetId: targetId)
    }

    public func openNewSideTabLaunchpad() {
        guard let scope = activeInspectorScope else { return }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = true
        sidePanel.setOpen(true, in: scope)
    }

    public func isSidePanelTabTargetAlive(_ tab: OrbitSidePanelTab) -> Bool {
        let hostId = tab.hostId ?? activeInspectorScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId ?? ""
        switch tab.kind {
        case .subagent, .peerSplit:
            if let rawTarget = tab.targetId, !rawTarget.isEmpty {
                let parts = rawTarget.split(separator: "::", maxSplits: 1).map(String.init)
                let targetHost = parts.count == 2 ? parts[0] : hostId
                let targetAgent = parts.count == 2 ? parts[1] : rawTarget
                if let agents = fleet.hostDetailsById[targetHost]?.agents {
                    if let agent = agents.first(where: { $0.agentId == targetAgent }) {
                        return agent.archivedAtRfc3339 == nil
                    }
                    if tab.providerSubagentId != nil {
                        return true
                    }
                    return false
                }
            }
            return true
        case .artifacts:
            if let artifactId = tab.targetId, !artifactId.isEmpty,
               let hostDetail = fleet.hostDetailsById[hostId],
               !hostDetail.artifacts.isEmpty {
                return hostDetail.artifacts.contains(where: { $0.artifactId == artifactId })
            }
            return true
        default:
            return true
        }
    }

    @discardableResult
    public func reopenLastClosedSideTab() -> OrbitSidePanelTab? {
        guard let scope = activeInspectorScope else { return nil }
        guard let restored = sidePanel.reopenLastClosedTab(
            in: scope,
            isTargetAlive: { [weak self] tab in
                self?.isSidePanelTabTargetAlive(tab) ?? true
            }
        ) else {
            return nil
        }
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
        Task { @MainActor [weak self] in
            await self?.refreshActiveInspectorContent(targetKind: restored.kind)
        }
        return restored
    }

    public func promoteDraftSidePanelScope(
        hostId: String,
        toAgentId: String,
        newCwd: String? = nil
    ) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTarget = toAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanTarget.isEmpty else { return }

        let draftScope = sidePanel.draftScopeKey(hostId: cleanHost)
        let targetScope = OrbitSessionScopeKey(hostId: cleanHost, agentId: cleanTarget)
        if let wasLaunchpad = workbench.isLaunchpadActiveByScopeKey.removeValue(forKey: draftScope.storageKey) {
            workbench.isLaunchpadActiveByScopeKey[targetScope.storageKey] = wasLaunchpad
        }
        if let comments = workbench.reviewCommentsByScopeKey.removeValue(forKey: draftScope.storageKey) {
            workbench.reviewCommentsByScopeKey[targetScope.storageKey] = comments
        }
        if let viewed = workbench.viewedDiffPathsByScopeKey.removeValue(forKey: draftScope.storageKey) {
            workbench.viewedDiffPathsByScopeKey[targetScope.storageKey] = viewed
        }
        if let reviewState = workbench.reviewViewStateByScopeKey.removeValue(forKey: draftScope.storageKey) {
            workbench.reviewViewStateOrder.removeAll(where: { $0 == draftScope.storageKey })
            workbench.storeReviewViewState(reviewState, forScopeKey: targetScope.storageKey)
        }
        migrateSideQuestionThreadKeys(
            fromPrefix: "\(cleanHost)::::",
            toPrefix: "\(cleanHost)::\(cleanTarget)::"
        )
        let effectiveNewCwd = Self.nonEmptyPath(newCwd)
            ?? resolvedConversationCwd(hostId: cleanHost, agentId: cleanTarget)
        sidePanel.promoteDraftScope(
            hostId: cleanHost,
            toAgentId: cleanTarget,
            newCwd: effectiveNewCwd
        )
        syncLegacySideQuestionMirrorForActiveScope()
    }

    public func cleanupInspectorResources(for scope: OrbitSessionScopeKey) {
        purgeConversationClientState(
            hostId: scope.hostId,
            agentId: scope.agentId,
            clearPersistedDraft: false
        )
    }

    public func openOverviewLink(_ item: OrbitOverviewLinkItem, resolvedTitle: String? = nil) {
        switch item.kind {
        case .local:
            let effectiveTitle = resolvedTitle
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? item.label
            openInspectorTab(.browser, title: effectiveTitle, targetId: item.url)
        case .external:
            guard let url = Self.isAllowedDirectRemoteMediaURL(item.url) else { return }
            NSWorkspace.shared.open(url)
        }
    }

    public func fireConditionalTimerNow(hostId: String, timerId: String) async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.fireConditionalTimerNow(hostId: hostId, timerId: timerId)
            }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            showToast(OrbitL10n.tr("Triggered timer wakeup"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func cancelConditionalTimer(hostId: String, timerId: String) async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cancelConditionalTimer(hostId: hostId, timerId: timerId)
            }
            await refreshAndReconcileHostDetail(hostId: hostId, core: core)
            showToast(OrbitL10n.tr("Canceled timer"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func archiveAgents(hostId: String, agentIds: [String]) async {
        guard let core = session?.core, !agentIds.isEmpty else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            for agentId in agentIds {
                core.archiveAgent(hostId: hostId, agentId: agentId)
            }
        }
        for agentId in agentIds {
            let childScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            stagePool.evict(childScope)
            purgeConversationClientState(hostId: hostId, agentId: agentId, clearPersistedDraft: true)
        }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
        await fleet.refreshSidebar(core: core)
        syncDerivedActiveState()
        if agentIds.count == 1 {
            showToast(OrbitL10n.tr("Archived 1 finished subagent"))
        } else {
            showToast(OrbitL10n.fmt("Archived %d finished subagents", agentIds.count))
        }
    }

    public func openInspectorTab(
        _ kind: OrbitSidePanelTabKind,
        title: String? = nil,
        targetId: String? = nil,
        source: OrbitSidePanelOpenSource = .user,
        focusLine: Int? = nil,
        focusEndLine: Int? = nil,
        focusColumn: Int? = nil,
        providerSubagentId: String? = nil,
        parentAgentId: String? = nil,
        threadKey: String? = nil,
        explicitHostId: String? = nil,
        explicitCwd: String? = nil,
        in explicitScope: OrbitSessionScopeKey? = nil
    ) {
        guard let scope = explicitScope ?? activeInspectorScope, scope.isValid else { return }
        if sidePanel.activeScope == nil {
            sidePanel.setActiveScope(hostId: scope.hostId, agentId: scope.agentId)
        }
        if source == .user && isOverviewPopoverOpen {
            isOverviewPopoverOpen = false
        }
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false

        let resolvedHostId: String = {
            if let explicitHostId = Self.nonEmptyTrimmed(explicitHostId) {
                return explicitHostId
            }
            return scope.hostId
        }()
        let resolvedCwd: String = {
            if let explicitCwd = Self.nonEmptyPath(explicitCwd) {
                return explicitCwd
            }
            if !scope.isDraftScope,
               let scopeCwd = resolvedConversationCwd(hostId: scope.hostId, agentId: scope.agentId),
               !scopeCwd.isEmpty {
                return scopeCwd
            }
            return activeCwd
        }()

        var resolvedTargetId = targetId
        var resolvedFocusLine = focusLine
        var resolvedFocusEndLine = focusEndLine
        var resolvedFocusColumn = focusColumn
        var customTitle = title

        if kind == .fileViewer, let rawTarget = targetId, !rawTarget.isEmpty {
            if let parsed = Self.parseStageFileLinkLocation(rawTarget, cwd: resolvedCwd) {
                resolvedTargetId = parsed.path
                if resolvedFocusLine == nil { resolvedFocusLine = parsed.focusLine }
                if resolvedFocusEndLine == nil { resolvedFocusEndLine = parsed.focusEndLine }
                if resolvedFocusColumn == nil { resolvedFocusColumn = parsed.focusColumn }
                if customTitle == nil || customTitle?.contains("#") == true || customTitle?.contains(":") == true {
                    let base = OrbitPathLogic.basename(parsed.path)
                    customTitle = base.isEmpty ? parsed.path : base
                }
            }
        } else if kind == .review, let rawTarget = targetId, !rawTarget.isEmpty {
            let norm = Self.normalizeWorkspaceFilePath(rawTarget, cwd: resolvedCwd)
            if !norm.isEmpty {
                resolvedTargetId = norm
            }
        }

        let resolvedTitle = customTitle ?? Self.defaultInspectorTabTitle(for: kind)
        let tabId: String = {
            if kind == .sideQuestion, let threadKey, !threadKey.isEmpty, threadKey != "default" {
                return "\(kind.rawValue):\(threadKey)"
            }
            return resolvedTargetId.map { "\(kind.rawValue):\($0)" } ?? kind.rawValue
        }()
        let existingNonce = sidePanel.state(for: scope).tabs.first(where: { $0.id == tabId })?.focusNonce ?? 0
        let nextNonce: UInt64 = (resolvedFocusLine != nil || resolvedFocusEndLine != nil || resolvedFocusColumn != nil)
            ? (existingNonce &+ 1)
            : existingNonce
        sidePanel.openTab(
            OrbitSidePanelTab(
                id: tabId,
                kind: kind,
                title: resolvedTitle,
                targetId: resolvedTargetId,
                focusLine: resolvedFocusLine,
                focusEndLine: resolvedFocusEndLine,
                focusColumn: resolvedFocusColumn,
                focusNonce: nextNonce,
                providerSubagentId: providerSubagentId,
                parentAgentId: parentAgentId,
                threadKey: threadKey,
                hostId: resolvedHostId,
                cwd: resolvedCwd
            ),
            in: scope,
            source: source
        )
        Task { @MainActor [weak self] in
            await self?.refreshActiveInspectorContent(targetKind: kind)
        }
    }

    private func resolvedInspectorTabContext(
        for tab: OrbitSidePanelTab
    ) -> (hostId: String, cwd: String, agentId: String?, workspaceId: String?)? {
        let fallbackHost = tab.hostId
            ?? activeInspectorScope?.hostId
            ?? fleet.selectedHostId
            ?? fleet.hosts.first?.hostId
            ?? ""
        var resolvedHost = fallbackHost
        var resolvedAgent: String? = tab.parentAgentId ?? activeScope?.agentId

        if tab.kind == .subagent || tab.kind == .peerSplit,
           let rawTarget = tab.targetId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTarget.isEmpty {
            if let sep = rawTarget.range(of: "::") {
                let parsedHost = String(rawTarget[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let parsedAgent = String(rawTarget[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !parsedHost.isEmpty { resolvedHost = parsedHost }
                if !parsedAgent.isEmpty { resolvedAgent = parsedAgent }
            } else {
                resolvedAgent = rawTarget
            }
        }
        guard !resolvedHost.isEmpty else { return nil }

        let resolvedCwd: String = {
            if let tabCwd = Self.nonEmptyPath(tab.cwd) {
                return tabCwd
            }
            if let aid = resolvedAgent,
               let convCwd = resolvedConversationCwd(hostId: resolvedHost, agentId: aid),
               !convCwd.isEmpty {
                return convCwd
            }
            return activeCwd
        }()
        let wsId = resolveWorkspaceId(hostId: resolvedHost, agentId: resolvedAgent, cwd: resolvedCwd)
        return (resolvedHost, resolvedCwd, resolvedAgent, wsId)
    }

    public func refreshActiveInspectorContent(targetKind: OrbitSidePanelTabKind? = nil) async {
        guard let core = session?.core else { return }

        var tabsToRefresh: [(tab: OrbitSidePanelTab, isPrimary: Bool)] = []
        if let primary = sidePanel.activeTab,
           targetKind == nil || primary.kind == targetKind {
            tabsToRefresh.append((primary, true))
        }
        if let secondary = sidePanel.splitSecondaryTab,
           secondary.id != sidePanel.activeTab?.id,
           targetKind == nil || secondary.kind == targetKind {
            tabsToRefresh.append((secondary, false))
        }

        if tabsToRefresh.isEmpty {
            let fallbackKind = targetKind ?? .overview
            guard let hostId = activeInspectorScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId,
                  !hostId.isEmpty else {
                return
            }
            let synthetic = OrbitSidePanelTab(
                id: fallbackKind.rawValue,
                kind: fallbackKind,
                title: Self.defaultInspectorTabTitle(for: fallbackKind),
                hostId: hostId,
                cwd: activeCwd
            )
            tabsToRefresh.append((synthetic, true))
        }

        let scopeKey = activeInspectorScope?.storageKey ?? "__global__"
        if inspectorRefreshGenerationByTabKey.count > 256 {
            let livePrefix = "\(scopeKey)::"
            inspectorRefreshGenerationByTabKey = inspectorRefreshGenerationByTabKey.filter {
                $0.key.hasPrefix(livePrefix)
            }
        }

        struct TabRefreshItem {
            let tab: OrbitSidePanelTab
            let isPrimary: Bool
            let genKey: String
            let gen: UInt64
            let ctx: (hostId: String, cwd: String, agentId: String?, workspaceId: String?)
            let shouldRefreshHostArtifacts: Bool
        }

        var refreshedFilesKeys = Set<String>()
        var refreshedReviewKeys = Set<String>()
        var refreshedBoardKeys = Set<String>()
        var refreshedArtifactHosts = Set<String>()
        var refreshedScriptKeys = Set<String>()
        var refreshedTerminalHosts = Set<String>()

        var workItems: [TabRefreshItem] = []
        workItems.reserveCapacity(tabsToRefresh.count)

        for (tab, isPrimary) in tabsToRefresh {
            guard let ctx = resolvedInspectorTabContext(for: tab) else { continue }
            var shouldRefreshHostArtifacts = false

            switch tab.kind {
            case .files:
                guard let normCwd = Self.validNonHomeCwd(ctx.cwd) else { continue }
                let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: ctx.hostId, cwd: normCwd)
                guard refreshedFilesKeys.insert(key).inserted else { continue }
            case .review, .overview:
                guard let normCwd = Self.validNonHomeCwd(ctx.cwd) else { continue }
                let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: ctx.hostId, cwd: normCwd)
                let staged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
                let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                    hostId: ctx.hostId,
                    cwd: normCwd,
                    staged: staged
                )
                guard refreshedReviewKeys.insert(modeKey).inserted else { continue }
            case .board:
                guard let wsId = ctx.workspaceId, !wsId.isEmpty else { continue }
                let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: ctx.hostId, workspaceId: wsId)
                guard refreshedBoardKeys.insert(key).inserted else { continue }
            case .artifacts:
                shouldRefreshHostArtifacts = refreshedArtifactHosts.insert(ctx.hostId).inserted
                if !shouldRefreshHostArtifacts, (tab.targetId?.isEmpty ?? true) {
                    continue
                }
            case .scripts:
                guard let wsId = ctx.workspaceId, !wsId.isEmpty else { continue }
                let key = "\(ctx.hostId)::\(wsId)"
                guard refreshedScriptKeys.insert(key).inserted else { continue }
            case .terminal:
                guard refreshedTerminalHosts.insert(ctx.hostId).inserted else { continue }
            case .fileViewer, .subagent, .peerSplit, .sideQuestion:
                break
            case .browser:
                continue
            }

            let genKey = "\(scopeKey)::\(tab.id)"
            let nextGen = (inspectorRefreshGenerationByTabKey[genKey] ?? 0) &+ 1
            inspectorRefreshGenerationByTabKey[genKey] = nextGen
            workItems.append(
                TabRefreshItem(
                    tab: tab,
                    isPrimary: isPrimary,
                    genKey: genKey,
                    gen: nextGen,
                    ctx: ctx,
                    shouldRefreshHostArtifacts: shouldRefreshHostArtifacts
                )
            )
        }

        guard !workItems.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for item in workItems {
                group.addTask { @MainActor in
                    await self.refreshSingleInspectorTab(
                        tab: item.tab,
                        isPrimary: item.isPrimary,
                        ctx: item.ctx,
                        genKey: item.genKey,
                        gen: item.gen,
                        shouldRefreshHostArtifacts: item.shouldRefreshHostArtifacts,
                        core: core
                    )
                }
            }
        }
    }

    private func refreshSingleInspectorTab(
        tab: OrbitSidePanelTab,
        isPrimary: Bool,
        ctx: (hostId: String, cwd: String, agentId: String?, workspaceId: String?),
        genKey: String,
        gen: UInt64,
        shouldRefreshHostArtifacts: Bool,
        core: OrbitMobileCore
    ) async {
        guard !Task.isCancelled,
              session != nil,
              inspectorRefreshGenerationByTabKey[genKey] == gen else { return }

        switch tab.kind {
        case .files:
            guard let normCwd = Self.validNonHomeCwd(ctx.cwd) else { return }
            await refreshWorkspaceFilesScoped(hostId: ctx.hostId, cwd: normCwd, force: false)

        case .review, .overview:
            guard let normCwd = Self.validNonHomeCwd(ctx.cwd) else { return }
            let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: ctx.hostId, cwd: normCwd)
            let staged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
            await refreshGitReviewScoped(hostId: ctx.hostId, cwd: normCwd, staged: staged)

        case .fileViewer:
            guard let path = tab.targetId, !path.isEmpty else { return }
            let previewKey = Self.filePreviewCacheKey(hostId: ctx.hostId, cwd: ctx.cwd, path: path)
            if ui.filePreviewsByKey[previewKey] == nil
                || workbench.filePreviewErrorByKey[previewKey] != nil
                || (isPrimary && (activeFilePreviewPath != path || activeFilePreview == nil)) {
                _ = await loadFilePreviewReturning(
                    path: path,
                    hostId: ctx.hostId,
                    cwd: ctx.cwd,
                    updateActiveSingleton: isPrimary
                )
            }

        case .board:
            guard let wsId = ctx.workspaceId, !wsId.isEmpty else { return }
            await refreshWorkspaceBoardScoped(hostId: ctx.hostId, workspaceId: wsId)

        case .artifacts:
            if shouldRefreshHostArtifacts {
                await refreshArtifactsScoped(hostId: ctx.hostId, workspaceId: ctx.workspaceId)
                guard !Task.isCancelled,
                      session != nil,
                      inspectorRefreshGenerationByTabKey[genKey] == gen else { return }
            }
            if let artId = tab.targetId, !artId.isEmpty {
                _ = await loadArtifactDetailForTab(artifactId: artId, version: nil, hostId: ctx.hostId)
            }

        case .scripts:
            guard let wsId = ctx.workspaceId, !wsId.isEmpty else { return }
            await refreshWorkspaceScriptsScoped(hostId: ctx.hostId, workspaceId: wsId)

        case .terminal:
            await refreshAndReconcileHostDetail(hostId: ctx.hostId, core: core)
            guard !Task.isCancelled,
                  session != nil,
                  inspectorRefreshGenerationByTabKey[genKey] == gen else { return }
            await reconcileTerminalPlaceholders(forHostId: ctx.hostId)

        case .subagent, .peerSplit:
            if tab.providerSubagentId == nil,
               let targetAgent = ctx.agentId,
               !targetAgent.isEmpty,
               targetAgent != OrbitSessionScopeKey.draftAgentId {
                let childScope = resolvedCanonicalScope(
                    for: OrbitSessionScopeKey(hostId: ctx.hostId, agentId: targetAgent)
                )
                await hydrateAuxStageStore(scope: childScope, pinOwner: "inspector:\(tab.id)")
            } else {
                await refreshAndReconcileHostDetail(hostId: ctx.hostId, core: core)
            }

        case .sideQuestion:
            let tKey = (tab.threadKey?.isEmpty == false) ? tab.threadKey! : "default"
            let ownerAgent = tab.parentAgentId ?? activeScope?.agentId ?? ""
            await loadSideQuestionThread(hostId: ctx.hostId, agentId: ownerAgent, threadKey: tKey)

        case .browser:
            break
        }
    }

    static func defaultInspectorTabTitle(for kind: OrbitSidePanelTabKind) -> String {
        switch kind {
        case .review: return OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review")
        case .files: return OrbitL10n.tr("Files")
        case .fileViewer: return OrbitL10n.tr("File")
        case .terminal: return OrbitL10n.tr("Terminal")
        case .subagent: return OrbitL10n.tr("Subagent")
        case .peerSplit: return OrbitL10n.tr("Peer")
        case .sideQuestion: return OrbitL10n.tr("Side Question")
        case .board: return OrbitL10n.tr("Board")
        case .scripts: return OrbitL10n.tr("Scripts")
        case .artifacts: return OrbitL10n.tr("Artifacts")
        case .browser: return OrbitL10n.tr("Browser")
        case .overview: return OrbitL10n.tr("Overview")
        }
    }
}
