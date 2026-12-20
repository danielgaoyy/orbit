import AppKit
import Foundation

// MARK: - Drag & Drop Coordinators (Lazy Encoding + Directional Drop Position)

extension OrbitMacSidebarActionRouter {
    func canDragConversation(_ model: OrbitSidebarConversationRowModel) -> Bool {
        switch model.sectionKind {
        case .pinned:
            return true
        case .workspace, .unclassified:
            return model.projectId != nil
        case .attention:
            return false
        }
    }

    func beginConversationDrag(_ model: OrbitSidebarConversationRowModel) -> String {
        let payload: OrbitSidebarDragPayload
        switch model.sectionKind {
        case .pinned:
            payload = .pinnedConversation(
                threadKey: model.threadKey,
                hostId: model.hostId,
                agentId: model.agentId
            )
        case .workspace, .unclassified:
            guard let projectId = model.projectId else { return "" }
            payload = .conversation(
                threadKey: model.threadKey,
                hostId: model.hostId,
                agentId: model.agentId,
                projectId: projectId,
                sourceWorkspaceId: model.sectionKind == .workspace ? model.workspaceId : nil,
                scopeKey: model.scopeKey
            )
        case .attention:
            return ""
        }
        activeDragPayload = payload
        armDragLifecycleMonitor()
        return payload.encodeWireString()
    }

    func beginProjectDrag(_ model: OrbitSidebarProjectHeaderModel) -> String {
        let payload = OrbitSidebarDragPayload.project(
            projectId: model.projectId,
            hostId: model.hostId,
            sortOrderKey: model.sortOrderKey
        )
        activeDragPayload = payload
        armDragLifecycleMonitor()
        return payload.encodeWireString()
    }

    /// Resolves whether a drop line should appear above (`.before`) or below (`.after`) the target
    /// conversation row, returning `nil` when the drag would be a no-op or invalid drop.
    func dropPosition(ontoConversation target: OrbitSidebarConversationRowModel) -> OrbitLinearDropPosition? {
        guard let payload = activeDragPayload else { return .before }
        switch payload {
        case let .pinnedConversation(sourceThreadKey, _, _):
            guard target.sectionKind == .pinned, sourceThreadKey != target.threadKey else { return nil }
            let currentOrder = structuralIndex?.pinnedItems.map(\.threadKey) ?? []
            let pos = Self.resolveLinearDropPosition(
                orderedIds: currentOrder,
                sourceId: sourceThreadKey,
                targetId: target.threadKey
            )
            return OrbitSidebarFilterLogic.isNoOpLinearDrop(
                orderedIds: currentOrder,
                sourceId: sourceThreadKey,
                targetId: target.threadKey,
                position: pos
            ) ? nil : pos

        case let .conversation(sourceThreadKey, sourceHostId, sourceAgentId, sourceProjectId, sourceWsId, sourceScopeKey):
            guard sourceThreadKey != target.threadKey,
                  sourceHostId == target.hostId,
                  sourceProjectId == target.projectId else {
                return nil
            }
            if sourceScopeKey != target.scopeKey {
                if target.sectionKind == .workspace && target.workspaceId != nil {
                    return .before
                }
                if target.sectionKind == .unclassified && sourceWsId != nil {
                    return .before
                }
                return nil
            }
            let currentIds = currentAgentIds(
                inScopeKey: target.scopeKey,
                projectId: target.projectId,
                workspaceId: target.workspaceId
            )
            let pos = Self.resolveLinearDropPosition(
                orderedIds: currentIds,
                sourceId: sourceAgentId,
                targetId: target.agentId
            )
            return OrbitSidebarFilterLogic.isNoOpLinearDrop(
                orderedIds: currentIds,
                sourceId: sourceAgentId,
                targetId: target.agentId,
                position: pos
            ) ? nil : pos

        case .project:
            return nil
        }
    }

    func dropPosition(ontoProject target: OrbitSidebarProjectHeaderModel) -> OrbitLinearDropPosition? {
        guard let payload = activeDragPayload else { return .before }
        switch payload {
        case let .project(sourceProjectId, _, sourceOrderKey):
            guard sourceProjectId != target.projectId, let index = structuralIndex else { return nil }
            let currentOrder = index.projects.map { parsed -> String in
                let p = parsed.project
                return p.sortOrderKey.isEmpty ? p.id : p.sortOrderKey
            }
            let pos = Self.resolveLinearDropPosition(
                orderedIds: currentOrder,
                sourceId: sourceOrderKey,
                targetId: target.sortOrderKey
            )
            return OrbitSidebarFilterLogic.isNoOpLinearDrop(
                orderedIds: currentOrder,
                sourceId: sourceOrderKey,
                targetId: target.sortOrderKey,
                position: pos
            ) ? nil : pos

        case let .conversation(_, sourceHostId, _, sourceProjectId, sourceWsId, _):
            guard sourceHostId == target.hostId,
                  sourceProjectId == target.projectId,
                  sourceWsId != nil else {
                return nil
            }
            return .before

        case .pinnedConversation:
            return nil
        }
    }

    private static func resolveLinearDropPosition(
        orderedIds: [String],
        sourceId: String,
        targetId: String
    ) -> OrbitLinearDropPosition {
        guard let srcIdx = orderedIds.firstIndex(of: sourceId),
              let dstIdx = orderedIds.firstIndex(of: targetId) else {
            return .before
        }
        return srcIdx < dstIdx ? .after : .before
    }

    private static func applyLinearReorder(
        orderedIds: [String],
        sourceId: String,
        targetId: String
    ) -> [String]? {
        let position = resolveLinearDropPosition(
            orderedIds: orderedIds,
            sourceId: sourceId,
            targetId: targetId
        )
        guard !OrbitSidebarFilterLogic.isNoOpLinearDrop(
            orderedIds: orderedIds,
            sourceId: sourceId,
            targetId: targetId,
            position: position
        ) else {
            return nil
        }
        var reordered = orderedIds.filter { $0 != sourceId }
        guard let targetIdx = reordered.firstIndex(of: targetId) else {
            return nil
        }
        let insertIdx = position == .after ? (targetIdx + 1) : targetIdx
        reordered.insert(sourceId, at: insertIdx)
        return reordered == orderedIds ? nil : reordered
    }

    @discardableResult
    func handleDrop(wireStrings: [String], ontoConversation target: OrbitSidebarConversationRowModel) -> Bool {
        clearActiveDragPayload()
        guard let store,
              let first = wireStrings.first,
              let payload = OrbitSidebarDragPayload.decode(from: first) else {
            return false
        }
        switch payload {
        case let .pinnedConversation(sourceThreadKey, _, _):
            guard target.sectionKind == .pinned, sourceThreadKey != target.threadKey else { return false }
            let currentOrder = structuralIndex?.pinnedItems.map(\.threadKey) ?? []
            guard let reordered = Self.applyLinearReorder(
                orderedIds: currentOrder,
                sourceId: sourceThreadKey,
                targetId: target.threadKey
            ) else { return false }
            store.reorderPinnedConversations(reordered)
            return true

        case let .conversation(sourceThreadKey, sourceHostId, sourceAgentId, sourceProjectId, sourceWsId, sourceScopeKey):
            guard sourceThreadKey != target.threadKey,
                  sourceHostId == target.hostId,
                  sourceProjectId == target.projectId else {
                return false
            }
            if sourceScopeKey != target.scopeKey {
                if target.sectionKind == .workspace, let targetWsId = target.workspaceId {
                    store.moveConversationToWorkspace(
                        hostId: sourceHostId,
                        agentId: sourceAgentId,
                        targetWorkspaceId: targetWsId,
                        makeUnclassified: false
                    )
                    return true
                }
                if target.sectionKind == .unclassified, sourceWsId != nil {
                    store.moveConversationToWorkspace(
                        hostId: sourceHostId,
                        agentId: sourceAgentId,
                        targetWorkspaceId: nil,
                        makeUnclassified: true
                    )
                    return true
                }
                return false
            }
            let currentIds = currentAgentIds(
                inScopeKey: target.scopeKey,
                projectId: target.projectId,
                workspaceId: target.workspaceId
            )
            guard let reordered = Self.applyLinearReorder(
                orderedIds: currentIds,
                sourceId: sourceAgentId,
                targetId: target.agentId
            ) else { return false }
            let merged = OrbitSidebarFilterLogic.mergeSubsetOrder(
                previousOrder: store.sidebarPrefs.threadManualOrder[target.scopeKey],
                visibleOrderedIds: reordered
            )
            store.reorderScopeThreads(scopeKey: target.scopeKey, orderedAgentIds: merged)
            return true

        case .project:
            return false
        }
    }

    @discardableResult
    func handleDrop(wireStrings: [String], ontoWorkspace target: OrbitSidebarWorkspaceHeaderModel) -> Bool {
        clearActiveDragPayload()
        guard let store,
              let first = wireStrings.first,
              let payload = OrbitSidebarDragPayload.decode(from: first) else {
            return false
        }
        guard case let .conversation(_, sourceHostId, sourceAgentId, sourceProjectId, sourceWsId, _) = payload else {
            return false
        }
        guard sourceHostId == target.hostId,
              sourceProjectId == target.projectId,
              sourceWsId != target.workspaceId else {
            return false
        }
        store.moveConversationToWorkspace(
            hostId: sourceHostId,
            agentId: sourceAgentId,
            targetWorkspaceId: target.workspaceId,
            makeUnclassified: false
        )
        return true
    }

    @discardableResult
    func handleDropIntoEmptyWorkspace(
        wireStrings: [String],
        projectId: String,
        workspaceId: String
    ) -> Bool {
        clearActiveDragPayload()
        guard let store,
              let first = wireStrings.first,
              let payload = OrbitSidebarDragPayload.decode(from: first),
              case let .conversation(_, sourceHostId, sourceAgentId, sourceProjectId, sourceWsId, _) = payload,
              let project = self.project(forId: projectId),
              sourceHostId == project.hostId,
              sourceProjectId == projectId,
              sourceWsId != workspaceId else {
            return false
        }
        store.moveConversationToWorkspace(
            hostId: sourceHostId,
            agentId: sourceAgentId,
            targetWorkspaceId: workspaceId,
            makeUnclassified: false
        )
        return true
    }

    @discardableResult
    func handleDrop(wireStrings: [String], ontoProject target: OrbitSidebarProjectHeaderModel) -> Bool {
        clearActiveDragPayload()
        guard let store,
              let first = wireStrings.first,
              let payload = OrbitSidebarDragPayload.decode(from: first) else {
            return false
        }
        switch payload {
        case let .project(sourceProjectId, _, sourceOrderKey):
            guard sourceProjectId != target.projectId, let index = structuralIndex else { return false }
            let currentOrder = index.projects.map { parsed -> String in
                let p = parsed.project
                return p.sortOrderKey.isEmpty ? p.id : p.sortOrderKey
            }
            guard let reordered = Self.applyLinearReorder(
                orderedIds: currentOrder,
                sourceId: sourceOrderKey,
                targetId: target.sortOrderKey
            ) else { return false }
            store.reorderProjects(reordered)
            return true

        case let .conversation(_, sourceHostId, sourceAgentId, sourceProjectId, sourceWsId, _):
            guard sourceHostId == target.hostId,
                  sourceProjectId == target.projectId,
                  sourceWsId != nil else {
                return false
            }
            store.moveConversationToWorkspace(
                hostId: sourceHostId,
                agentId: sourceAgentId,
                targetWorkspaceId: nil,
                makeUnclassified: true
            )
            return true

        case .pinnedConversation:
            return false
        }
    }

    private func currentAgentIds(inScopeKey scopeKey: String, projectId: String?, workspaceId: String?) -> [String] {
        guard let projectId,
              let parsedProj = structuralIndex?.projects.first(where: { $0.project.id == projectId }) else {
            return []
        }
        let rawIds: [String]
        if let workspaceId,
           let parsedWs = parsedProj.curatedWorkspaces.first(where: { $0.workspace.workspaceId == workspaceId }) {
            rawIds = parsedWs.visibleMembers.map(\.item.agent.agentId)
        } else {
            rawIds = parsedProj.unclassified.map(\.item.agent.agentId)
        }
        guard store?.fleet.sort == .manual else {
            return rawIds
        }
        return OrbitMacSidebarPresentation.applyManualOrder(
            rawIds,
            orderedIds: store?.sidebarPrefs.threadManualOrder[scopeKey],
            idOf: { $0 }
        )
    }
}
