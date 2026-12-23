import AppKit
import SwiftUI

// MARK: - Unified Plan-A Live-Swap Drag-Reorder Engine (Queue, Sidebar & Inspector Tabs)

/// Represents one draggable slot along a single axis (vertical Y for Queue/Sidebar, horizontal X for Tabs).
public struct OrbitLiveSwapSlot: Equatable, Sendable {
    public let id: String
    public let origin: CGFloat
    public let size: CGFloat
    public let trailingGap: CGFloat

    public init(id: String, origin: CGFloat, size: CGFloat, trailingGap: CGFloat) {
        self.id = id
        self.origin = origin
        self.size = size
        self.trailingGap = trailingGap
    }

    public var end: CGFloat { origin + size }
    public var mid: CGFloat { origin + size * 0.5 }
    public var span: CGFloat { size + trailingGap }
}

/// Shared pure displacement math for Plan-A live-swap reordering across uniform and variable-size items.
/// Keeps `ForEach` identity stable during an active drag while neighbors glide smoothly into vacated slots.
public enum OrbitLiveSwapMath {
    public static let dragThresholdPt: CGFloat = 4.0
    public static let settleDuration: TimeInterval = 0.13
    public static let rollbackDuration: TimeInterval = 0.12
    public static let neighborSpring: Animation = .interactiveSpring(response: 0.20, dampingFraction: 0.86)

    public static func uniformSlots(
        ids: [String],
        itemSize: CGFloat,
        spacing: CGFloat
    ) -> [OrbitLiveSwapSlot] {
        let pitch = itemSize + spacing
        return ids.enumerated().map { idx, id in
            OrbitLiveSwapSlot(
                id: id,
                origin: CGFloat(idx) * pitch,
                size: itemSize,
                trailingGap: spacing
            )
        }
    }

    public static func variableSlots(
        _ entries: [(id: String, size: CGFloat)],
        spacing: CGFloat
    ) -> [OrbitLiveSwapSlot] {
        var slots: [OrbitLiveSwapSlot] = []
        slots.reserveCapacity(entries.count)
        var cursor: CGFloat = 0
        for (idx, entry) in entries.enumerated() {
            let safeSize = max(1, entry.size)
            let gap = idx < entries.count - 1 ? max(0, spacing) : 0
            slots.append(OrbitLiveSwapSlot(id: entry.id, origin: cursor, size: safeSize, trailingGap: gap))
            cursor += safeSize + gap
        }
        return slots
    }

    public static func clampDelta(
        _ delta: CGFloat,
        fromIndex: Int,
        slots: [OrbitLiveSwapSlot]
    ) -> CGFloat {
        guard slots.count > 1,
              slots.indices.contains(fromIndex),
              let first = slots.first,
              let last = slots.last else {
            return 0
        }
        let minDelta = first.origin - slots[fromIndex].origin
        let maxDelta = last.end - slots[fromIndex].end
        return min(max(delta, minDelta), maxDelta)
    }

    public static func targetIndex(
        fromIndex: Int,
        delta: CGFloat,
        slots: [OrbitLiveSwapSlot]
    ) -> Int {
        guard slots.count > 1, slots.indices.contains(fromIndex) else {
            return max(0, min(fromIndex, max(0, slots.count - 1)))
        }
        let clamped = clampDelta(delta, fromIndex: fromIndex, slots: slots)
        guard clamped != 0 else { return fromIndex }

        let dragged = slots[fromIndex]
        if clamped > 0 {
            let movedTrailing = dragged.end + clamped
            var target = fromIndex
            if fromIndex + 1 < slots.count {
                for idx in (fromIndex + 1)..<slots.count {
                    let threshold = slots[idx].mid - slots[idx - 1].trailingGap * 0.5
                    if movedTrailing >= threshold {
                        target = idx
                    } else {
                        break
                    }
                }
            }
            return target
        } else {
            let movedLeading = dragged.origin + clamped
            var target = fromIndex
            if fromIndex > 0 {
                for idx in stride(from: fromIndex - 1, through: 0, by: -1) {
                    let threshold = slots[idx].mid + slots[idx].trailingGap * 0.5
                    if movedLeading <= threshold {
                        target = idx
                    } else {
                        break
                    }
                }
            }
            return target
        }
    }

    public static func neighborOffset(
        index: Int,
        fromIndex: Int,
        overIndex: Int,
        slots: [OrbitLiveSwapSlot]
    ) -> CGFloat {
        guard index != fromIndex,
              fromIndex != overIndex,
              slots.indices.contains(fromIndex) else {
            return 0
        }
        let draggedAdvance: CGFloat = {
            if fromIndex < overIndex {
                if fromIndex + 1 < slots.count {
                    return slots[fromIndex + 1].origin - slots[fromIndex].origin
                }
                return slots[fromIndex].span
            } else {
                if fromIndex > 0 {
                    return slots[fromIndex].origin - slots[fromIndex - 1].end + slots[fromIndex].size
                }
                return slots[fromIndex].span
            }
        }()
        if fromIndex < overIndex, index > fromIndex, index <= overIndex {
            return -draggedAdvance
        }
        if fromIndex > overIndex, index >= overIndex, index < fromIndex {
            return draggedAdvance
        }
        return 0
    }

    public static func settleDelta(
        fromIndex: Int,
        targetIndex: Int,
        slots: [OrbitLiveSwapSlot]
    ) -> CGFloat {
        guard fromIndex != targetIndex,
              slots.indices.contains(fromIndex),
              slots.indices.contains(targetIndex) else {
            return 0
        }
        if fromIndex < targetIndex {
            return slots[targetIndex].end - slots[fromIndex].end
        }
        return slots[targetIndex].origin - slots[fromIndex].origin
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

/// Manages local `Escape` key and window/application resign rollback monitors strictly while an
/// inline live-swap drag session is active, guaranteeing zero dangling `NSEvent` monitors on teardown.
@MainActor
final class OrbitLiveSwapInterruptMonitor {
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

/// Canonical lifted-surface appearance shared by every live-swap draggable row, project block, and tab.
/// Mirrors `OrbitMacComposerQueueRowView`'s tactile lift (`elevated` fill, hairline stroke, `1.01x` scale, soft shadow).
private struct OrbitLiveSwapLiftSurfaceModifier: ViewModifier {
    let isDragged: Bool
    let isSettling: Bool
    let cornerRadius: CGFloat
    let palette: OrbitPalette

    func body(content: Content) -> some View {
        content
            .background {
                if isDragged {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(palette.elevated)
                }
            }
            .overlay {
                if isDragged {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
            .scaleEffect(isDragged && !isSettling ? 1.01 : 1.0)
            .shadow(
                color: isDragged
                    ? Color.black.opacity(palette.isDark ? 0.34 : 0.14)
                    : Color.clear,
                radius: isDragged ? 8 : 0,
                x: 0,
                y: isDragged ? 3 : 0
            )
    }
}

extension View {
    func orbitLiveSwapLiftSurface(
        isDragged: Bool,
        isSettling: Bool,
        cornerRadius: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        modifier(
            OrbitLiveSwapLiftSurfaceModifier(
                isDragged: isDragged,
                isSettling: isSettling,
                cornerRadius: cornerRadius,
                palette: palette
            )
        )
    }
}
