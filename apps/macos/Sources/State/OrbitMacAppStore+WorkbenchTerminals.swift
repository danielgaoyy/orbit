import Foundation

// MARK: - Multi-Slot Terminals, Terminal Scrollback Isolation & Subagent / Peer Split Helpers

extension OrbitMacAppStore {
    public func startTerminalInActiveWorkspace(slot: UInt8 = 1) {
        guard let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        ui.activeTerminalIdByHost[hostId] = "slot-\(slot)"
        Task { @MainActor [weak self] in
            _ = await self?.ensureTerminalForSlot(hostId: hostId, cwd: cwd, slot: slot)
        }
    }

    /// Starts (or focuses) a native host terminal explicitly scoped to `(hostId, cwd)` and opens
    /// the Inspector Terminal pane so users can operate directly on local or remote hosts (e.g.
    /// running `hermes` commands on `devbox`) without leaving Orbit.
    public func openHostTerminal(hostId: String? = nil, cwd: String? = nil, slot: UInt8 = 1) {
        let trimmedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetHost = trimmedHost.isEmpty ? resolvedWorkbenchHostId() : trimmedHost
        guard let resolvedHost = targetHost else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let resolvedCwd: String = {
            if let explicit = cwd, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return explicit
            }
            if resolvedHost == activeScope?.hostId,
               !activeCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return activeCwd
            }
            if let detail = fleet.hostDetailsById[resolvedHost],
               let pa = detail.agents.first(where: { $0.isPersonalRouter && $0.archivedAtRfc3339 == nil }),
               !pa.cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return pa.cwd
            }
            return activeCwd
        }()
        ui.activeTerminalIdByHost[resolvedHost] = "slot-\(slot)"
        openInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"))
        Task { @MainActor [weak self] in
            _ = await self?.ensureTerminalForSlot(hostId: resolvedHost, cwd: resolvedCwd, slot: slot)
        }
    }

    public func reconcileTerminalPlaceholders(forHostId hostId: String) async {
        guard !hostId.isEmpty,
              let hostDetail = fleet.hostDetailsById[hostId],
              !hostDetail.terminals.isEmpty else {
            return
        }

        let currentTabs = ui.terminalTabsByHost[hostId] ?? []
        let activeForHost = ui.activeTerminalIdByHost[hostId]
        let hasPlaceholderTab = currentTabs.contains(where: { $0.terminalId.hasPrefix("slot-") })
        let hasPlaceholderActive = activeForHost?.hasPrefix("slot-") == true
        guard hasPlaceholderTab || hasPlaceholderActive else { return }

        var slotToTerminalId: [UInt8: FfiTerminalSummary] = [:]
        if let desktop = session?.desktop {
            let candidateTerminals = hostDetail.terminals
            let boundSlots: [(FfiTerminalSummary, UInt8)] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                var out: [(FfiTerminalSummary, UInt8)] = []
                for summary in candidateTerminals where !summary.terminalId.isEmpty {
                    if let s = try? desktop.ensureTerminalSlot(hostId: hostId, terminalId: summary.terminalId), s > 0 {
                        out.append((summary, s))
                    }
                }
                return out
            }
            for (summary, slot) in boundSlots where slotToTerminalId[slot] == nil {
                slotToTerminalId[slot] = summary
            }
        }

        reconcileTerminalPlaceholdersFromCachedHostDetail(
            forHostId: hostId,
            precomputedSlotBindings: slotToTerminalId
        )
    }

    @discardableResult
    public func reconcileTerminalPlaceholdersFromCachedHostDetail(
        forHostId hostId: String,
        precomputedSlotBindings: [UInt8: FfiTerminalSummary] = [:]
    ) -> [UInt8: String] {
        guard !hostId.isEmpty,
              let hostDetail = fleet.hostDetailsById[hostId],
              !hostDetail.terminals.isEmpty else {
            return [:]
        }

        var slotBindings = precomputedSlotBindings
        var claimedIds = Set(
            (ui.terminalTabsByHost[hostId] ?? [])
                .map(\.terminalId)
                .filter { !$0.isEmpty && !$0.hasPrefix("slot-") }
        )
        for (_, summary) in slotBindings {
            claimedIds.insert(summary.terminalId)
        }

        if hostDetail.activeTerminalSlot > 0,
           slotBindings[hostDetail.activeTerminalSlot] == nil,
           let activeId = hostDetail.activeTerminalId,
           !activeId.isEmpty,
           !activeId.hasPrefix("slot-"),
           let summary = hostDetail.terminals.first(where: { $0.terminalId == activeId }) {
            slotBindings[hostDetail.activeTerminalSlot] = summary
            claimedIds.insert(activeId)
        }

        var placeholderSlots: [UInt8] = []
        for tab in ui.terminalTabsByHost[hostId] ?? [] where tab.terminalId.hasPrefix("slot-") {
            let slot = UInt8(tab.terminalId.dropFirst("slot-".count)) ?? tab.slot
            if !placeholderSlots.contains(slot) {
                placeholderSlots.append(slot)
            }
        }
        if let activeId = ui.activeTerminalIdByHost[hostId],
           activeId.hasPrefix("slot-"),
           let slot = UInt8(activeId.dropFirst("slot-".count)),
           !placeholderSlots.contains(slot) {
            placeholderSlots.append(slot)
        }

        for slot in placeholderSlots where slotBindings[slot] == nil {
            let slotKey = "\(hostId)::\(slot)"
            let beforeIds = workbench.pendingTerminalBeforeIdsByHostSlot[slotKey]
            let expectedCwd = workbench.pendingTerminalCwdByHostSlot[slotKey]
                ?? ui.terminalTabsByHost[hostId]?.first(where: { $0.slot == slot })?.cwd

            let unclaimed = hostDetail.terminals.filter {
                !$0.terminalId.isEmpty && !claimedIds.contains($0.terminalId)
            }
            let newlySpawned = beforeIds.map { before in
                unclaimed.filter { !before.contains($0.terminalId) }
            } ?? unclaimed

            let candidate: FfiTerminalSummary? = {
                if let expectedCwd, !expectedCwd.isEmpty,
                   let cwdMatch = newlySpawned.first(where: {
                       OrbitPathLogic.areCanonicalPathsEqual($0.cwd, expectedCwd)
                   }) {
                    return cwdMatch
                }
                if let firstNew = newlySpawned.first {
                    return firstNew
                }
                let oneBasedIdx = Int(slot) - 1
                if oneBasedIdx >= 0 && oneBasedIdx < hostDetail.terminals.count {
                    let positional = hostDetail.terminals[oneBasedIdx]
                    if !claimedIds.contains(positional.terminalId) {
                        return positional
                    }
                }
                return unclaimed.first
            }()

            if let candidate {
                slotBindings[slot] = candidate
                claimedIds.insert(candidate.terminalId)
            }
        }

        guard !slotBindings.isEmpty else { return [:] }

        var resolvedMap: [UInt8: String] = [:]
        if var tabs = ui.terminalTabsByHost[hostId] {
            var tabsChanged = false
            for idx in tabs.indices where tabs[idx].terminalId.hasPrefix("slot-") {
                let slot = UInt8(tabs[idx].terminalId.dropFirst("slot-".count)) ?? tabs[idx].slot
                guard let summary = slotBindings[slot] else { continue }
                resolvedMap[slot] = summary.terminalId
                workbench.clearPendingTerminalStart(hostId: hostId, slot: slot)

                if tabs.enumerated().contains(where: { $0.offset != idx && $0.element.terminalId == summary.terminalId }) {
                    continue
                }
                tabs[idx].terminalId = summary.terminalId
                if !summary.title.isEmpty && tabs[idx].title == "Shell \(slot)" {
                    tabs[idx].title = summary.title
                }
                if !summary.cwd.isEmpty {
                    tabs[idx].cwd = summary.cwd
                }
                tabsChanged = true
            }
            var seenTermIds = Set<String>()
            let deduped = tabs.filter { tab in
                guard !tab.terminalId.hasPrefix("slot-") else { return true }
                return seenTermIds.insert(tab.terminalId).inserted
            }
            if deduped.count != tabs.count {
                tabs = deduped
                tabsChanged = true
            }
            if tabsChanged {
                ui.terminalTabsByHost[hostId] = tabs
            }
        }

        for (slot, summary) in slotBindings {
            resolvedMap[slot] = summary.terminalId
            let placeholder = "slot-\(slot)"
            if ui.activeTerminalIdByHost[hostId] == placeholder {
                ui.activeTerminalIdByHost[hostId] = summary.terminalId
            }
            workbench.clearPendingTerminalStart(hostId: hostId, slot: slot)
        }

        return resolvedMap
    }

    @discardableResult
    public func ensureTerminalForSlot(hostId: String, cwd: String, slot: UInt8) async -> String? {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        let clampedSlot = min(max(1, slot), 250)
        if let existing = ui.terminalTabsByHost[hostId]?.first(where: { $0.slot == clampedSlot }) {
            ui.activeTerminalIdByHost[hostId] = existing.terminalId
            if let desktop = session?.desktop, !existing.terminalId.hasPrefix("slot-") {
                do {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.ensureTerminalSlot(hostId: hostId, terminalId: existing.terminalId)
                    }
                } catch {
                    lastActionError = error.localizedDescription
                }
            }
            return existing.terminalId
        }

        let beforeIds = Set((fleet.hostDetailsById[hostId]?.terminals ?? []).map(\.terminalId))
        workbench.recordPendingTerminalStart(hostId: hostId, slot: clampedSlot, beforeIds: beforeIds, cwd: cwd)
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.startTerminalSlot(hostId: hostId, cwd: cwd, cols: 110, rows: 32, slot: clampedSlot)
        }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)

        let hostTerminals = fleet.hostDetailsById[hostId]?.terminals ?? []
        let resolvedTerm = hostTerminals.first(where: { !beforeIds.contains($0.terminalId) })
        let resolvedId = resolvedTerm?.terminalId ?? "slot-\(clampedSlot)"
        if !resolvedId.hasPrefix("slot-") {
            workbench.clearPendingTerminalStart(hostId: hostId, slot: clampedSlot)
            if let desktop = session?.desktop {
                do {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.ensureTerminalSlot(hostId: hostId, terminalId: resolvedId)
                    }
                } catch {
                    lastActionError = error.localizedDescription
                }
            }
        }
        var tabs = ui.terminalTabsByHost[hostId] ?? []
        if !tabs.contains(where: { $0.terminalId == resolvedId || $0.slot == clampedSlot }) {
            tabs.append(
                OrbitMacTerminalTabItem(
                    hostId: hostId,
                    terminalId: resolvedId,
                    slot: clampedSlot,
                    title: resolvedTerm?.title.isEmpty == false ? (resolvedTerm?.title ?? "Shell \(clampedSlot)") : "Shell \(clampedSlot)",
                    cwd: resolvedTerm?.cwd ?? cwd,
                    isDetached: false
                )
            )
            ui.terminalTabsByHost[hostId] = tabs
        }
        ui.activeTerminalIdByHost[hostId] = resolvedId
        return resolvedId
    }

    public func resizeTerminalSession(hostId: String, terminalId: String, cols: UInt16, rows: UInt16) {
        let clampedCols = min(max(20, cols), 500)
        let clampedRows = min(max(4, rows), 200)
        let desktop = session?.desktop
        let core = session?.core
        Task { @MainActor [weak self] in
            if let desktop, !terminalId.isEmpty, !terminalId.hasPrefix("slot-") {
                do {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                        try desktop.resizeTerminalById(
                            hostId: hostId,
                            terminalId: terminalId,
                            cols: clampedCols,
                            rows: clampedRows
                        )
                    }
                } catch {
                    self?.lastActionError = error.localizedDescription
                }
            } else if let core {
                let slotNum = UInt8(terminalId.replacingOccurrences(of: "slot-", with: "")) ?? 1
                await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                    core.resizeTerminalSlot(hostId: hostId, slot: slotNum, cols: clampedCols, rows: clampedRows)
                }
            }
        }
    }

    public func killTerminalSession(hostId: String, terminalId: String) async {
        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: terminalId)

        var resolvedKillId = terminalId
        if terminalId.hasPrefix("slot-") {
            let matchingTab = ui.terminalTabsByHost[hostId]?.first(where: { $0.terminalId == terminalId })
            let slotNum = matchingTab?.slot ?? UInt8(terminalId.dropFirst("slot-".count))
            if let slotNum {
                await reconcileTerminalPlaceholders(forHostId: hostId)
                if let reconciledTab = ui.terminalTabsByHost[hostId]?.first(where: { $0.slot == slotNum }),
                   !reconciledTab.terminalId.hasPrefix("slot-") {
                    resolvedKillId = reconciledTab.terminalId
                } else if let core = session?.core {
                    await refreshAndReconcileHostDetail(hostId: hostId, core: core)
                    let resolvedMap = reconcileTerminalPlaceholdersFromCachedHostDetail(forHostId: hostId)
                    if let mapped = resolvedMap[slotNum], !mapped.hasPrefix("slot-") {
                        resolvedKillId = mapped
                    } else if let detail = fleet.hostDetailsById[hostId] {
                        if detail.activeTerminalSlot == slotNum,
                           let activeId = detail.activeTerminalId,
                           !activeId.isEmpty,
                           !activeId.hasPrefix("slot-") {
                            resolvedKillId = activeId
                        } else {
                            let idx = Int(slotNum) - 1
                            if idx >= 0 && idx < detail.terminals.count {
                                resolvedKillId = detail.terminals[idx].terminalId
                            }
                        }
                    }
                }
                workbench.clearPendingTerminalStart(hostId: hostId, slot: slotNum)
            }
        }

        if resolvedKillId != terminalId, !resolvedKillId.isEmpty {
            OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: resolvedKillId)
        }
        if var tabs = ui.terminalTabsByHost[hostId] {
            tabs.removeAll { $0.terminalId == terminalId || $0.terminalId == resolvedKillId }
            ui.terminalTabsByHost[hostId] = tabs
        }
        if ui.activeTerminalIdByHost[hostId] == terminalId || ui.activeTerminalIdByHost[hostId] == resolvedKillId {
            if let nextId = ui.terminalTabsByHost[hostId]?.first?.terminalId {
                ui.activeTerminalIdByHost[hostId] = nextId
            } else {
                ui.activeTerminalIdByHost.removeValue(forKey: hostId)
            }
        }

        let finalKillId = resolvedKillId
        guard let core = session?.core,
              !finalKillId.isEmpty,
              !finalKillId.hasPrefix("slot-") else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.killTerminal(hostId: hostId, terminalId: finalKillId)
        }
        await refreshAndReconcileHostDetail(hostId: hostId, core: core)
        showToast(OrbitL10n.tr("Killed terminal shell"), style: .info)
    }

    /// Reads scrollback lines strictly for the specific `terminalId` (via live surface or slot-bound
    /// `terminalScreenSlot`), never leaking the primary user shell's scrollback into unrelated service scripts.
    public func fetchTerminalScrollbackLines(hostId: String, terminalId: String) async -> [String] {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTermId = terminalId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return [] }

        if !cleanTermId.isEmpty,
           let surface = OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: cleanHost, terminalId: cleanTermId) {
            let localTail = surface.recentPlainTail(maxLines: 200)
            if !localTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return localTail.components(separatedBy: .newlines)
            }
        }

        guard let core = session?.core else { return [] }
        let desktop = session?.desktop
        let hostDetail = fleet.hostDetailsById[cleanHost]
        let knownTabSlot = ui.terminalTabsByHost[cleanHost]?.first(where: { $0.terminalId == cleanTermId })?.slot
        let isSolePrimaryTerminal = !cleanTermId.isEmpty
            && hostDetail?.activeTerminalId == cleanTermId
            && (hostDetail?.terminals.count ?? 0) <= 1

        return await OrbitCoreExecutor.shared.run(lane: .utility) {
            var resolvedSlot: UInt8? = nil
            if cleanTermId.hasPrefix("slot-"),
               let parsed = UInt8(cleanTermId.dropFirst(5)),
               parsed > 0 {
                resolvedSlot = parsed
            } else if !cleanTermId.isEmpty, let desktop,
                      let ensured = try? desktop.ensureTerminalSlot(hostId: cleanHost, terminalId: cleanTermId),
                      ensured > 0 {
                resolvedSlot = ensured
            } else if let tabSlot = knownTabSlot, tabSlot > 0 {
                resolvedSlot = tabSlot
            } else if !cleanTermId.isEmpty,
                      hostDetail?.activeTerminalId == cleanTermId,
                      let activeSlot = hostDetail?.activeTerminalSlot,
                      activeSlot > 0 {
                resolvedSlot = activeSlot
            }

            if let slot = resolvedSlot, slot > 0,
               let screen = core.terminalScreenSlot(hostId: cleanHost, slot: slot) {
                var lines = screen.scrollbackLines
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
                return lines
            }

            if cleanTermId.isEmpty || isSolePrimaryTerminal {
                return core.terminalScrollback(hostId: cleanHost)
            }
            return []
        }
    }

    // MARK: - Subagent & Peer Split Helpers

    public func hydrateAuxStageStore(scope: OrbitSessionScopeKey, pinOwner: String = "aux") async {
        guard let core = session?.core, scope.isValid else { return }
        let canonical = resolvedCanonicalScope(for: scope)
        guard await OrbitCoreExecutor.shared.runCancellable(lane: .userInitiated, {
            core.openAgentTimeline(hostId: canonical.hostId, agentId: canonical.agentId)
            return true
        }) != nil else { return }
        guard !Task.isCancelled else { return }
        let store = stagePool.store(for: canonical)
        stagePool.pin(canonical, owner: pinOwner)
        await store.refreshDelta(core: core, lane: .userInitiated)
    }

    public func sendDirectMessage(
        to scope: OrbitSessionScopeKey,
        prompt: String,
        steerOverride: Bool? = nil
    ) async {
        guard let core = session?.core, scope.isValid else { return }
        do {
            _ = try await dispatchPromptRespectingActiveTurnBehavior(
                to: scope,
                prompt: prompt,
                displayPrompt: prompt,
                badges: [],
                steerOverride: steerOverride,
                core: core
            )
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }
}
