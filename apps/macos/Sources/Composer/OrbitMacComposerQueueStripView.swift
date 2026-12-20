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

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var optimisticOrder: [FfiQueuedPrompt]? = nil
    @State private var dragSession: OrbitQueuedDragSession? = nil
    @State private var dragEpoch: UInt64 = 0
    @State private var pendingSettleOrder: [FfiQueuedPrompt]? = nil
    @State private var settleReconcileTask: Task<Void, Never>? = nil
    @State private var dragInterruptMonitor = OrbitQueuedDragInterruptMonitor()

    private static let dragCoordinateSpaceName = "orbitQueueShelfSpace"

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hostId: String,
        agentId: String,
        queuedPrompts: [FfiQueuedPrompt]
    ) {
        self.store = store
        self.preferences = preferences
        self.hostId = hostId
        self.agentId = agentId
        self.queuedPrompts = queuedPrompts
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
            let resolvedCwd = store.activeCwd
            let core = store.session?.core

            ScrollView(.vertical, showsIndicators: true) {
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
                                store.openMediaGallery(entries: entries, initialIndex: initialIndex)
                            },
                            onSteer: {
                                store.steerQueuedPrompt(hostId: hostId, agentId: agentId, queueId: item.queueId)
                            },
                            onEdit: {
                                store.editQueuedPrompt(hostId: hostId, agentId: agentId, item: item)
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
            .frame(maxHeight: 156)
            .orbitLiquidGlassSurface(cornerRadius: 16)
            .environment(\.orbitPalette, palette)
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

    /// Commits a reordered queue list to `store.reorderQueuedPrompts` and schedules deterministic
    /// settlement of `optimisticOrder` after `OrbitCoreExecutor`'s `.userInitiated` lane drains, so
    /// `optimisticOrder` clears even when `reorderQueuedPrompts` is a no-op or fails.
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
        store.reorderQueuedPrompts(
            hostId: capturedHostId,
            agentId: capturedAgentId,
            orderedIds: orderedIds
        )
        settleReconcileTask?.cancel()
        settleReconcileTask = Task { @MainActor in
            // Wait behind `core.reorderQueuedPrompts` + `fleet.refreshHostDetail` on the serial
            // `.userInitiated` lane, plus one main-actor yield for `syncDerivedActiveState()`.
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {}
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {}
            await Task.yield()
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

private struct OrbitMacQueuedImageThumbView: View {
    let badge: FfiPromptBadge
    let hostId: String
    let cwd: String
    let isLocalHost: Bool
    let core: OrbitMobileCore?
    let overflowCount: Int
    let tooltip: String
    let palette: OrbitPalette
    let onTap: (() -> Void)?

    @State private var loadedImage: NSImage? = nil

    private var rawBadgePath: String {
        badge.path ?? ""
    }

    private var hasBadgePath: Bool {
        !rawBadgePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var resolvedLocalPath: String? {
        guard isLocalHost else { return nil }
        return OrbitMacComposerThumbnailCache.resolveLocalFilePath(rawBadgePath, baseCwd: cwd)
    }

    private var cacheKey: String {
        "\(hostId)::\(resolvedLocalPath ?? rawBadgePath)"
    }

    private var resolvedImage: NSImage? {
        if let loadedImage { return loadedImage }
        guard hasBadgePath else { return nil }
        return OrbitMacComposerThumbnailCache.shared.image(forKey: cacheKey)
    }

    var body: some View {
        let content = ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(palette.recessed)

            if let image = resolvedImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 20, height: 20)
                    .clipped()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }

            if overflowCount > 0 {
                Color.black.opacity(0.55)
                Text("+\(overflowCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white)
            }
        }
        .frame(width: 20, height: 20)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .help(tooltip)
        .task(id: "\(hostId)::\(cwd)::\(rawBadgePath)") {
            await loadThumbnailIfNeeded()
        }

        if let onTap, hasBadgePath {
            Button(action: onTap) {
                content
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
        } else {
            content
        }
    }

    private func loadThumbnailIfNeeded() async {
        let path = rawBadgePath
        guard hasBadgePath else {
            loadedImage = nil
            return
        }
        let localPath = resolvedLocalPath
        let key = "\(hostId)::\(localPath ?? path)"
        if let cached = OrbitMacComposerThumbnailCache.shared.image(forKey: key) {
            loadedImage = cached
            return
        }
        if isLocalHost,
           let localPath,
           FileManager.default.fileExists(atPath: localPath) {
            let localImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(
                    fromFileURL: URL(fileURLWithPath: localPath),
                    maxPixelSize: 64
                )
            }.value
            guard !Task.isCancelled else { return }
            if let localImg {
                OrbitMacComposerThumbnailCache.shared.store(localImg, forKey: key)
                loadedImage = localImg
                return
            }
        }
        guard let core, !hostId.isEmpty else { return }
        let resolvedCwd = cwd.isEmpty ? "~" : cwd
        let targetHostId = hostId
        do {
            let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.resolveMediaUrl(hostId: targetHostId, cwd: resolvedCwd, path: path)
            }
            guard !Task.isCancelled, let url = URL(string: resolved.url) else { return }
            let (data, _) = try await URLSession.shared.data(from: url)
            let remoteImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: data, maxPixelSize: 64)
            }.value
            guard !Task.isCancelled else { return }
            if let remoteImg {
                OrbitMacComposerThumbnailCache.shared.store(remoteImg, forKey: key)
                loadedImage = remoteImg
            }
        } catch {
            // Keep placeholder icon gracefully on transient network/media failures.
        }
    }
}

private struct OrbitQueuedTextActionButton: View {
    let title: String
    let tooltip: String
    let baseColor: Color
    let hoverColor: Color
    let hoverBackground: Color
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHovered ? hoverColor : baseColor)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(
                    isHovered ? hoverBackground : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

private struct OrbitMacQueuedPromptRowView: View {
    let item: FfiQueuedPrompt
    let hostId: String
    let cwd: String
    let isLocalHost: Bool
    let core: OrbitMobileCore?
    let canDrag: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let hideSteer: Bool
    let isDragged: Bool
    let isSettling: Bool
    let isAnyDragging: Bool
    let palette: OrbitPalette
    let dragCoordinateSpaceName: String
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void
    let onOpenImageGallery: ([(pathOrUrl: String, alt: String, mediaKind: String)], Int) -> Void
    let onSteer: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let imageBadges = item.badges.filter { $0.kind == "image" }
        let otherBadges = item.badges.filter { $0.kind != "image" }
        let visibleImages = Array(imageBadges.prefix(3))
        let extraImages = max(0, imageBadges.count - visibleImages.count)
        let visibleBadges = Array(otherBadges.prefix(2))
        let extraBadges = max(0, otherBadges.count - visibleBadges.count)
        let trimmedText = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        let showGrip = canDrag && (isDragged || (isHovered && !isAnyDragging))
        let galleryEntries: [(pathOrUrl: String, alt: String, mediaKind: String)] = imageBadges.compactMap { badge in
            let path = (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            return (pathOrUrl: path, alt: badge.label, mediaKind: "image")
        }

        HStack(spacing: 6) {
            // Draggable leading & content region (single-item queues disable drag completely)
            leadingContent(
                imageBadges: imageBadges,
                visibleImages: visibleImages,
                extraImages: extraImages,
                visibleBadges: visibleBadges,
                extraBadges: extraBadges,
                trimmedText: trimmedText,
                showGrip: showGrip,
                galleryEntries: galleryEntries
            )
            .orbitGrabCursor(enabled: canDrag, isDragging: isDragged && !isSettling)
            .modifier(
                OrbitOptionalVerticalDragModifier(
                    enabled: canDrag,
                    coordinateSpaceName: dragCoordinateSpaceName,
                    onChanged: onDragChanged,
                    onEnded: onDragEnded
                )
            )

            // Right Action Cluster: plain-text [Steer] [Edit] + compact [✕]
            HStack(spacing: 2) {
                if !hideSteer {
                    OrbitQueuedTextActionButton(
                        title: OrbitL10n.tr("composer.steerAction", defaultValue: "Steer"),
                        tooltip: OrbitL10n.tr("Steer active agent immediately with this queued prompt"),
                        baseColor: palette.fgSecondary,
                        hoverColor: palette.fgPrimary,
                        hoverBackground: palette.subtleFill,
                        action: onSteer
                    )
                }

                OrbitQueuedTextActionButton(
                    title: OrbitL10n.tr("Edit"),
                    tooltip: OrbitL10n.tr("Edit queued prompt in composer"),
                    baseColor: palette.fgMuted,
                    hoverColor: palette.fgPrimary,
                    hoverBackground: palette.subtleFill,
                    action: onEdit
                )

                OrbitShelfIconButton(
                    symbol: "xmark",
                    tooltip: OrbitL10n.tr("Remove from queue"),
                    disabled: false,
                    action: onRemove
                )
                .orbitPointingHandCursor()
            }
            .opacity(isAnyDragging ? 0.45 : 1.0)
            .allowsHitTesting(!isAnyDragging)
        }
        .padding(.horizontal, 7)
        .frame(height: OrbitMacQueuedReorderMath.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    isDragged
                        ? palette.elevated
                        : ((isHovered && !isAnyDragging) ? palette.subtleFill.opacity(0.85) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isDragged ? palette.borderDefault : Color.clear,
                    lineWidth: 0.5
                )
        )
        .scaleEffect(isDragged && !isSettling ? 1.01 : 1.0)
        .shadow(
            color: isDragged
                ? Color.black.opacity(palette.isDark ? 0.34 : 0.14)
                : Color.clear,
            radius: isDragged ? 8 : 0,
            x: 0,
            y: isDragged ? 3 : 0
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            if !hideSteer {
                Button {
                    onSteer()
                } label: {
                    Label(OrbitL10n.tr("composer.steerAction", defaultValue: "Steer"), systemImage: "bolt.fill")
                }
            }
            Button {
                onEdit()
            } label: {
                Label(OrbitL10n.tr("Edit in Composer"), systemImage: "pencil")
            }
            if canDrag {
                Divider()
                Button {
                    onMoveUp()
                } label: {
                    Label(OrbitL10n.tr("Move Up"), systemImage: "arrow.up")
                }
                .disabled(!canMoveUp)
                Button {
                    onMoveDown()
                } label: {
                    Label(OrbitL10n.tr("Move Down"), systemImage: "arrow.down")
                }
                .disabled(!canMoveDown)
            }
            Divider()
            Button(role: .destructive) {
                onRemove()
            } label: {
                Label(OrbitL10n.tr("Remove"), systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func leadingContent(
        imageBadges: [FfiPromptBadge],
        visibleImages: [FfiPromptBadge],
        extraImages: Int,
        visibleBadges: [FfiPromptBadge],
        extraBadges: Int,
        trimmedText: String,
        showGrip: Bool,
        galleryEntries: [(pathOrUrl: String, alt: String, mediaKind: String)]
    ) -> some View {
        HStack(spacing: 6) {
            // Static arrow when single-item; crossfade to drag grip on hover/drag when multi-item
            ZStack {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgFaint)
                    .opacity(showGrip ? 0 : 1)
                if canDrag {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isDragged ? palette.fgPrimary : palette.fgSecondary)
                        .opacity(showGrip ? 1 : 0)
                }
            }
            .frame(width: 14, height: 14)

            // Real 20×20 inline image thumbnails (up to 3 + overflow badge, click to Lightbox preview)
            if !visibleImages.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(visibleImages.enumerated()), id: \.offset) { idx, badge in
                        let isLastOverflow = idx == visibleImages.count - 1 && extraImages > 0
                        let badgePath = (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let galleryIdx = galleryEntries.firstIndex(where: { $0.pathOrUrl == badgePath }) ?? 0
                        OrbitMacQueuedImageThumbView(
                            badge: badge,
                            hostId: hostId,
                            cwd: cwd,
                            isLocalHost: isLocalHost,
                            core: core,
                            overflowCount: isLastOverflow ? extraImages : 0,
                            tooltip: isLastOverflow
                                ? OrbitL10n.fmt("%d images", imageBadges.count)
                                : badge.label,
                            palette: palette,
                            onTap: galleryEntries.isEmpty
                                ? nil
                                : { onOpenImageGallery(galleryEntries, galleryIdx) }
                        )
                    }
                }
            }

            // Directive & context badges (up to 2 + overflow)
            ForEach(Array(visibleBadges.enumerated()), id: \.offset) { _, badge in
                HStack(spacing: 3) {
                    if let symbol = badgeSymbol(for: badge) {
                        Image(systemName: symbol)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Text(badge.label)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .frame(maxWidth: trimmedText.isEmpty ? 156 : 112)
            }

            if extraBadges > 0 {
                Text("+\(extraBadges)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }

            // Truncated queued prompt text
            if !trimmedText.isEmpty {
                Text(trimmedText)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(trimmedText)
            } else if !imageBadges.isEmpty {
                Text(
                    imageBadges.count == 1
                        ? OrbitL10n.tr("1 image")
                        : OrbitL10n.fmt("%d images", imageBadges.count)
                )
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func badgeSymbol(for badge: FfiPromptBadge) -> String? {
        switch badge.kind {
        case "slash":
            return OrbitSlashCommandLogic.sfSymbolName(id: OrbitSlashCommandLogic.normalizeDirectiveLabel(badge.label))
        case "skill": return "sparkles"
        case "command": return "terminal"
        case "folder": return "folder"
        case "pr": return "arrow.triangle.pull"
        case "web": return "globe"
        case "file": return "doc.text"
        default: return nil
        }
    }
}

private struct OrbitOptionalVerticalDragModifier: ViewModifier {
    let enabled: Bool
    let coordinateSpaceName: String
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .named(coordinateSpaceName))
                    .onChanged { value in
                        onChanged(value.translation.height)
                    }
                    .onEnded { value in
                        onEnded(value.translation.height)
                    }
            )
        } else {
            content
        }
    }
}
