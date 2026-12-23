import AppKit
import Foundation
import Observation
import SwiftUI

// MARK: - Sidebar Live-Swap Geometry & Cross-Scope Hit Testing (Pure, Unit-Testable)

public struct OrbitSidebarCrossScopeTarget: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case workspace(workspaceId: String)
        case unclassified
    }

    public let projectId: String
    public let kind: Kind
    /// Highlighted row ID in `flatRows` (the workspace header, empty hint, or project header).
    public let highlightRowId: String

    public init(projectId: String, kind: Kind, highlightRowId: String) {
        self.projectId = projectId
        self.kind = kind
        self.highlightRowId = highlightRowId
    }
}

public enum OrbitMacSidebarDragGeometry {
    public static func rowHeight(
        for row: OrbitSidebarFlatRow,
        index: Int,
        rows: [OrbitSidebarFlatRow],
        sizing: OrbitMacNativeSidebarSizing
    ) -> CGFloat {
        switch row {
        case .attentionHeader:
            return sizing.sectionHeaderHeight
        case .pinnedHeader:
            let hasAttention = rows.contains { if case .attentionHeader = $0 { return true }; return false }
            return sizing.sectionHeaderHeight + (hasAttention ? 12 : 0)
        case .projectsHeader:
            let hasLeading = rows.contains {
                switch $0 {
                case .attentionHeader, .pinnedHeader: return true
                default: return false
                }
            }
            return sizing.actionHeaderHeight + (hasLeading ? 12 : 0)
        case .filterBanner:
            return sizing.sectionHeaderHeight
        case .projectHeader, .inlineCreateGroup, .workspaceHeader, .conversation, .projectEmptyAction:
            return sizing.rowHeight
        case .workspaceEmptyHint, .projectEmptyFiltered, .projectShowMore, .projectShowLess, .emptyProjects, .emptyFilterResults:
            return sizing.secondaryRowHeight
        }
    }

    public static func rowSlots(
        rows: [OrbitSidebarFlatRow],
        sizing: OrbitMacNativeSidebarSizing
    ) -> [OrbitLiveSwapSlot] {
        let entries = rows.enumerated().map { idx, row in
            (id: row.id, size: rowHeight(for: row, index: idx, rows: rows, sizing: sizing))
        }
        return OrbitLiveSwapMath.variableSlots(entries, spacing: sizing.rowSpacing)
    }

    public static func projectId(of row: OrbitSidebarFlatRow) -> String? {
        switch row {
        case let .projectHeader(m): return m.projectId
        case let .inlineCreateGroup(projectId, _, _, _): return projectId
        case let .workspaceHeader(m): return m.projectId
        case let .workspaceEmptyHint(projectId, _, _): return projectId
        case let .conversation(m): return m.sectionKind == .pinned ? nil : m.projectId
        case let .projectEmptyFiltered(projectId): return projectId
        case let .projectEmptyAction(projectId, _, _): return projectId
        case let .projectShowMore(projectId, _): return projectId
        case let .projectShowLess(projectId): return projectId
        case .attentionHeader, .pinnedHeader, .projectsHeader, .filterBanner, .emptyProjects, .emptyFilterResults:
            return nil
        }
    }

    /// Groups every project block (its header + all contiguous visible child rows) into variable-height slots.
    public static func projectBlockSlots(
        rows: [OrbitSidebarFlatRow],
        sizing: OrbitMacNativeSidebarSizing
    ) -> (slots: [OrbitLiveSwapSlot], sortOrderKeysByProjectId: [String: String], rowIdsByProjectId: [String: Set<String>]) {
        let allSlots = rowSlots(rows: rows, sizing: sizing)
        var sortOrderKeys: [String: String] = [:]
        var rowIdsByProject: [String: Set<String>] = [:]
        var blockSlots: [OrbitLiveSwapSlot] = []

        var i = 0
        while i < rows.count {
            guard case let .projectHeader(header) = rows[i] else {
                i += 1
                continue
            }
            let pid = header.projectId
            let startOrigin = allSlots[i].origin
            var endEdge = allSlots[i].end
            var memberIds: Set<String> = [rows[i].id]
            sortOrderKeys[pid] = header.sortOrderKey
            var j = i + 1
            while j < rows.count, projectId(of: rows[j]) == pid {
                endEdge = allSlots[j].end
                memberIds.insert(rows[j].id)
                j += 1
            }
            rowIdsByProject[pid] = memberIds
            let blockHeight = max(sizing.rowHeight, endEdge - startOrigin)
            let gap: CGFloat = (j < rows.count) ? sizing.rowSpacing : 0
            blockSlots.append(OrbitLiveSwapSlot(id: pid, origin: startOrigin, size: blockHeight, trailingGap: gap))
            i = j
        }
        return (blockSlots, sortOrderKeys, rowIdsByProject)
    }

    /// Returns the same-scope conversation slots for live-swap reordering (`pinned` or `project + scopeKey`).
    public static func conversationScopeSlots(
        source: OrbitSidebarConversationRowModel,
        rows: [OrbitSidebarFlatRow],
        sizing: OrbitMacNativeSidebarSizing
    ) -> (slots: [OrbitLiveSwapSlot], models: [OrbitSidebarConversationRowModel]) {
        let allSlots = rowSlots(rows: rows, sizing: sizing)
        var slots: [OrbitLiveSwapSlot] = []
        var models: [OrbitSidebarConversationRowModel] = []
        for (idx, row) in rows.enumerated() {
            guard case let .conversation(m) = row else { continue }
            let matches: Bool = {
                if source.sectionKind == .pinned {
                    return m.sectionKind == .pinned
                }
                return m.sectionKind != .pinned
                    && m.hostId == source.hostId
                    && m.projectId == source.projectId
                    && m.scopeKey == source.scopeKey
            }()
            if matches {
                slots.append(allSlots[idx])
                models.append(m)
            }
        }
        return (slots, models)
    }

    /// Detects cross-scope targets inside the same project when dragging a non-pinned conversation.
    public static func resolveCrossScopeTarget(
        source: OrbitSidebarConversationRowModel,
        pointerY: CGFloat,
        rows: [OrbitSidebarFlatRow],
        allSlots: [OrbitLiveSwapSlot]
    ) -> OrbitSidebarCrossScopeTarget? {
        guard source.sectionKind != .pinned,
              let sourceProjectId = source.projectId else {
            return nil
        }
        let sourceWsId = source.sectionKind == .workspace ? source.workspaceId : nil
        for (idx, row) in rows.enumerated() {
            let slot = allSlots[idx]
            guard pointerY >= slot.origin && pointerY <= slot.end + slot.trailingGap else {
                continue
            }
            switch row {
            case let .workspaceHeader(ws):
                guard ws.hostId == source.hostId,
                      ws.projectId == sourceProjectId,
                      ws.workspaceId != sourceWsId else {
                    return nil
                }
                return OrbitSidebarCrossScopeTarget(
                    projectId: sourceProjectId,
                    kind: .workspace(workspaceId: ws.workspaceId),
                    highlightRowId: row.id
                )

            case let .workspaceEmptyHint(pid, wsId, _):
                guard pid == sourceProjectId, wsId != sourceWsId else {
                    return nil
                }
                return OrbitSidebarCrossScopeTarget(
                    projectId: sourceProjectId,
                    kind: .workspace(workspaceId: wsId),
                    highlightRowId: row.id
                )

            case let .projectHeader(proj):
                guard proj.hostId == source.hostId,
                      proj.projectId == sourceProjectId,
                      sourceWsId != nil else {
                    return nil
                }
                return OrbitSidebarCrossScopeTarget(
                    projectId: sourceProjectId,
                    kind: .unclassified,
                    highlightRowId: row.id
                )

            case let .conversation(other):
                guard other.sectionKind != .pinned,
                      other.hostId == source.hostId,
                      other.projectId == sourceProjectId,
                      other.scopeKey != source.scopeKey else {
                    return nil
                }
                if other.sectionKind == .workspace, let targetWsId = other.workspaceId {
                    let wsHeaderId = "__orbit_ws__::\(sourceProjectId)::\(targetWsId)"
                    return OrbitSidebarCrossScopeTarget(
                        projectId: sourceProjectId,
                        kind: .workspace(workspaceId: targetWsId),
                        highlightRowId: wsHeaderId
                    )
                }
                if other.sectionKind == .unclassified, sourceWsId != nil {
                    return OrbitSidebarCrossScopeTarget(
                        projectId: sourceProjectId,
                        kind: .unclassified,
                        highlightRowId: row.id
                    )
                }
                return nil

            default:
                return nil
            }
        }
        return nil
    }

    /// Applies optimistic pinned conversation or project block reordering to keep 0-frame stability
    /// while async Rust FFI persistence completes and refreshes the sidebar snapshot.
    public static func applyOptimisticOrder(
        rows: [OrbitSidebarFlatRow],
        pinnedThreadKeys: [String]?,
        projectIds: [String]?
    ) -> [OrbitSidebarFlatRow] {
        var result = rows

        if let pinnedOrder = pinnedThreadKeys, pinnedOrder.count > 1 {
            let pinnedIndices = result.enumerated().compactMap { idx, row -> Int? in
                if case let .conversation(m) = row, m.sectionKind == .pinned {
                    return idx
                }
                return nil
            }
            if pinnedIndices.count > 1 {
                var byKey: [String: OrbitSidebarFlatRow] = [:]
                var original: [OrbitSidebarFlatRow] = []
                for idx in pinnedIndices {
                    let row = result[idx]
                    original.append(row)
                    byKey[row.id] = row
                }
                var reordered: [OrbitSidebarFlatRow] = []
                var seen: Set<String> = []
                for key in pinnedOrder {
                    if let row = byKey[key] {
                        reordered.append(row)
                        seen.insert(key)
                    }
                }
                for row in original where !seen.contains(row.id) {
                    reordered.append(row)
                }
                if reordered.count == pinnedIndices.count {
                    for (offset, idx) in pinnedIndices.enumerated() {
                        result[idx] = reordered[offset]
                    }
                }
            }
        }

        if let projectOrder = projectIds, projectOrder.count > 1 {
            var firstProjIndex: Int?
            var lastProjEndIndex: Int?
            var blocks: [(id: String, slice: [OrbitSidebarFlatRow])] = []
            var i = 0
            while i < result.count {
                guard case let .projectHeader(header) = result[i] else {
                    i += 1
                    continue
                }
                if firstProjIndex == nil { firstProjIndex = i }
                let pid = header.projectId
                var j = i + 1
                while j < result.count, projectId(of: result[j]) == pid {
                    j += 1
                }
                blocks.append((id: pid, slice: Array(result[i..<j])))
                lastProjEndIndex = j
                i = j
            }
            if let start = firstProjIndex, let end = lastProjEndIndex, blocks.count > 1 {
                var byId: [String: [OrbitSidebarFlatRow]] = [:]
                for b in blocks { byId[b.id] = b.slice }
                var reorderedRows: [OrbitSidebarFlatRow] = []
                var seen: Set<String> = []
                for pid in projectOrder {
                    if let slice = byId[pid] {
                        reorderedRows.append(contentsOf: slice)
                        seen.insert(pid)
                    }
                }
                for b in blocks where !seen.contains(b.id) {
                    reorderedRows.append(contentsOf: b.slice)
                }
                if reorderedRows.count == (end - start) {
                    result.replaceSubrange(start..<end, with: reorderedRows)
                }
            }
        }

        return result
    }
}

// MARK: - Live-Swap Inline Drag Controller for Sidebar

@MainActor
@Observable
final class OrbitMacSidebarInlineDragController {
    enum Kind: Equatable {
        case pinnedConversation(threadKey: String)
        case projectConversation(source: OrbitSidebarConversationRowModel)
        case projectBlock(projectId: String)
    }

    struct Session: Equatable {
        let kind: Kind
        let draggedId: String
        let draggedRowIds: Set<String>
        let fromIndex: Int
        var overIndex: Int
        var translationY: CGFloat
        var isSettling: Bool = false
        let slots: [OrbitLiveSwapSlot]
        let allRowsSnapshot: [OrbitSidebarFlatRow]
        let allSlotsSnapshot: [OrbitLiveSwapSlot]
        let scopeModels: [OrbitSidebarConversationRowModel]
        let projectSortOrderKeysById: [String: String]
        let projectRowIdsById: [String: Set<String>]
        let startPointerY: CGFloat
        var crossScopeTarget: OrbitSidebarCrossScopeTarget? = nil
    }

    private(set) var session: Session? = nil
    private(set) var optimisticPinnedKeys: [String]? = nil
    private(set) var optimisticProjectIds: [String]? = nil

    @ObservationIgnored private var dragEpoch: UInt64 = 0
    @ObservationIgnored private var interruptMonitor = OrbitLiveSwapInterruptMonitor()
    @ObservationIgnored private weak var activeSourceView: OrbitMacSidebarClickDragNSView?
    @ObservationIgnored private var lastObservedSnapshotVersion: UInt64 = .max
    @ObservationIgnored private var optimisticClearTask: Task<Void, Never>?

    var isAnyDragging: Bool { session != nil }

    func syncSnapshotVersion(_ version: UInt64) {
        guard lastObservedSnapshotVersion != version else { return }
        lastObservedSnapshotVersion = version
        if session == nil {
            optimisticClearTask?.cancel()
            optimisticClearTask = nil
            optimisticPinnedKeys = nil
            optimisticProjectIds = nil
        }
    }

    func resetForDisappear() {
        dragEpoch &+= 1
        interruptMonitor.deactivate()
        activeSourceView?.cancelActiveInlineDragFromExternal()
        activeSourceView = nil
        optimisticClearTask?.cancel()
        optimisticClearTask = nil
        session = nil
        optimisticPinnedKeys = nil
        optimisticProjectIds = nil
    }

    func isRowDragged(_ row: OrbitSidebarFlatRow) -> Bool {
        session?.draggedRowIds.contains(row.id) == true
    }

    func isRowSettling(_ row: OrbitSidebarFlatRow) -> Bool {
        guard let session else { return false }
        return session.isSettling && session.draggedRowIds.contains(row.id)
    }

    func isCrossScopeHighlightRow(_ row: OrbitSidebarFlatRow) -> Bool {
        session?.crossScopeTarget?.highlightRowId == row.id
    }

    func rowOffsetY(for row: OrbitSidebarFlatRow) -> CGFloat {
        guard let session else { return 0 }
        if session.draggedRowIds.contains(row.id) {
            return session.translationY
        }
        switch session.kind {
        case .pinnedConversation, .projectConversation:
            guard session.crossScopeTarget == nil,
                  let idx = session.slots.firstIndex(where: { $0.id == row.id }) else {
                return 0
            }
            return OrbitLiveSwapMath.neighborOffset(
                index: idx,
                fromIndex: session.fromIndex,
                overIndex: session.overIndex,
                slots: session.slots
            )
        case .projectBlock:
            guard let pid = OrbitMacSidebarDragGeometry.projectId(of: row),
                  let idx = session.slots.firstIndex(where: { $0.id == pid }) else {
                return 0
            }
            return OrbitLiveSwapMath.neighborOffset(
                index: idx,
                fromIndex: session.fromIndex,
                overIndex: session.overIndex,
                slots: session.slots
            )
        }
    }

    func handleConversationDragChanged(
        model: OrbitSidebarConversationRowModel,
        rawTranslationY: CGFloat,
        rows: [OrbitSidebarFlatRow],
        sizing: OrbitMacNativeSidebarSizing,
        sourceView: OrbitMacSidebarClickDragNSView?
    ) {
        if let active = session {
            guard active.draggedId == model.threadKey, !active.isSettling else { return }
            updateActiveSession(active, rawTranslationY: rawTranslationY)
            return
        }
        guard model.sectionKind != .attention else { return }
        let (scopeSlots, scopeModels) = OrbitMacSidebarDragGeometry.conversationScopeSlots(
            source: model,
            rows: rows,
            sizing: sizing
        )
        guard let fromIdx = scopeSlots.firstIndex(where: { $0.id == model.threadKey }) else { return }
        // Single-item pinned lists cannot move anywhere; single-item project lists may still move across workspaces.
        let hasOtherScopes = model.sectionKind != .pinned && model.projectId != nil
        guard scopeSlots.count > 1 || hasOtherScopes else { return }

        let allSlots = OrbitMacSidebarDragGeometry.rowSlots(rows: rows, sizing: sizing)
        let created = Session(
            kind: model.sectionKind == .pinned
                ? .pinnedConversation(threadKey: model.threadKey)
                : .projectConversation(source: model),
            draggedId: model.threadKey,
            draggedRowIds: [model.threadKey],
            fromIndex: fromIdx,
            overIndex: fromIdx,
            translationY: 0,
            isSettling: false,
            slots: scopeSlots,
            allRowsSnapshot: rows,
            allSlotsSnapshot: allSlots,
            scopeModels: scopeModels,
            projectSortOrderKeysById: [:],
            projectRowIdsById: [:],
            startPointerY: scopeSlots[fromIdx].mid
        )
        activateSession(created, rawTranslationY: rawTranslationY, sourceView: sourceView)
    }

    func handleProjectDragChanged(
        model: OrbitSidebarProjectHeaderModel,
        rawTranslationY: CGFloat,
        rows: [OrbitSidebarFlatRow],
        sizing: OrbitMacNativeSidebarSizing,
        sourceView: OrbitMacSidebarClickDragNSView?
    ) {
        if let active = session {
            guard active.draggedId == model.projectId, !active.isSettling else { return }
            updateActiveSession(active, rawTranslationY: rawTranslationY)
            return
        }
        let blockInfo = OrbitMacSidebarDragGeometry.projectBlockSlots(rows: rows, sizing: sizing)
        guard blockInfo.slots.count > 1,
              let fromIdx = blockInfo.slots.firstIndex(where: { $0.id == model.projectId }),
              let memberIds = blockInfo.rowIdsByProjectId[model.projectId] else {
            return
        }
        let allSlots = OrbitMacSidebarDragGeometry.rowSlots(rows: rows, sizing: sizing)
        let created = Session(
            kind: .projectBlock(projectId: model.projectId),
            draggedId: model.projectId,
            draggedRowIds: memberIds,
            fromIndex: fromIdx,
            overIndex: fromIdx,
            translationY: 0,
            isSettling: false,
            slots: blockInfo.slots,
            allRowsSnapshot: rows,
            allSlotsSnapshot: allSlots,
            scopeModels: [],
            projectSortOrderKeysById: blockInfo.sortOrderKeysByProjectId,
            projectRowIdsById: blockInfo.rowIdsByProjectId,
            startPointerY: blockInfo.slots[fromIdx].mid
        )
        activateSession(created, rawTranslationY: rawTranslationY, sourceView: sourceView)
    }

    func handleDragEnded(
        draggedId: String,
        rawTranslationY: CGFloat,
        store: OrbitMacAppStore,
        reduceMotion: Bool
    ) {
        activeSourceView = nil
        interruptMonitor.deactivate()
        guard var current = session, current.draggedId == draggedId, !current.isSettling else { return }
        updateSessionValues(&current, rawTranslationY: rawTranslationY)

        if let crossTarget = current.crossScopeTarget,
           case let .projectConversation(source) = current.kind {
            commitCrossScopeMove(source: source, target: crossTarget, store: store)
            clearSessionImmediately()
            return
        }

        let targetIdx = current.overIndex
        let epoch = dragEpoch &+ 1
        dragEpoch = epoch

        guard targetIdx != current.fromIndex else {
            settleRollback(current: current, epoch: epoch, reduceMotion: reduceMotion)
            return
        }

        let settleDelta = OrbitLiveSwapMath.settleDelta(
            fromIndex: current.fromIndex,
            targetIndex: targetIdx,
            slots: current.slots
        )
        let finalize: @MainActor () -> Void = { [weak self] in
            guard let self, self.dragEpoch == epoch else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                self.session = nil
            }
            self.commitSameScopeReorder(current: current, targetIndex: targetIdx, store: store)
        }

        if reduceMotion {
            finalize()
            return
        }

        current.translationY = settleDelta
        current.isSettling = true
        withAnimation(.easeOut(duration: OrbitLiveSwapMath.settleDuration), completionCriteria: .removed) {
            session = current
        } completion: {
            MainActor.assumeIsolated {
                finalize()
            }
        }
    }

    func cancelActiveDrag(reduceMotion: Bool = false) {
        interruptMonitor.deactivate()
        activeSourceView?.cancelActiveInlineDragFromExternal()
        activeSourceView = nil
        guard let current = session, !current.isSettling else { return }
        let epoch = dragEpoch &+ 1
        dragEpoch = epoch
        settleRollback(current: current, epoch: epoch, reduceMotion: reduceMotion)
    }

    private func activateSession(
        _ initial: Session,
        rawTranslationY: CGFloat,
        sourceView: OrbitMacSidebarClickDragNSView?
    ) {
        dragEpoch &+= 1
        activeSourceView = sourceView
        var updated = initial
        updateSessionValues(&updated, rawTranslationY: rawTranslationY)
        session = updated
        interruptMonitor.activate { [weak self] in
            self?.cancelActiveDrag()
        }
    }

    private func updateActiveSession(_ active: Session, rawTranslationY: CGFloat) {
        var next = active
        updateSessionValues(&next, rawTranslationY: rawTranslationY)
        session = next
    }

    private func updateSessionValues(_ current: inout Session, rawTranslationY: CGFloat) {
        switch current.kind {
        case let .projectConversation(source):
            let pointerY = current.startPointerY + rawTranslationY
            let crossTarget = OrbitMacSidebarDragGeometry.resolveCrossScopeTarget(
                source: source,
                pointerY: pointerY,
                rows: current.allRowsSnapshot,
                allSlots: current.allSlotsSnapshot
            )
            current.crossScopeTarget = crossTarget
            if crossTarget != nil {
                // Allow lifting smoothly across the entire project while snapping same-scope neighbors back to rest.
                current.overIndex = current.fromIndex
                current.translationY = rawTranslationY
                return
            }
            let clamped = OrbitLiveSwapMath.clampDelta(
                rawTranslationY,
                fromIndex: current.fromIndex,
                slots: current.slots
            )
            current.translationY = clamped
            current.overIndex = OrbitLiveSwapMath.targetIndex(
                fromIndex: current.fromIndex,
                delta: clamped,
                slots: current.slots
            )

        case .pinnedConversation, .projectBlock:
            current.crossScopeTarget = nil
            let clamped = OrbitLiveSwapMath.clampDelta(
                rawTranslationY,
                fromIndex: current.fromIndex,
                slots: current.slots
            )
            current.translationY = clamped
            current.overIndex = OrbitLiveSwapMath.targetIndex(
                fromIndex: current.fromIndex,
                delta: clamped,
                slots: current.slots
            )
        }
    }

    private func settleRollback(current: Session, epoch: UInt64, reduceMotion: Bool) {
        if reduceMotion {
            clearSessionImmediately()
            return
        }
        var rolledBack = current
        rolledBack.overIndex = current.fromIndex
        rolledBack.crossScopeTarget = nil
        rolledBack.translationY = 0
        rolledBack.isSettling = true
        withAnimation(.easeOut(duration: OrbitLiveSwapMath.rollbackDuration), completionCriteria: .removed) {
            session = rolledBack
        } completion: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.dragEpoch == epoch else { return }
                self.session = nil
            }
        }
    }

    private func clearSessionImmediately() {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            session = nil
        }
    }

    private func scheduleOptimisticFallbackClear() {
        optimisticClearTask?.cancel()
        optimisticClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, self.session == nil else { return }
            self.optimisticPinnedKeys = nil
            self.optimisticProjectIds = nil
        }
    }

    private func commitSameScopeReorder(current: Session, targetIndex: Int, store: OrbitMacAppStore) {
        switch current.kind {
        case .pinnedConversation:
            let keys = current.slots.map(\.id)
            let reordered = OrbitLiveSwapMath.reordered(keys, fromIndex: current.fromIndex, toIndex: targetIndex)
            guard reordered != keys else { return }
            optimisticPinnedKeys = reordered
            scheduleOptimisticFallbackClear()
            store.reorderPinnedConversations(reordered)

        case let .projectConversation(source):
            let agentIds = current.scopeModels.map(\.agentId)
            let reordered = OrbitLiveSwapMath.reordered(agentIds, fromIndex: current.fromIndex, toIndex: targetIndex)
            guard reordered != agentIds else { return }
            let merged = OrbitSidebarFilterLogic.mergeSubsetOrder(
                previousOrder: store.sidebarPrefs.threadManualOrder[source.scopeKey],
                visibleOrderedIds: reordered
            )
            store.reorderScopeThreads(scopeKey: source.scopeKey, orderedAgentIds: merged)

        case .projectBlock:
            let projectIds = current.slots.map(\.id)
            let reorderedIds = OrbitLiveSwapMath.reordered(projectIds, fromIndex: current.fromIndex, toIndex: targetIndex)
            guard reorderedIds != projectIds else { return }
            optimisticProjectIds = reorderedIds
            scheduleOptimisticFallbackClear()
            let reorderedKeys = reorderedIds.compactMap { current.projectSortOrderKeysById[$0] }
            guard reorderedKeys.count == reorderedIds.count else { return }
            store.reorderProjects(reorderedKeys)
        }
    }

    private func commitCrossScopeMove(
        source: OrbitSidebarConversationRowModel,
        target: OrbitSidebarCrossScopeTarget,
        store: OrbitMacAppStore
    ) {
        switch target.kind {
        case let .workspace(workspaceId):
            store.moveConversationToWorkspace(
                hostId: source.hostId,
                agentId: source.agentId,
                targetWorkspaceId: workspaceId,
                makeUnclassified: false
            )
        case .unclassified:
            store.moveConversationToWorkspace(
                hostId: source.hostId,
                agentId: source.agentId,
                targetWorkspaceId: nil,
                makeUnclassified: true
            )
        }
    }
}
