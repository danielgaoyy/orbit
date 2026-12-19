import AppKit
import SwiftUI

// MARK: - Leaf Equatable Conversation Row (120Hz Virtualized, Fuzzy Highlight, Inline Rename, Drag & Drop)

struct OrbitMacConversationRow: View, Equatable {
    let model: OrbitSidebarConversationRowModel
    let isRenaming: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false
    @State private var isDropTargeted: Bool = false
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
        let resolvedDropPosition = isDropTargeted ? router.dropPosition(ontoConversation: model) : nil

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
                        textColor: palette.isDark ? .orbitHex("#F1F2F7") : .orbitHex("#14161D"),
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
                            OrbitMacSidebarSpinner(size: 12.5)
                                .accessibilityLabel(OrbitL10n.tr("Running"))
                        } else if model.hasUnsentDraft {
                            Text(OrbitL10n.tr("Draft"))
                                .font(.system(size: max(9.5, sizing.metaFontSize - 0.5), weight: .medium))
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

        let interactiveRow = Group {
            if isRenaming {
                rowContent
                    .orbitNativeSidebarRowSurface(
                        isSelected: model.isSelected,
                        isHovered: false,
                        isPressed: false,
                        cornerRadius: sizing.rowCornerRadius
                    )
            } else {
                Button {
                    router.selectSession(hostId: model.hostId, agentId: model.agentId)
                } label: {
                    rowContent
                }
                .buttonStyle(
                    OrbitMacSidebarRowButtonStyle(
                        isSelected: model.isSelected,
                        externalHovered: isHovered,
                        cornerRadius: sizing.rowCornerRadius
                    )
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
        .overlay(alignment: resolvedDropPosition == .after ? .bottom : .top) {
            if resolvedDropPosition != nil {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(palette.accentSky)
                    .frame(height: 2)
                    .padding(.horizontal, 6)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .trailing) {
            // Mount trailing Archive & `⋯` controls lazily ONLY while hovered. Clicking `⋯` opens
            // the unified AppKit `NSMenu` decoupled from `isHovered`.
            if isHovered && !isRenaming {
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
            isHovered = hovering
            if hovering {
                lazyTooltip = router.conversationTooltip(for: model)
            }
        }
        .help(model.tooltip.isEmpty ? lazyTooltip : model.tooltip)
        .dropDestination(for: String.self) { items, _ in
            router.handleDrop(wireStrings: items, ontoConversation: model)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .orbitNativeContextMenu(isEnabled: !isRenaming) {
            OrbitMacSidebarNativeMenuController.shared.buildConversationMenu(
                model: model,
                router: router
            )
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

        // Encode drag JSON lazily inside `.draggable`'s `@autoclosure` so un-dragged rows never allocate JSON!
        if !isRenaming && router.canDragConversation(model) {
            interactiveRow.draggable(router.beginConversationDrag(model))
        } else {
            interactiveRow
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
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgFaint)
                    .help(OrbitL10n.tr("Timer armed"))
            case .worktreeIcon:
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11.5, weight: .medium))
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
                    localHovered = hovering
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
            .orbitPointingHandCursor()
            .onHover { hovering in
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
            .orbitPointingHandCursor()
            .onHover { hovering in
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

// MARK: - Visibility-Gated GPU-Composited Monochrome Activity Spinner

struct OrbitMacSidebarSpinner: View {
    var size: CGFloat = 12.5

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSpinning: Bool = false

    var body: some View {
        let shouldAnimate = !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
        Circle()
            .trim(from: 0.08, to: 0.78)
            .stroke(
                palette.fgSecondary,
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
            )
            .frame(width: size, height: size)
            .rotationEffect(.degrees(isSpinning && shouldAnimate ? 360 : 0))
            .animation(
                isSpinning && shouldAnimate
                    ? .linear(duration: 0.85).repeatForever(autoreverses: false)
                    : nil,
                value: isSpinning
            )
            .task(id: shouldAnimate) {
                isSpinning = false
                guard shouldAnimate else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                isSpinning = true
            }
            .onDisappear {
                isSpinning = false
            }
    }
}
