import AppKit
import SwiftUI

// MARK: - Leaf Equatable Conversation Row (120Hz Virtualized, Fuzzy Highlight, Inline Rename, Drag & Drop)

struct OrbitMacConversationRow: View, Equatable {
    let model: OrbitSidebarConversationRowModel
    let isRenaming: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var isPressed: Bool = false
    @State private var lazyTooltip: String = ""

    static func == (lhs: OrbitMacConversationRow, rhs: OrbitMacConversationRow) -> Bool {
        lhs.router === rhs.router
            && lhs.sizing == rhs.sizing
            && lhs.isRenaming == rhs.isRenaming
            && lhs.model == rhs.model
    }

    var body: some View {
        let isEmphasized = model.isSelected || model.isUnread
        let btnSize = sizing.actionButtonSize
        let isAnyDragging = router.inlineDragController?.isAnyDragging == true

        let rowContent = HStack(spacing: 6) {
            HStack(spacing: 7) {
                OrbitMacSidebarLeftGlyphSlot(
                    glyph: model.leftGlyph,
                    worktreeBranch: model.worktreeBranch
                )

                if isRenaming {
                    OrbitMacInlineRenameField(
                        initialText: model.title,
                        placeholder: OrbitL10n.tr("Conversation title"),
                        fontSize: sizing.titleFontSize,
                        fontWeight: isEmphasized ? .medium : .regular,
                        textColor: NSColor(palette.fgPrimary),
                        onCommit: { newTitle in
                            router.commitInlineRenameConversation(
                                hostId: model.hostId,
                                agentId: model.agentId,
                                currentTitle: model.title,
                                newTitle: newTitle
                            )
                        },
                        onCancel: {
                            router.cancelInlineRenameConversation(
                                hostId: model.hostId,
                                agentId: model.agentId
                            )
                        }
                    )
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(palette.accentSky.opacity(0.75), lineWidth: 1)
                    )
                } else {
                    titleTextView(isEmphasized: isEmphasized)
                        .lineLimit(1)

                    Spacer(minLength: 4)
                }
            }

            if !isRenaming {
                if isHovered {
                    // Reserve space for overlaid lazy hover action buttons (Archive + More).
                    let count: CGFloat = model.canQuickArchive ? 2 : 1
                    Color.clear.frame(width: count * btnSize + (count - 1) * 2 + 2, height: btnSize)
                } else {
                    HStack(spacing: 6) {
                        if let contextLabel = model.contextLabel, !contextLabel.isEmpty {
                            Text(contextLabel)
                                .font(.system(size: sizing.metaFontSize))
                                .foregroundStyle(palette.fgFaint)
                                .lineLimit(1)
                                .frame(maxWidth: 72, alignment: .trailing)
                        }

                        if model.isRunning {
                            OrbitMacSidebarSpinner(size: 12)
                                .accessibilityLabel(OrbitL10n.tr("Running"))
                        } else if model.hasUnsentDraft {
                            Text(OrbitL10n.tr("Draft"))
                                .font(.system(size: max(10, sizing.metaFontSize), weight: .medium))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(palette.warning.opacity(0.12), in: Capsule())
                        } else if let epochSec = model.updatedEpochSec {
                            OrbitSidebarRelativeTimeText(epochSec: epochSec, fontSize: sizing.metaFontSize)
                        }
                    }
                }
            }
        }
        .padding(.leading, sizing.horizontalInnerPadding + model.leadingIndent)
        .padding(.trailing, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .overlay(alignment: .leading) {
            if model.isGroupedChild {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: 1)
                    .padding(.vertical, 3)
                    .padding(.leading, sizing.horizontalInnerPadding + 7)
            }
        }

        let effectiveTooltip = model.tooltip.isEmpty ? lazyTooltip : model.tooltip
        let canDragRow = !isRenaming && router.canDragConversation(model)

        rowContent
            .orbitNativeSidebarRowSurface(
                isSelected: model.isSelected,
                isHovered: isRenaming || isAnyDragging ? false : isHovered,
                isPressed: isRenaming || isAnyDragging ? false : isPressed,
                cornerRadius: sizing.rowCornerRadius
            )
            .overlay {
                if !isRenaming {
                    OrbitMacSidebarClickDragBridge(
                        isEnabled: true,
                        canDrag: canDragRow,
                        usesInlineDrag: true,
                        dragTitle: model.title,
                        tooltip: effectiveTooltip,
                        onPressChanged: { pressed in
                            if isPressed != pressed {
                                isPressed = pressed
                            }
                        },
                        onPointerDown: {
                            if !model.isSelected {
                                router.prewarmSessionNow(hostId: model.hostId, agentId: model.agentId)
                            }
                        },
                        onSelect: {
                            router.selectSession(hostId: model.hostId, agentId: model.agentId)
                        },
                        onBeginDragPayload: {
                            router.beginConversationDrag(model)
                        },
                        onEndDrag: {
                            router.clearActiveDragPayload()
                        },
                        onInlineDragChanged: { deltaY, sourceView in
                            router.inlineDragController?.handleConversationDragChanged(
                                model: model,
                                rawTranslationY: deltaY,
                                rows: router.currentFlatRows,
                                sizing: router.currentSizing,
                                sourceView: sourceView
                            )
                        },
                        onInlineDragEnded: { deltaY in
                            guard let store = router.store else { return }
                            router.inlineDragController?.handleDragEnded(
                                draggedId: model.threadKey,
                                rawTranslationY: deltaY,
                                store: store,
                                reduceMotion: reduceMotion
                            )
                        },
                        onInlineDragCancelled: {
                            router.inlineDragController?.cancelActiveDrag(reduceMotion: reduceMotion)
                        }
                    )
                }
            }
            .overlay {
                if model.isKeyboardFocused {
                    RoundedRectangle(cornerRadius: sizing.rowCornerRadius, style: .continuous)
                        .strokeBorder(palette.accentSky.opacity(0.85), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .trailing) {
                // Mount trailing Archive & `⋯` controls lazily ONLY while hovered. Clicking `⋯` opens
                // the unified AppKit `NSMenu` decoupled from `isHovered`. Layered ABOVE the click-drag
                // overlay so front-to-back hit testing routes clicks on action buttons straight to them.
                if isHovered && !isRenaming && !isAnyDragging {
                    HStack(spacing: 2) {
                        if model.canQuickArchive {
                            Button {
                                router.archiveConversation(hostId: model.hostId, agentId: model.agentId)
                            } label: {
                                Image(systemName: "archivebox")
                                    .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: btnSize, height: btnSize)
                            }
                            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                            .help(OrbitL10n.tr("Archive"))
                        }

                        Button {
                            OrbitMacSidebarNativeMenuController.shared.presentConversationMenu(
                                model: model,
                                router: router
                            )
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: btnSize, height: btnSize)
                        }
                        .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                        .help(OrbitL10n.tr("More"))
                    }
                    .padding(.trailing, sizing.horizontalInnerPadding)
                }
            }
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                isHovered = hovering
                if hovering {
                    lazyTooltip = router.conversationTooltip(for: model)
                    if !model.isSelected && !isRenaming {
                        router.scheduleHoverPrewarm(hostId: model.hostId, agentId: model.agentId)
                    }
                } else {
                    if isPressed { isPressed = false }
                    router.cancelHoverPrewarm(hostId: model.hostId, agentId: model.agentId)
                }
            }
            .onDisappear {
                if isPressed { isPressed = false }
                router.cancelHoverPrewarm(hostId: model.hostId, agentId: model.agentId)
            }
            .help(effectiveTooltip)
            .orbitNativeContextMenu(isEnabled: !isRenaming) {
                OrbitMacSidebarNativeMenuController.shared.buildConversationMenu(
                    model: model,
                    router: router
                )
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(model.isSelected ? [.isButton, .isSelected] : [.isButton])
            .accessibilityAction {
                if !isRenaming {
                    router.selectSession(hostId: model.hostId, agentId: model.agentId)
                }
            }
            .accessibilityAction(named: model.isPinned ? OrbitL10n.tr("Unpin") : OrbitL10n.tr("Pin")) {
                router.setPinned(hostId: model.hostId, agentId: model.agentId, pinned: !model.isPinned)
            }
            .accessibilityAction(named: model.isUnread ? OrbitL10n.tr("Mark Read") : OrbitL10n.tr("Mark Unread")) {
                if !model.isForegroundRunning {
                    router.setUnread(hostId: model.hostId, agentId: model.agentId, unread: !model.isUnread)
                }
            }
            .accessibilityAction(named: OrbitL10n.tr("Rename")) {
                router.beginInlineRenameConversation(model: model)
            }
            .accessibilityAction(named: OrbitL10n.tr("Archive")) {
                router.archiveConversation(hostId: model.hostId, agentId: model.agentId)
            }
    }

    @ViewBuilder
    private func titleTextView(isEmphasized: Bool) -> some View {
        let baseWeight: Font.Weight = isEmphasized ? .medium : .regular
        let foreground: Color = (isEmphasized || model.isAlertOrActive || isHovered)
            ? palette.fgPrimary
            : palette.fgSecondary.opacity(palette.isDark ? 0.84 : 0.88)

        if let indices = model.matchedTitleIndices, !indices.isEmpty {
            let segments = OrbitFuzzyMatcher.splitHighlightSegments(model.title, indices: indices)
            let attributed: AttributedString = {
                var result = AttributedString()
                for seg in segments {
                    var part = AttributedString(seg.text)
                    if seg.matched {
                        part.font = .system(size: sizing.titleFontSize, weight: .semibold)
                        part.foregroundColor = palette.fgPrimary
                        part.backgroundColor = palette.accentSky.opacity(0.18)
                    } else {
                        part.font = .system(size: sizing.titleFontSize, weight: baseWeight)
                        part.foregroundColor = foreground
                    }
                    result.append(part)
                }
                return result
            }()
            Text(attributed)
        } else {
            Text(model.title)
                .font(.system(size: sizing.titleFontSize, weight: baseWeight))
                .foregroundStyle(foreground)
        }
    }
}

/// Fixed `16×16` leading status icon slot for sidebar conversation rows.
///
/// Uses a concrete `Color.clear` backing layer (never bare `EmptyView()`) so SwiftUI's `HStack`
/// always reserves both the `16pt` icon column and the inter-item spacing even when `glyph == .none`,
/// keeping every conversation title vertically locked at the exact same X position.
struct OrbitMacSidebarLeftGlyphSlot: View {
    static let slotSize: CGFloat = 16

    let glyph: OrbitMacSidebarLeftGlyph
    var worktreeBranch: String? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        ZStack {
            Color.clear
            switch glyph {
            case .awaitingPermissionDot:
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
                    .help(OrbitL10n.tr("Needs Attention"))
            case .errorDot:
                Circle()
                    .fill(palette.danger)
                    .frame(width: 6, height: 6)
                    .help(OrbitL10n.tr("Error"))
            case .unreadDot:
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 6, height: 6)
            case .timerIcon:
                Image(systemName: "alarm")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgFaint)
                    .help(OrbitL10n.tr("Timer armed"))
            case .worktreeIcon:
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgFaint)
                    .help(worktreeBranch ?? "Worktree")
            case .none:
                EmptyView()
            }
        }
        .frame(width: Self.slotSize, height: Self.slotSize)
    }
}

// MARK: - Native macOS System Vibrancy Sidebar Surfaces & Press-Aware Button Styles

/// Official AppKit macOS native separator matching Liquid Glass & vibrancy sidebars.
struct OrbitMacNativeSidebarSeparator: View {
    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 0.5)
    }
}

/// Official AppKit macOS 14+ translucent vibrancy fills (`NSColor.systemFill` ramp) that adapt
/// automatically across Light/Dark Mode, Vibrancy, and macOS 26/27 Liquid Glass with zero opaque patches.
enum OrbitMacNativeSidebarColors {
    static var selectedFill: Color { Color(nsColor: .systemFill) }
    static var selectedPressedOverlay: Color { Color(nsColor: .quaternarySystemFill) }
    static var pressedFill: Color { Color(nsColor: .secondarySystemFill) }
    static var hoverFill: Color { Color(nsColor: .tertiarySystemFill) }
}

private struct OrbitMacNativeSidebarRowSurface: ViewModifier {
    let isSelected: Bool
    let isHovered: Bool
    let isPressed: Bool
    var cornerRadius: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let visualState: Int = {
            if isSelected {
                return isPressed ? 4 : 3
            }
            if isPressed { return 2 }
            if isHovered { return 1 }
            return 0
        }()
        let baseFill: Color = {
            switch visualState {
            case 4, 3: return OrbitMacNativeSidebarColors.selectedFill
            case 2: return OrbitMacNativeSidebarColors.pressedFill
            case 1: return OrbitMacNativeSidebarColors.hoverFill
            default: return Color.clear
            }
        }()

        content
            .background(
                ZStack {
                    shape.fill(baseFill)
                    if visualState == 4 {
                        shape.fill(OrbitMacNativeSidebarColors.selectedPressedOverlay)
                    }
                }
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: visualState)
            )
            .contentShape(shape)
    }
}

struct OrbitMacSidebarRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    var externalHovered: Bool? = nil
    var cornerRadius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        OrbitMacSidebarRowButtonBody(
            configuration: configuration,
            isSelected: isSelected,
            externalHovered: externalHovered,
            cornerRadius: cornerRadius
        )
    }
}

private struct OrbitMacSidebarRowButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isSelected: Bool
    let externalHovered: Bool?
    let cornerRadius: CGFloat

    @State private var localHovered: Bool = false

    var body: some View {
        if let externalHovered {
            configuration.label
                .orbitNativeSidebarRowSurface(
                    isSelected: isSelected,
                    isHovered: externalHovered,
                    isPressed: configuration.isPressed,
                    cornerRadius: cornerRadius
                )
        } else {
            configuration.label
                .orbitNativeSidebarRowSurface(
                    isSelected: isSelected,
                    isHovered: localHovered,
                    isPressed: configuration.isPressed,
                    cornerRadius: cornerRadius
                )
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                        return
                    }
                    if localHovered != hovering {
                        localHovered = hovering
                    }
                }
        }
    }
}

struct OrbitMacSidebarIconButtonStyle: ButtonStyle {
    var isActive: Bool = false
    var cornerRadius: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        OrbitMacSidebarIconButtonBody(
            configuration: configuration,
            isActive: isActive,
            cornerRadius: cornerRadius
        )
    }
}

private struct OrbitMacSidebarIconButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isActive: Bool
    let cornerRadius: CGFloat

    @State private var isHovered: Bool = false

    var body: some View {
        configuration.label
            .orbitNativeSidebarRowSurface(
                isSelected: isActive,
                isHovered: isHovered,
                isPressed: configuration.isPressed,
                cornerRadius: cornerRadius
            )
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                isHovered = hovering
            }
    }
}

private struct OrbitMacNativeSidebarMenuIconModifier: ViewModifier {
    let isActive: Bool
    let cornerRadius: CGFloat
    @State private var isHovered: Bool = false

    func body(content: Content) -> some View {
        content
            .orbitNativeSidebarRowSurface(
                isSelected: isActive,
                isHovered: isHovered,
                isPressed: false,
                cornerRadius: cornerRadius
            )
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                isHovered = hovering
            }
    }
}

extension View {
    func orbitNativeSidebarRowSurface(
        isSelected: Bool,
        isHovered: Bool,
        isPressed: Bool,
        cornerRadius: CGFloat = 8
    ) -> some View {
        modifier(
            OrbitMacNativeSidebarRowSurface(
                isSelected: isSelected,
                isHovered: isHovered,
                isPressed: isPressed,
                cornerRadius: cornerRadius
            )
        )
    }

    func orbitNativeSidebarMenuIconSurface(isActive: Bool, cornerRadius: CGFloat = 6) -> some View {
        modifier(OrbitMacNativeSidebarMenuIconModifier(isActive: isActive, cornerRadius: cornerRadius))
    }
}

// MARK: - Zero-Delay AppKit Click + Native Drag-Threshold Bridge (Eliminates SwiftUI `.draggable` Click Lag)

/// Lightweight AppKit `NSView` + `NSDraggingSource` replacing SwiftUI's `.draggable(...)` on
/// clickable sidebar rows. Eliminates SwiftUI's tap-vs-drag gesture disambiguation delay so
/// clicking a conversation or project fires synchronously on `mouseUp` (with `mouseDown`
/// prewarming and immediate press highlight), while dragging >= 4pt starts a native AppKit
/// `NSDraggingSession` carrying UTF-8 `.string` payloads consumed by SwiftUI `.dropDestination`.
@MainActor
final class OrbitMacSidebarClickDragNSView: NSView, NSDraggingSource {
    static let dragThresholdPt: CGFloat = 4.0

    var isEnabled: Bool = true
    var canDrag: Bool = false
    var usesInlineDrag: Bool = false
    var dragTitle: String = ""
    var onPressChanged: ((Bool) -> Void)?
    var onPointerDown: (() -> Void)?
    var onSelect: (() -> Void)?
    var onBeginDragPayload: (() -> String)?
    var onEndDrag: (() -> Void)?
    var onInlineDragChanged: ((CGFloat, OrbitMacSidebarClickDragNSView) -> Void)?
    var onInlineDragEnded: ((CGFloat) -> Void)?
    var onInlineDragCancelled: (() -> Void)?

    private var isTrackingMouse: Bool = false
    private var didStartDrag: Bool = false
    private var didCancelInlineDrag: Bool = false
    private var didPushGrabbingCursor: Bool = false
    private var lastReportedPressed: Bool = false
    private var mouseDownPoint: NSPoint = .zero
    private var mouseDownWindowY: CGFloat = 0
    private var mouseDownEvent: NSEvent?

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, alphaValue > 0.01 else {
            return nil
        }
        if let event = NSApp.currentEvent {
            if event.type == .rightMouseDown || event.type == .rightMouseUp {
                return nil
            }
            if event.type == .leftMouseDown,
               event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.control) {
                return nil
            }
        }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled,
              !event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        mouseDownWindowY = event.locationInWindow.y
        mouseDownEvent = event
        isTrackingMouse = true
        didStartDrag = false
        didCancelInlineDrag = false
        setPressed(true)
        onPointerDown?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingMouse, !didCancelInlineDrag else {
            if !didCancelInlineDrag {
                super.mouseDragged(with: event)
            }
            return
        }
        if didStartDrag && usesInlineDrag {
            let deltaY = mouseDownWindowY - event.locationInWindow.y
            onInlineDragChanged?(deltaY, self)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        if !didStartDrag && canDrag {
            let distance = hypot(pt.x - mouseDownPoint.x, pt.y - mouseDownPoint.y)
            if distance >= Self.dragThresholdPt {
                didStartDrag = true
                setPressed(false)
                if usesInlineDrag {
                    mouseDownEvent = nil
                    if !didPushGrabbingCursor {
                        NSCursor.closedHand.push()
                        didPushGrabbingCursor = true
                    }
                    let deltaY = mouseDownWindowY - event.locationInWindow.y
                    onInlineDragChanged?(deltaY, self)
                    return
                }
                isTrackingMouse = false
                let startEvent = mouseDownEvent ?? event
                mouseDownEvent = nil
                startNativeDragSession(event: startEvent)
                return
            }
        }
        let inside = bounds.insetBy(dx: -4, dy: -4).contains(pt)
        setPressed(inside)
    }

    override func mouseUp(with event: NSEvent) {
        if didCancelInlineDrag {
            didCancelInlineDrag = false
            isTrackingMouse = false
            didStartDrag = false
            mouseDownEvent = nil
            popGrabbingCursorIfNeeded()
            setPressed(false)
            return
        }
        guard isTrackingMouse else {
            super.mouseUp(with: event)
            return
        }
        let wasDrag = didStartDrag
        isTrackingMouse = false
        didStartDrag = false
        mouseDownEvent = nil
        popGrabbingCursorIfNeeded()
        setPressed(false)
        if wasDrag {
            if usesInlineDrag {
                let deltaY = mouseDownWindowY - event.locationInWindow.y
                onInlineDragEnded?(deltaY)
            }
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.insetBy(dx: -4, dy: -4).contains(pt) {
            onSelect?()
        }
    }

    func cancelActiveInlineDragFromExternal() {
        popGrabbingCursorIfNeeded()
        guard isTrackingMouse || didStartDrag else { return }
        didCancelInlineDrag = true
        isTrackingMouse = false
        didStartDrag = false
        mouseDownEvent = nil
        setPressed(false)
    }

    private func popGrabbingCursorIfNeeded() {
        guard didPushGrabbingCursor else { return }
        didPushGrabbingCursor = false
        NSCursor.pop()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil && (isTrackingMouse || didStartDrag) {
            let wasInlineDragging = didStartDrag && usesInlineDrag && !didCancelInlineDrag
            isTrackingMouse = false
            didStartDrag = false
            didCancelInlineDrag = false
            mouseDownEvent = nil
            popGrabbingCursorIfNeeded()
            setPressed(false)
            if wasInlineDragging {
                onInlineDragCancelled?()
            }
        }
    }

    nonisolated func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    nonisolated func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        Task { @MainActor [weak self] in
            self?.onEndDrag?()
        }
    }

    private func setPressed(_ next: Bool) {
        guard lastReportedPressed != next else { return }
        lastReportedPressed = next
        onPressChanged?(next)
    }

    private func startNativeDragSession(event: NSEvent) {
        let payload = onBeginDragPayload?() ?? ""
        guard !payload.isEmpty else {
            onEndDrag?()
            return
        }
        let pbItem = NSPasteboardItem()
        pbItem.setString(payload, forType: .string)
        let dragItem = NSDraggingItem(pasteboardWriter: pbItem)
        let previewSize = NSSize(
            width: max(120, min(bounds.width, 260)),
            height: max(24, min(bounds.height, 36))
        )
        let previewOrigin = NSPoint(
            x: max(0, min(bounds.width - previewSize.width, mouseDownPoint.x - previewSize.width * 0.35)),
            y: max(0, (bounds.height - previewSize.height) * 0.5)
        )
        let previewFrame = NSRect(origin: previewOrigin, size: previewSize)
        dragItem.setDraggingFrame(
            previewFrame,
            contents: Self.renderDragPreviewImage(
                title: dragTitle,
                size: previewSize,
                appearance: effectiveAppearance
            )
        )
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    private static func renderDragPreviewImage(
        title: String,
        size: NSSize,
        appearance: NSAppearance
    ) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }
        appearance.performAsCurrentDrawingAppearance {
            let rect = NSRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
            NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
            path.fill()
            NSColor.separatorColor.withAlphaComponent(0.7).setStroke()
            path.lineWidth = 0.75
            path.stroke()

            let cleanTitle = title.isEmpty ? "Conversation" : title
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style,
            ]
            let textHeight = (cleanTitle as NSString).size(withAttributes: attrs).height
            let textRect = NSRect(
                x: 10,
                y: (size.height - textHeight) * 0.5,
                width: max(20, size.width - 20),
                height: textHeight
            )
            (cleanTitle as NSString).draw(in: textRect, withAttributes: attrs)
        }
        return image
    }
}

struct OrbitMacSidebarClickDragBridge: NSViewRepresentable {
    let isEnabled: Bool
    let canDrag: Bool
    var usesInlineDrag: Bool = false
    let dragTitle: String
    let tooltip: String
    let onPressChanged: (Bool) -> Void
    let onPointerDown: () -> Void
    let onSelect: () -> Void
    let onBeginDragPayload: () -> String
    let onEndDrag: () -> Void
    var onInlineDragChanged: ((CGFloat, OrbitMacSidebarClickDragNSView) -> Void)? = nil
    var onInlineDragEnded: ((CGFloat) -> Void)? = nil
    var onInlineDragCancelled: (() -> Void)? = nil

    func makeNSView(context: Context) -> OrbitMacSidebarClickDragNSView {
        let view = OrbitMacSidebarClickDragNSView(frame: .zero)
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: OrbitMacSidebarClickDragNSView, context: Context) {
        apply(to: nsView)
    }

    private func apply(to view: OrbitMacSidebarClickDragNSView) {
        view.isEnabled = isEnabled
        view.canDrag = canDrag
        view.usesInlineDrag = usesInlineDrag
        view.dragTitle = dragTitle
        let nextTip: String? = tooltip.isEmpty ? nil : tooltip
        if view.toolTip != nextTip {
            view.toolTip = nextTip
        }
        view.onPressChanged = onPressChanged
        view.onPointerDown = onPointerDown
        view.onSelect = onSelect
        view.onBeginDragPayload = onBeginDragPayload
        view.onEndDrag = onEndDrag
        view.onInlineDragChanged = onInlineDragChanged
        view.onInlineDragEnded = onInlineDragEnded
        view.onInlineDragCancelled = onInlineDragCancelled
    }
}

// MARK: - Visibility-Gated GPU-Composited Monochrome Activity Spinner (0% Main-Thread CPU)

struct OrbitMacSidebarSpinner: View {
    var size: CGFloat = 12

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shouldAnimate = !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
        OrbitMacGpuSpinnerView(
            size: size,
            color: NSColor(palette.fgSecondary),
            lineWidth: 1.5,
            isAnimating: shouldAnimate
        )
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
