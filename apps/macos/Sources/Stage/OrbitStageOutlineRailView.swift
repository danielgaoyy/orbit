import AppKit
import Foundation
import Observation
import SwiftUI

// MARK: - Serene Leading-Edge macOS 26 Liquid Glass Jump Rail

struct OrbitStageOutlineRailView: View {
    @Bindable var model: OrbitStageOutlineRailModel
    let onJumpToBlock: (String) -> Void
    var onJumpToUnloadedSeq: ((UInt64) -> Void)? = nil
    var preferences: OrbitMacWindowPreferences? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Keyed by stable `turnKey` (never slot index) so appending turns past 17 never stales
    /// `.equatable()` row closures or shifts the hovered tick to the wrong prompt.
    @State private var hoveredTurnKey: String? = nil
    @State private var lastPreviewTickIndex: Int = 0
    @State private var isPreviewGliding: Bool = false
    @State private var isClusterHovered: Bool = false
    @State private var isPopoverHovered: Bool = false
    @State private var isEarlierPinned: Bool = false
    @State private var previewDismissTask: Task<Void, Never>? = nil
    @State private var earlierCloseTask: Task<Void, Never>? = nil
    @State private var tickIntentCloseEarlierTask: Task<Void, Never>? = nil

    var body: some View {
        let partition = model.partition
        let shouldShow = model.isVisible && partition.totalCount >= 2
        let resolvedPalette = preferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)

        Group {
            if shouldShow {
                GeometryReader { proxy in
                    let hostSize = proxy.size
                    let activeTurnKey = model.activeTurnKey
                    let jumpingTurnKey = model.jumpingTurnKey
                    let isEarlierOpen = model.isEarlierPopoverOpen && partition.hasEarlier
                    let hoveredIdx = hoveredTurnKey.flatMap { partition.recentIndex(of: $0) }
                    let resolvedPreviewIdx = hoveredIdx ?? min(lastPreviewTickIndex, max(0, partition.recent.count - 1))
                    let currentPreviewY = OrbitStageOutlineLayout.previewCenterY(
                        inHostSize: hostSize,
                        tickIndex: resolvedPreviewIdx,
                        recentCount: partition.recent.count,
                        hasEarlier: partition.hasEarlier
                    )

                    ZStack(alignment: .topLeading) {
                        // 1. Leading-Edge Vertical Rail (Optional 3-bar Earlier cluster + up to 17 recent ticks)
                        // Vertically centered via layout frame (not `.offset`) so AppKit hitTest,
                        // NSTrackingArea hover rects, and VoiceOver frames align 1:1 with geometry math.
                        VStack(alignment: .leading, spacing: 0) {
                            if partition.hasEarlier {
                                OrbitOutlineEarlierClusterButton(
                                    earlierCount: partition.earlier.count,
                                    isActiveInEarlier: partition.isActiveInEarlier(activeTurnKey),
                                    isJumpingInEarlier: partition.isActiveInEarlier(jumpingTurnKey),
                                    isHovered: isClusterHovered,
                                    isOpen: isEarlierOpen,
                                    reduceMotion: reduceMotion,
                                    onHoverChanged: { hovering in
                                        handleClusterHover(hovering)
                                    },
                                    onTap: {
                                        handleClusterTap()
                                    }
                                )
                                .equatable()
                                .padding(.bottom, OrbitStageOutlineLayout.earlierClusterBottomGap)
                            }

                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(partition.recent.enumerated()), id: \.element.id) { idx, entry in
                                    let isActive = entry.turnKey == activeTurnKey
                                    let isJumping = entry.turnKey == jumpingTurnKey
                                    let metrics = OrbitStageOutlineLayout.tickMetrics(
                                        index: idx,
                                        hoveredIndex: isEarlierOpen ? nil : hoveredIdx,
                                        isActive: isActive,
                                        isJumping: isJumping
                                    )
                                    let entryTurnKey = entry.turnKey
                                    OrbitOutlineTickRow(
                                        entry: entry,
                                        metrics: metrics,
                                        isActive: isActive,
                                        reduceMotion: reduceMotion,
                                        onHoverChanged: { hovering in
                                            handleTickHover(
                                                turnKey: entryTurnKey,
                                                hovering: hovering
                                            )
                                        },
                                        onSelect: {
                                            jumpTo(entry)
                                        }
                                    )
                                    .equatable()
                                }
                            }
                            .onHover { hovering in
                                if !hovering {
                                    tickIntentCloseEarlierTask?.cancel()
                                    tickIntentCloseEarlierTask = nil
                                    clearTickHoverImmediately()
                                }
                            }
                        }
                        .padding(.vertical, OrbitStageOutlineLayout.railVerticalPadding)
                        .padding(.leading, OrbitStageOutlineLayout.railLeadingPadding)
                        .frame(height: hostSize.height, alignment: .leading)

                        // 2. Non-Interactive Gliding Liquid Glass Preview Pill (mounted ONLY while hovering a tick).
                        // Positioning lives on the outer anchor so `.transition(.scale(...))` pivots strictly
                        // around the pill's own leading edge with zero vertical drift toward y = 0.
                        Color.clear
                            .frame(
                                width: OrbitStageOutlineLayout.previewMaxWidth,
                                height: 0,
                                alignment: .leading
                            )
                            .overlay(alignment: .leading) {
                                if !isEarlierOpen,
                                   let idx = hoveredIdx,
                                   idx < partition.recent.count {
                                    let entry = partition.recent[idx]
                                    OrbitOutlineGlidingPreviewCard(
                                        entry: entry,
                                        isActive: entry.turnKey == activeTurnKey
                                    )
                                    .equatable()
                                    .transition(
                                        .opacity.combined(
                                            with: .scale(scale: 0.96, anchor: .leading)
                                        )
                                    )
                                }
                            }
                            .offset(
                                x: OrbitStageOutlineLayout.previewLeadingX,
                                y: currentPreviewY
                            )
                            .animation(
                                isPreviewGliding
                                    ? OrbitMotion.resolve(.easeOut(duration: 0.10), reduceMotion: reduceMotion)
                                    : nil,
                                value: currentPreviewY
                            )
                            .allowsHitTesting(false)

                        // 3. Lazy Scrollable `Earlier` Liquid Glass Popover (mounted ONLY when open).
                        // Outer anchor positions at `(popoverHitBridgeMinX, popRect.minY)` so `.transition(.scale)`
                        // pivots at the popover's own top-leading corner and bridge starts flush at x = 28 (zero tick overlap).
                        if partition.hasEarlier {
                            let popRect = OrbitStageOutlineLayout.popoverVisualRect(
                                inHostSize: hostSize,
                                earlierCount: partition.earlier.count,
                                recentCount: partition.recent.count
                            )
                            let bridgeWidth = max(0, popRect.minX - OrbitStageOutlineLayout.popoverHitBridgeMinX)

                            Color.clear
                                .frame(width: 0, height: 0)
                                .overlay(alignment: .topLeading) {
                                    if isEarlierOpen {
                                        HStack(alignment: .top, spacing: 0) {
                                            Color.clear
                                                .frame(width: bridgeWidth, height: popRect.height)
                                                .contentShape(Rectangle())

                                            OrbitOutlineEarlierPopover(
                                                earlier: partition.earlier,
                                                activeTurnKey: activeTurnKey,
                                                isActiveInEarlier: partition.isActiveInEarlier(activeTurnKey),
                                                jumpingTurnKey: jumpingTurnKey,
                                                width: popRect.width,
                                                height: popRect.height,
                                                onSelect: { entry in
                                                    closeEarlierPopoverImmediately()
                                                    jumpTo(entry)
                                                }
                                            )
                                        }
                                        .onHover { hovering in
                                            handlePopoverHover(hovering)
                                        }
                                        .transition(
                                            .opacity.combined(
                                                with: .scale(scale: 0.96, anchor: .topLeading)
                                            )
                                        )
                                    }
                                }
                                .padding(.leading, OrbitStageOutlineLayout.popoverHitBridgeMinX)
                                .padding(.top, popRect.minY)
                        }
                    }
                    .frame(width: hostSize.width, height: hostSize.height, alignment: .topLeading)
                }
            }
        }
        .onChange(of: model.dismissTransientNonce) { _, _ in
            dismissAllLocalHover()
        }
        .onDisappear {
            dismissAllLocalHover()
            model.isEarlierPopoverOpen = false
        }
        .onChange(of: shouldShow) { _, visible in
            if !visible {
                dismissAllLocalHover()
                model.isEarlierPopoverOpen = false
            }
        }
        .onChange(of: model.isEarlierPopoverOpen) { _, open in
            if !open {
                earlierCloseTask?.cancel()
                earlierCloseTask = nil
                tickIntentCloseEarlierTask?.cancel()
                tickIntentCloseEarlierTask = nil
                isPopoverHovered = false
                isClusterHovered = false
                isEarlierPinned = false
            }
        }
        .onChange(of: partition) { _, newPartition in
            if let key = hoveredTurnKey, newPartition.recentIndex(of: key) == nil {
                clearTickHoverImmediately()
            }
        }
        .environment(\.orbitPalette, resolvedPalette)
    }

    // MARK: - Interaction State Machine

    private func handleTickHover(turnKey: String, hovering: Bool) {
        if hovering {
            previewDismissTask?.cancel()
            previewDismissTask = nil

            if model.isEarlierPopoverOpen {
                // Grace delay prevents diagonal pointer movement from the Earlier cluster across
                // Tick 0 into the popover from slamming the popover closed unintentionally.
                tickIntentCloseEarlierTask?.cancel()
                tickIntentCloseEarlierTask = Task { @MainActor in
                    do {
                        try await Task.sleep(nanoseconds: 140_000_000)
                    } catch {
                        return
                    }
                    guard !isPopoverHovered && !isClusterHovered else { return }
                    if model.isEarlierPopoverOpen {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            model.isEarlierPopoverOpen = false
                        }
                    }
                    activateTickPreview(turnKey: turnKey)
                }
                return
            }

            activateTickPreview(turnKey: turnKey)
        } else {
            tickIntentCloseEarlierTask?.cancel()
            tickIntentCloseEarlierTask = nil
            if hoveredTurnKey == turnKey {
                // Brief 40ms grace avoids flicker when SwiftUI emits leave(i) before enter(i+1).
                previewDismissTask?.cancel()
                previewDismissTask = Task { @MainActor in
                    do {
                        try await Task.sleep(nanoseconds: 40_000_000)
                    } catch {
                        return
                    }
                    if hoveredTurnKey == turnKey {
                        OrbitMotion.withResolvedAnimation(.easeOut(duration: 0.095), reduceMotion: reduceMotion) {
                            hoveredTurnKey = nil
                        }
                        isPreviewGliding = false
                        model.isPreviewActive = false
                    }
                }
            }
        }
    }

    private func activateTickPreview(turnKey: String) {
        guard let idx = model.partition.recentIndex(of: turnKey) else { return }
        let wasOpen = hoveredTurnKey != nil
        isPreviewGliding = wasOpen
        lastPreviewTickIndex = idx
        if hoveredTurnKey != turnKey {
            let anim: Animation = wasOpen ? .easeOut(duration: 0.10) : OrbitMotion.fast
            OrbitMotion.withResolvedAnimation(anim, reduceMotion: reduceMotion) {
                hoveredTurnKey = turnKey
            }
        }
        model.isPreviewActive = true
    }

    private func clearTickHoverImmediately() {
        previewDismissTask?.cancel()
        previewDismissTask = nil
        if hoveredTurnKey != nil {
            OrbitMotion.withResolvedAnimation(.easeOut(duration: 0.095), reduceMotion: reduceMotion) {
                hoveredTurnKey = nil
            }
        }
        isPreviewGliding = false
        model.isPreviewActive = false
    }

    private func handleClusterHover(_ hovering: Bool) {
        isClusterHovered = hovering
        if hovering {
            earlierCloseTask?.cancel()
            earlierCloseTask = nil
            tickIntentCloseEarlierTask?.cancel()
            tickIntentCloseEarlierTask = nil
            clearTickHoverImmediately()
            if !model.isEarlierPopoverOpen {
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    model.isEarlierPopoverOpen = true
                }
            }
        } else {
            scheduleEarlierCloseIfUnhovered()
        }
    }

    private func handlePopoverHover(_ hovering: Bool) {
        isPopoverHovered = hovering
        if hovering {
            earlierCloseTask?.cancel()
            earlierCloseTask = nil
            tickIntentCloseEarlierTask?.cancel()
            tickIntentCloseEarlierTask = nil
        } else {
            scheduleEarlierCloseIfUnhovered()
        }
    }

    /// Hovering the 3-bar cluster opens `Earlier` transiently; clicking while open pins it instead
    /// of immediately slamming it shut, and clicking again while pinned closes it cleanly.
    private func handleClusterTap() {
        earlierCloseTask?.cancel()
        earlierCloseTask = nil
        tickIntentCloseEarlierTask?.cancel()
        tickIntentCloseEarlierTask = nil
        clearTickHoverImmediately()
        if !model.isEarlierPopoverOpen {
            isEarlierPinned = true
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                model.isEarlierPopoverOpen = true
            }
        } else if !isEarlierPinned {
            isEarlierPinned = true
        } else {
            closeEarlierPopoverImmediately()
        }
    }

    private func scheduleEarlierCloseIfUnhovered() {
        guard !isEarlierPinned else { return }
        earlierCloseTask?.cancel()
        earlierCloseTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            if !isEarlierPinned && !isClusterHovered && !isPopoverHovered && model.isEarlierPopoverOpen {
                OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                    model.isEarlierPopoverOpen = false
                }
            }
        }
    }

    private func closeEarlierPopoverImmediately() {
        earlierCloseTask?.cancel()
        earlierCloseTask = nil
        tickIntentCloseEarlierTask?.cancel()
        tickIntentCloseEarlierTask = nil
        isClusterHovered = false
        isPopoverHovered = false
        isEarlierPinned = false
        if model.isEarlierPopoverOpen {
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                model.isEarlierPopoverOpen = false
            }
        }
    }

    private func dismissAllLocalHover() {
        previewDismissTask?.cancel()
        previewDismissTask = nil
        earlierCloseTask?.cancel()
        earlierCloseTask = nil
        tickIntentCloseEarlierTask?.cancel()
        tickIntentCloseEarlierTask = nil
        isClusterHovered = false
        isPopoverHovered = false
        isEarlierPinned = false
        if hoveredTurnKey != nil {
            OrbitMotion.withResolvedAnimation(.easeOut(duration: 0.095), reduceMotion: reduceMotion) {
                hoveredTurnKey = nil
            }
        }
        isPreviewGliding = false
        model.isPreviewActive = false
    }

    private func jumpTo(_ entry: OrbitStageOutlineEntry) {
        if model.isEarlierPopoverOpen {
            closeEarlierPopoverImmediately()
        }
        model.markJumping(to: entry.turnKey)
        if !entry.isLoaded, entry.anchorSeq > 0 {
            if let handler = onJumpToUnloadedSeq ?? model.onJumpToUnloadedSeq {
                handler(entry.anchorSeq)
            } else {
                onJumpToBlock(OrbitStageOutlineBuilder.unloadedSeqJumpToken(seq: entry.anchorSeq))
            }
            return
        }
        onJumpToBlock(entry.firstBlockKey)
    }
}

// MARK: - Equatable Leaf Subviews (O(1) Diffing at 120Hz)

private struct OrbitOutlineTickRow: View, Equatable {
    let entry: OrbitStageOutlineEntry
    let metrics: OrbitStageOutlineLayout.TickVisualMetrics
    let isActive: Bool
    let reduceMotion: Bool
    let onHoverChanged: (Bool) -> Void
    let onSelect: () -> Void

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: OrbitOutlineTickRow, rhs: OrbitOutlineTickRow) -> Bool {
        lhs.entry == rhs.entry
            && lhs.metrics == rhs.metrics
            && lhs.isActive == rhs.isActive
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 0) {
                Capsule(style: .continuous)
                    .fill(tickFillColor)
                    .frame(width: metrics.width, height: metrics.height)
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                        value: metrics
                    )
                Spacer(minLength: 0)
            }
            .frame(
                width: OrbitStageOutlineLayout.railHitWidth,
                height: OrbitStageOutlineLayout.tickRowHeight,
                alignment: .leading
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover(perform: onHoverChanged)
        .accessibilityLabel("#\(entry.index) \(entry.title)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var tickFillColor: Color {
        if entry.hasError {
            switch metrics.emphasis {
            case .hovered, .jumping, .active:
                return palette.danger
            case .neighborNear:
                return palette.danger.opacity(0.84)
            case .neighborFar:
                return palette.danger.opacity(0.70)
            case .resting:
                return palette.danger.opacity(0.62)
            }
        }
        switch metrics.emphasis {
        case .hovered:
            return palette.fgPrimary
        case .jumping:
            return palette.fgPrimary.opacity(0.92)
        case .active:
            return palette.fgPrimary.opacity(0.74)
        case .neighborNear:
            return palette.fgSecondary.opacity(0.82)
        case .neighborFar:
            return palette.fgSecondary.opacity(0.50)
        case .resting:
            return palette.fgMuted.opacity(0.62)
        }
    }
}

private struct OrbitOutlineEarlierClusterButton: View, Equatable {
    let earlierCount: Int
    let isActiveInEarlier: Bool
    let isJumpingInEarlier: Bool
    let isHovered: Bool
    let isOpen: Bool
    let reduceMotion: Bool
    let onHoverChanged: (Bool) -> Void
    let onTap: () -> Void

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: OrbitOutlineEarlierClusterButton, rhs: OrbitOutlineEarlierClusterButton) -> Bool {
        lhs.earlierCount == rhs.earlierCount
            && lhs.isActiveInEarlier == rhs.isActiveInEarlier
            && lhs.isJumpingInEarlier == rhs.isJumpingInEarlier
            && lhs.isHovered == rhs.isHovered
            && lhs.isOpen == rhs.isOpen
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 2.5) {
                Capsule(style: .continuous)
                    .fill(barColor)
                    .frame(width: barWidth(for: 0), height: 2.0)
                Capsule(style: .continuous)
                    .fill(barColor)
                    .frame(width: barWidth(for: 1), height: 2.0)
                Capsule(style: .continuous)
                    .fill(barColor)
                    .frame(width: barWidth(for: 2), height: 2.0)
            }
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: visualTier
            )
            .frame(
                width: OrbitStageOutlineLayout.railHitWidth,
                height: OrbitStageOutlineLayout.earlierClusterHeight,
                alignment: .leading
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover(perform: onHoverChanged)
        .accessibilityLabel("\(OrbitL10n.tr("Earlier")) (1–\(earlierCount))")
    }

    private var visualTier: Int {
        if isOpen || isHovered { return 2 }
        if isActiveInEarlier || isJumpingInEarlier { return 1 }
        return 0
    }

    private func barWidth(for row: Int) -> CGFloat {
        if isOpen || isHovered {
            switch row {
            case 0: return 9.5
            case 1: return 14.0
            default: return 11.0
            }
        }
        if isActiveInEarlier || isJumpingInEarlier {
            switch row {
            case 0: return 7.0
            case 1: return 11.0
            default: return 8.5
            }
        }
        switch row {
        case 0: return 4.5
        case 1: return 7.5
        default: return 5.5
        }
    }

    private var barColor: Color {
        if isOpen || isHovered {
            return palette.fgPrimary
        }
        if isActiveInEarlier || isJumpingInEarlier {
            return palette.fgSecondary.opacity(0.88)
        }
        return palette.fgMuted.opacity(0.68)
    }
}

private struct OrbitOutlineGlidingPreviewCard: View, Equatable {
    let entry: OrbitStageOutlineEntry
    let isActive: Bool

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: OrbitOutlineGlidingPreviewCard, rhs: OrbitOutlineGlidingPreviewCard) -> Bool {
        lhs.entry == rhs.entry && lhs.isActive == rhs.isActive
    }

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Text("\(entry.index)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(
                    isActive
                        ? palette.fgPrimary.opacity(0.85)
                        : palette.fgMuted
                )
                .padding(.top, 1.5)

            Text(entry.title)
                .font(.system(size: 13, weight: isActive ? .medium : .regular))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(2)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            if entry.hasError || entry.hasDiff {
                Circle()
                    .fill(
                        entry.hasError
                            ? palette.danger
                            : palette.direct.opacity(0.85)
                    )
                    .frame(width: 5, height: 5)
                    .padding(.top, 5.5)
            } else if !entry.isLoaded {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.top, 3)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .fixedSize(horizontal: false, vertical: true)
        .orbitLiquidGlassSurface(cornerRadius: 12)
    }
}

private struct OrbitOutlineEarlierPopover: View {
    let earlier: [OrbitStageOutlineEntry]
    let activeTurnKey: String?
    let isActiveInEarlier: Bool
    let jumpingTurnKey: String?
    let width: CGFloat
    let height: CGFloat
    let onSelect: (OrbitStageOutlineEntry) -> Void

    @Environment(\.orbitPalette) private var palette

    private var indexColumnWidth: CGFloat {
        let maxIndex = max(earlier.count, earlier.last?.index ?? 1)
        let digits = max(1, String(maxIndex).count)
        switch digits {
        case 1: return 10
        case 2: return 17
        default: return CGFloat(digits) * 7.2 + 2
        }
    }

    var body: some View {
        let numWidth = indexColumnWidth
        let alignTrailing = earlier.count >= 10 || (earlier.last?.index ?? 0) >= 10
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(OrbitL10n.tr("Earlier"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Spacer(minLength: 4)
                Text("1–\(earlier.count)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, 12)
            .frame(height: OrbitStageOutlineLayout.popoverHeaderHeight)

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(earlier) { entry in
                            OrbitOutlineEarlierRow(
                                entry: entry,
                                indexColumnWidth: numWidth,
                                alignIndexTrailing: alignTrailing,
                                isActive: entry.turnKey == activeTurnKey,
                                isJumping: entry.turnKey == jumpingTurnKey,
                                onSelect: { onSelect(entry) }
                            )
                            .equatable()
                            .id(entry.turnKey)
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, OrbitStageOutlineLayout.popoverListVerticalPadding * 0.5)
                }
                .onAppear {
                    if isActiveInEarlier, let activeTurnKey {
                        proxy.scrollTo(activeTurnKey, anchor: .center)
                    }
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .orbitLiquidGlassSurface(cornerRadius: 13)
    }
}

private struct OrbitOutlineEarlierRow: View, Equatable {
    let entry: OrbitStageOutlineEntry
    let indexColumnWidth: CGFloat
    let alignIndexTrailing: Bool
    let isActive: Bool
    let isJumping: Bool
    let onSelect: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    static func == (lhs: OrbitOutlineEarlierRow, rhs: OrbitOutlineEarlierRow) -> Bool {
        lhs.entry == rhs.entry
            && lhs.indexColumnWidth == rhs.indexColumnWidth
            && lhs.alignIndexTrailing == rhs.alignIndexTrailing
            && lhs.isActive == rhs.isActive
            && lhs.isJumping == rhs.isJumping
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                Text("\(entry.index)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(
                        isActive
                            ? palette.fgPrimary.opacity(0.80)
                            : palette.fgMuted
                    )
                    .frame(width: indexColumnWidth, alignment: alignIndexTrailing ? .trailing : .leading)

                Text(entry.title)
                    .font(.system(size: 12, weight: isActive ? .medium : .regular))
                    .foregroundStyle(
                        isActive || isHovered
                            ? palette.fgPrimary
                            : palette.fgSecondary
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if entry.hasError {
                    Circle()
                        .fill(palette.danger)
                        .frame(width: 5, height: 5)
                } else if entry.hasDiff {
                    Circle()
                        .fill(palette.direct.opacity(0.85))
                        .frame(width: 5, height: 5)
                } else if !entry.isLoaded {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: OrbitStageOutlineLayout.popoverRowHeight)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(rowBackgroundColor)
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { hovering in
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .accessibilityLabel("#\(entry.index) \(entry.title)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var rowBackgroundColor: Color {
        if isActive || isJumping {
            return palette.activeRowFill
        }
        if isHovered {
            return palette.subtleFill
        }
        return Color.clear
    }
}
