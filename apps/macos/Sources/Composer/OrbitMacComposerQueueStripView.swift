import AppKit
import Foundation
import SwiftUI

// MARK: - Docked Queued Prompts Strip Above Composer (Live-Swap Drag Reorder, Text Actions, Real Thumbnails)

/// Pure Plan-A displacement math for live-swap vertical drag reordering inside `OrbitMacComposerQueueStripView`.
/// Keeps `ForEach` view identity stable during an active drag so SwiftUI never cancels gestures or flickers,
/// while neighbors smoothly glide into vacated slots as the dragged row crosses each midpoint.
public enum OrbitMacQueuedReorderMath {
    public static let rowHeight: CGFloat = 28
    public static let rowSpacing: CGFloat = 2
    public static let rowPitch: CGFloat = rowHeight + rowSpacing

    public static func clampDelta(
        _ delta: CGFloat,
        fromIndex: Int,
        count: Int,
        rowPitch: CGFloat = rowPitch
    ) -> CGFloat {
        guard count > 1, fromIndex >= 0, fromIndex < count, rowPitch > 0 else {
            return 0
        }
        let minDelta = -CGFloat(fromIndex) * rowPitch
        let maxDelta = CGFloat(count - 1 - fromIndex) * rowPitch
        return min(max(delta, minDelta), maxDelta)
    }

    public static func targetIndex(
        fromIndex: Int,
        translationY: CGFloat,
        count: Int,
        rowPitch: CGFloat = rowPitch
    ) -> Int {
        guard count > 1, fromIndex >= 0, fromIndex < count, rowPitch > 0 else {
            return max(0, min(fromIndex, max(0, count - 1)))
        }
        let clamped = clampDelta(translationY, fromIndex: fromIndex, count: count, rowPitch: rowPitch)
        let slotShift = Int((clamped / rowPitch).rounded())
        return min(max(0, fromIndex + slotShift), count - 1)
    }

    public static func neighborOffset(
        index: Int,
        fromIndex: Int,
        overIndex: Int,
        rowPitch: CGFloat = rowPitch
    ) -> CGFloat {
        guard index != fromIndex, fromIndex != overIndex else { return 0 }
        if fromIndex < overIndex, index > fromIndex, index <= overIndex {
            return -rowPitch
        }
        if fromIndex > overIndex, index >= overIndex, index < fromIndex {
            return rowPitch
        }
        return 0
    }

    public static func reordered<T>(_ items: [T], fromIndex: Int, toIndex: Int) -> [T] {
        guard fromIndex != toIndex,
              items.indices.contains(fromIndex),
              items.indices.contains(toIndex) else {
            return items
        }
        var copy = items
        let moved = copy.remove(at: fromIndex)
        copy.insert(moved, at: toIndex)
        return copy
    }
}

private struct OrbitQueuedDragSession: Equatable {
    let queueId: String
    let fromIndex: Int
    var overIndex: Int
    var translationY: CGFloat
    var isSettling: Bool = false
}

/// Manages local `Escape` key and window/application resign rollback monitors strictly while a
/// queue row drag gesture is active, guaranteeing zero dangling `NSEvent` monitors on teardown.
@MainActor
private final class OrbitQueuedDragInterruptMonitor {
    private var keyMonitor: Any?
    private var notificationTokens: [NSObjectProtocol] = []

    func activate(onRollback: @escaping @MainActor () -> Void) {
        deactivate()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated {
                    onRollback()
                }
                return nil
            }
            return event
        }
        let nc = NotificationCenter.default
        notificationTokens.append(
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    onRollback()
                }
            }
        )
        notificationTokens.append(
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    onRollback()
                }
            }
        )
    }

    func deactivate() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        let nc = NotificationCenter.default
        for token in notificationTokens {
            nc.removeObserver(token)
        }
        notificationTokens.removeAll()
    }
}

public struct OrbitMacComposerQueueStripView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let hostId: String
    public let agentId: String
    public let queuedPrompts: [FfiQueuedPrompt]
    public var animateEntrance: Bool = false
    public var onEditQueuedPrompt: ((FfiQueuedPrompt) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var optimisticOrder: [FfiQueuedPrompt]? = nil
    @State private var dragSession: OrbitQueuedDragSession? = nil
    @State private var dragEpoch: UInt64 = 0
    @State private var pendingSettleOrder: [FfiQueuedPrompt]? = nil
    @State private var hasRevealedEntrance: Bool = false
    @State private var settleReconcileTask: Task<Void, Never>? = nil
    @State private var dragInterruptMonitor = OrbitQueuedDragInterruptMonitor()

    private static let dragCoordinateSpaceName = "orbitQueueShelfSpace"

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hostId: String,
        agentId: String,
        queuedPrompts: [FfiQueuedPrompt],
        animateEntrance: Bool = false,
        onEditQueuedPrompt: ((FfiQueuedPrompt) -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.hostId = hostId
        self.agentId = agentId
        self.queuedPrompts = queuedPrompts
        self.animateEntrance = animateEntrance
        self.onEditQueuedPrompt = onEditQueuedPrompt
    }

    private var displayItems: [FfiQueuedPrompt] {
        optimisticOrder ?? queuedPrompts
    }

    public var body: some View {
        let scope = "\(hostId)::\(agentId)"
        let items = displayItems
        if items.isEmpty {
            EmptyView()
        } else {
            let palette = preferences.resolvedPalette(for: colorScheme)
            let canDrag = items.count > 1
            let hideSteer = store.isActiveSessionPersonalRouter
            let isAnyDragging = dragSession != nil
            let isLocalHost = store.isHostLocal(hostId)
            let resolvedCwd = store.isDraftNewSession ? store.draftCwd : store.activeCwd
            let core = store.session?.core

            OrbitMacBoundedScrollBox(maxHeight: 156) {
                VStack(alignment: .leading, spacing: OrbitMacQueuedReorderMath.rowSpacing) {
                    ForEach(Array(items.enumerated()), id: \.element.queueId) { idx, item in
                        let isDragged = dragSession?.queueId == item.queueId
                        let isSettling = isDragged && (dragSession?.isSettling == true)
                        let rowOffsetY: CGFloat = {
                            guard let session = dragSession else { return 0 }
                            if session.queueId == item.queueId {
                                return session.translationY
                            }
                            return OrbitMacQueuedReorderMath.neighborOffset(
                                index: idx,
                                fromIndex: session.fromIndex,
                                overIndex: session.overIndex
                            )
                        }()

                        OrbitMacQueuedPromptRowView(
                            item: item,
                            hostId: hostId,
                            cwd: resolvedCwd,
                            isLocalHost: isLocalHost,
                            core: core,
                            canDrag: canDrag,
                            canMoveUp: idx > 0,
                            canMoveDown: idx < items.count - 1,
                            hideSteer: hideSteer,
                            isDragged: isDragged,
                            isSettling: isSettling,
                            isAnyDragging: isAnyDragging,
                            palette: palette,
                            dragCoordinateSpaceName: Self.dragCoordinateSpaceName,
                            onDragChanged: { rawTranslationY in
                                handleDragChanged(queueId: item.queueId, rawTranslationY: rawTranslationY)
                            },
                            onDragEnded: { rawTranslationY in
                                handleDragEnded(queueId: item.queueId, rawTranslationY: rawTranslationY)
                            },
                            onOpenImageGallery: { entries, initialIndex in
                                store.openMediaGallery(
                                    entries: entries,
                                    initialIndex: initialIndex,
                                    hostId: hostId,
                                    cwd: resolvedCwd
                                )
                            },
                            onSteer: {
                                store.steerQueuedPrompt(hostId: hostId, agentId: agentId, queueId: item.queueId)
                            },
                            onEdit: {
                                if let onEditQueuedPrompt {
                                    onEditQueuedPrompt(item)
                                } else {
                                    store.editQueuedPrompt(hostId: hostId, agentId: agentId, item: item)
                                }
                            },
                            onRemove: {
                                store.removeQueuedPrompt(hostId: hostId, agentId: agentId, queueId: item.queueId)
                            },
                            onMoveUp: {
                                moveItem(fromIndex: idx, toIndex: idx - 1)
                            },
                            onMoveDown: {
                                moveItem(fromIndex: idx, toIndex: idx + 1)
                            }
                        )
                        .offset(y: rowOffsetY)
                        .zIndex(isDragged ? 10 : 0)
                        .animation(
                            isDragged
                                ? nil
                                : OrbitMotion.resolve(
                                    .interactiveSpring(response: 0.20, dampingFraction: 0.86),
                                    reduceMotion: reduceMotion
                                ),
                            value: dragSession?.overIndex
                        )
                    }
                }
                .coordinateSpace(name: Self.dragCoordinateSpaceName)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .orbitLiquidGlassSurface(cornerRadius: 16)
            .opacity((!animateEntrance || reduceMotion || hasRevealedEntrance) ? 1.0 : 0.0)
            .offset(y: (!animateEntrance || reduceMotion || hasRevealedEntrance) ? 0.0 : 6.0)
            .environment(\.orbitPalette, palette)
            .onAppear {
                if animateEntrance && !reduceMotion && !hasRevealedEntrance {
                    withAnimation(OrbitMotion.overlay) {
                        hasRevealedEntrance = true
                    }
                } else {
                    hasRevealedEntrance = true
                }
            }
            .onChange(of: scope) { _, _ in
                dragEpoch &+= 1
                settleReconcileTask?.cancel()
                settleReconcileTask = nil
                dragInterruptMonitor.deactivate()
                dragSession = nil
                pendingSettleOrder = nil
                optimisticOrder = nil
            }
            .onChange(of: dragSession != nil) { _, isDraggingNow in
                if isDraggingNow {
                    dragInterruptMonitor.activate {
                        rollbackActiveDrag()
                    }
                } else {
                    dragInterruptMonitor.deactivate()
                }
            }
            .onChange(of: queuedPrompts) { _, updated in
                if let session = dragSession {
                    let currentIds = Set(displayItems.map(\.queueId))
                    let updatedIds = Set(updated.map(\.queueId))
                    if currentIds != updatedIds || session.isSettling {
                        dragEpoch &+= 1
                        settleReconcileTask?.cancel()
                        settleReconcileTask = nil
                        dragSession = nil
                        pendingSettleOrder = nil
                        optimisticOrder = nil
                    }
                } else {
                    settleReconcileTask?.cancel()
                    settleReconcileTask = nil
                    optimisticOrder = nil
                }
            }
            .onDisappear {
                settleReconcileTask?.cancel()
                settleReconcileTask = nil
                dragInterruptMonitor.deactivate()
                if dragSession != nil {
                    dragEpoch &+= 1
                    dragSession = nil
                    pendingSettleOrder = nil
                }
            }
        }
    }

    private func rollbackActiveDrag() {
        guard let session = dragSession, !session.isSettling else { return }
        dragEpoch &+= 1
        pendingSettleOrder = nil
        if reduceMotion {
            dragSession = nil
            return
        }
        var rolledBack = session
        rolledBack.overIndex = session.fromIndex
        rolledBack.translationY = 0
        rolledBack.isSettling = true
        let epoch = dragEpoch
        withAnimation(.easeOut(duration: 0.12), completionCriteria: .removed) {
            dragSession = rolledBack
        } completion: {
            MainActor.assumeIsolated {
                guard dragEpoch == epoch else { return }
                dragSession = nil
            }
        }
    }

    /// Commits a reordered queue list directly via `store.reorderQueuedPromptsAsync(...)` and
    /// deterministically reconciles `optimisticOrder` once the host refresh completes.
    private func dispatchReorderAndReconcile(
        reorderedItems: [FfiQueuedPrompt],
        capturedHostId: String,
        capturedAgentId: String,
        epoch: UInt64
    ) {
        guard store.session?.core != nil,
              !capturedHostId.isEmpty,
              !capturedAgentId.isEmpty,
              !reorderedItems.isEmpty else {
            optimisticOrder = nil
            return
        }
        optimisticOrder = reorderedItems
        let orderedIds = reorderedItems.map(\.queueId)
        settleReconcileTask?.cancel()
        settleReconcileTask = Task { @MainActor in
            await store.reorderQueuedPromptsAsync(
                hostId: capturedHostId,
                agentId: capturedAgentId,
                orderedIds: orderedIds
            )
            guard !Task.isCancelled,
                  dragEpoch == epoch,
                  dragSession == nil,
                  hostId == capturedHostId,
                  agentId == capturedAgentId else {
                return
            }
            optimisticOrder = nil
        }
    }

    private func flushPendingSettleIfNeeded() {
        guard let pending = pendingSettleOrder else { return }
        pendingSettleOrder = nil
        dragEpoch &+= 1
        let epoch = dragEpoch
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            dragSession = nil
        }
        dispatchReorderAndReconcile(
            reorderedItems: pending,
            capturedHostId: hostId,
            capturedAgentId: agentId,
            epoch: epoch
        )
    }

    private func handleDragChanged(queueId: String, rawTranslationY: CGFloat) {
        if dragSession?.isSettling == true {
            flushPendingSettleIfNeeded()
        }
        let items = displayItems
        guard items.count > 1 else { return }

        if var active = dragSession, active.queueId == queueId {
            let clamped = OrbitMacQueuedReorderMath.clampDelta(
                rawTranslationY,
                fromIndex: active.fromIndex,
                count: items.count
            )
            let nextOver = OrbitMacQueuedReorderMath.targetIndex(
                fromIndex: active.fromIndex,
                translationY: clamped,
                count: items.count
            )
            active.translationY = clamped
            active.overIndex = nextOver
            dragSession = active
            return
        }

        guard let startIdx = items.firstIndex(where: { $0.queueId == queueId }) else { return }
        dragEpoch &+= 1
        let clamped = OrbitMacQueuedReorderMath.clampDelta(
            rawTranslationY,
            fromIndex: startIdx,
            count: items.count
        )
        let nextOver = OrbitMacQueuedReorderMath.targetIndex(
            fromIndex: startIdx,
            translationY: clamped,
            count: items.count
        )
        dragSession = OrbitQueuedDragSession(
            queueId: queueId,
            fromIndex: startIdx,
            overIndex: nextOver,
            translationY: clamped,
            isSettling: false
        )
    }

    private func handleDragEnded(queueId: String, rawTranslationY: CGFloat) {
        guard var session = dragSession, session.queueId == queueId else { return }
        let items = displayItems
        let clamped = OrbitMacQueuedReorderMath.clampDelta(
            rawTranslationY,
            fromIndex: session.fromIndex,
            count: items.count
        )
        let targetIdx = OrbitMacQueuedReorderMath.targetIndex(
            fromIndex: session.fromIndex,
            translationY: clamped,
            count: items.count
        )
        session.overIndex = targetIdx

        let epoch = dragEpoch &+ 1
        dragEpoch = epoch
        let capturedHostId = hostId
        let capturedAgentId = agentId

        if targetIdx != session.fromIndex {
            let reorderedItems = OrbitMacQueuedReorderMath.reordered(
                items,
                fromIndex: session.fromIndex,
                toIndex: targetIdx
            )
            let settleDelta = CGFloat(targetIdx - session.fromIndex) * OrbitMacQueuedReorderMath.rowPitch

            if reduceMotion {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    dragSession = nil
                    pendingSettleOrder = nil
                }
                dispatchReorderAndReconcile(
                    reorderedItems: reorderedItems,
                    capturedHostId: capturedHostId,
                    capturedAgentId: capturedAgentId,
                    epoch: epoch
                )
                return
            }

            pendingSettleOrder = reorderedItems
            withAnimation(.easeOut(duration: 0.13), completionCriteria: .removed) {
                session.translationY = settleDelta
                session.isSettling = true
                dragSession = session
            } completion: {
                MainActor.assumeIsolated {
                    guard dragEpoch == epoch,
                          pendingSettleOrder != nil,
                          hostId == capturedHostId,
                          agentId == capturedAgentId else {
                        return
                    }
                    pendingSettleOrder = nil
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        dragSession = nil
                    }
                    dispatchReorderAndReconcile(
                        reorderedItems: reorderedItems,
                        capturedHostId: capturedHostId,
                        capturedAgentId: capturedAgentId,
                        epoch: epoch
                    )
                }
            }
        } else {
            pendingSettleOrder = nil
            if reduceMotion {
                dragSession = nil
                return
            }
            withAnimation(.easeOut(duration: 0.12), completionCriteria: .removed) {
                session.translationY = 0
                session.isSettling = true
                dragSession = session
            } completion: {
                MainActor.assumeIsolated {
                    guard dragEpoch == epoch else { return }
                    dragSession = nil
                }
            }
        }
    }

    private func moveItem(fromIndex: Int, toIndex: Int) {
        let items = displayItems
        guard fromIndex != toIndex,
              items.indices.contains(fromIndex),
              items.indices.contains(toIndex) else {
            return
        }
        dragEpoch &+= 1
        let epoch = dragEpoch
        let reorderedItems = OrbitMacQueuedReorderMath.reordered(items, fromIndex: fromIndex, toIndex: toIndex)
        dispatchReorderAndReconcile(
            reorderedItems: reorderedItems,
            capturedHostId: hostId,
            capturedAgentId: agentId,
            epoch: epoch
        )
    }
}
