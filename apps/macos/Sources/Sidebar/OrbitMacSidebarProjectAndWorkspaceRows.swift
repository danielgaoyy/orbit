import AppKit
import SwiftUI

// MARK: - Leaf Equatable Project Header Row (Isolated Hover, Drag/Drop, Inline Rename, Unified Menu)

struct OrbitMacProjectHeaderRow: View, Equatable {
    let model: OrbitSidebarProjectHeaderModel
    let isRenaming: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var isPressed: Bool = false
    @State private var isDropTargeted: Bool = false

    static func == (lhs: OrbitMacProjectHeaderRow, rhs: OrbitMacProjectHeaderRow) -> Bool {
        lhs.router === rhs.router
            && lhs.sizing == rhs.sizing
            && lhs.isRenaming == rhs.isRenaming
            && lhs.model == rhs.model
    }

    var body: some View {
        let btnSize = sizing.actionButtonSize
        let resolvedDropPosition = isDropTargeted ? router.dropPosition(ontoProject: model) : nil

        let rowContent = HStack(spacing: 6) {
            HStack(spacing: 7) {
                ZStack {
                    Image(systemName: model.isCollapsed ? "folder" : "folder.fill")
                        .font(.system(size: sizing.iconFontSize, weight: .medium))
                        .foregroundStyle(model.isCollapsed ? palette.fgMuted : palette.fgSecondary)
                        .opacity(isHovered && !isRenaming ? 0 : 1)

                    Image(systemName: "chevron.right")
                        .font(.system(size: max(10, sizing.metaFontSize), weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .rotationEffect(.degrees(model.isCollapsed ? 0 : 90))
                        .opacity(isHovered && !isRenaming ? 0.9 : 0)
                }
                .frame(width: 16, height: 16)
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: model.isCollapsed)

                if isRenaming {
                    OrbitMacInlineRenameField(
                        initialText: model.name,
                        placeholder: OrbitL10n.tr("Project name"),
                        fontSize: sizing.titleFontSize,
                        fontWeight: .medium,
                        textColor: NSColor(palette.fgPrimary),
                        onCommit: { newName in
                            router.commitInlineRenameProject(
                                projectId: model.projectId,
                                currentName: model.name,
                                newName: newName
                            )
                        },
                        onCancel: {
                            router.cancelInlineRenameProject(projectId: model.projectId)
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
                    HStack(spacing: 5) {
                        Text(model.name)
                            .font(.system(size: sizing.titleFontSize, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if model.showHostName, let hostName = model.hostDisplayName, let connState = model.hostConnectionState {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(hostStatusColor(connState))
                                    .frame(width: 5, height: 5)
                                Text(hostName)
                                    .font(.system(size: sizing.metaFontSize))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: 84, alignment: .leading)
                        }
                    }

                    Spacer(minLength: 4)
                }
            }

            if !isRenaming {
                if model.isOrganizing && !isHovered {
                    HStack(spacing: 4) {
                        OrbitMacSidebarSpinner(size: 11)
                        Text(OrbitL10n.tr("Organizing…"))
                            .font(.system(size: sizing.metaFontSize))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                } else if !isHovered {
                    if !model.isHostDisconnected {
                        collapsedBadgeView(model.collapsedBadge)
                    } else {
                        Color.clear.frame(width: btnSize + 2, height: btnSize)
                    }
                } else {
                    // Reserve trailing space for overlaid hover action buttons (optional Reconnect + `⋯` + `+`).
                    let count: CGFloat = model.isHostDisconnected ? 3 : 2
                    Color.clear.frame(width: count * btnSize + (count - 1) * 2 + 2, height: btnSize)
                }
            }
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())

        let projectTooltip = model.organizeStatusMessage
            ?? (model.hostDisplayName.map { "\($0) · \(model.primaryCwd)" } ?? model.primaryCwd)

        rowContent
            .orbitNativeSidebarRowSurface(
                isSelected: isRenaming ? false : model.collapsedHasSelectedChild,
                isHovered: isRenaming ? false : isHovered,
                isPressed: isRenaming ? false : isPressed,
                cornerRadius: sizing.rowCornerRadius
            )
            .overlay {
                if !isRenaming {
                    OrbitMacSidebarClickDragBridge(
                        isEnabled: true,
                        canDrag: model.canReorder,
                        dragTitle: model.name,
                        tooltip: projectTooltip,
                        onPressChanged: { pressed in
                            if isPressed != pressed {
                                isPressed = pressed
                            }
                        },
                        onPointerDown: {},
                        onSelect: {
                            withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                                router.toggleProjectCollapsed(model.projectId)
                            }
                        },
                        onBeginDragPayload: {
                            router.beginProjectDrag(model)
                        },
                        onEndDrag: {
                            router.clearActiveDragPayload()
                        }
                    )
                }
            }
            .help(projectTooltip)
            .overlay(alignment: .trailing) {
                if !isRenaming && (isHovered || model.isHostDisconnected) {
                    HStack(spacing: 2) {
                        if model.isHostDisconnected {
                            Button {
                                router.reconnectHost(model.hostId)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: btnSize, height: btnSize)
                            }
                            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                            .help(OrbitL10n.tr("Reconnect"))
                        }

                        if isHovered {
                            Button {
                                OrbitMacSidebarNativeMenuController.shared.presentProjectMenu(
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

                            Button {
                                router.startNewSession(hostId: model.hostId, cwd: model.primaryCwd)
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: sizing.secondaryFontSize, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: btnSize, height: btnSize)
                            }
                            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                            .help("\(OrbitL10n.tr("New Conversation")) · \(model.name)")
                        }
                    }
                    .padding(.trailing, sizing.horizontalInnerPadding)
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
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                if isHovered != hovering {
                    isHovered = hovering
                }
                if !hovering && isPressed {
                    isPressed = false
                }
            }
            .onDisappear {
                if isPressed { isPressed = false }
            }
            .dropDestination(for: String.self) { items, _ in
                router.handleDrop(wireStrings: items, ontoProject: model)
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
            .orbitNativeContextMenu(isEnabled: !isRenaming) {
                OrbitMacSidebarNativeMenuController.shared.buildProjectMenu(
                    model: model,
                    router: router
                )
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if !isRenaming {
                    withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                        router.toggleProjectCollapsed(model.projectId)
                    }
                }
            }
    }

    private func hostStatusColor(_ state: FfiConnectionState) -> Color {
        switch state {
        case .onlineDirect, .onlineRelay:
            return palette.direct
        case .connectingDirect, .connectingRelay:
            return palette.warning
        case .disconnected:
            return palette.fgFaint
        }
    }

    @ViewBuilder
    private func collapsedBadgeView(_ badge: OrbitMacCollapsedProjectBadge) -> some View {
        switch badge {
        case .approval:
            Circle()
                .fill(palette.warning)
                .frame(width: 6, height: 6)
                .padding(.trailing, 3)
        case .running:
            OrbitMacSidebarSpinner(size: 12)
                .padding(.trailing, 2)
        case .unread:
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6, height: 6)
                .padding(.trailing, 3)
        case .timer:
            Image(systemName: "alarm")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgFaint)
                .padding(.trailing, 2)
        case let .count(total):
            Text("\(total)")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(palette.fgFaint)
                .padding(.trailing, 2)
        case .none:
            EmptyView()
        }
    }
}

// MARK: - Leaf Equatable Curated Mission Workspace Header, Empty Drop Target & Peer Popover

struct OrbitMacWorkspaceHeaderRow: View, Equatable {
    let model: OrbitSidebarWorkspaceHeaderModel
    let isRenaming: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var isDropTargeted: Bool = false
    @State private var isPeerPopoverPresented: Bool = false

    static func == (lhs: OrbitMacWorkspaceHeaderRow, rhs: OrbitMacWorkspaceHeaderRow) -> Bool {
        lhs.router === rhs.router
            && lhs.sizing == rhs.sizing
            && lhs.isRenaming == rhs.isRenaming
            && lhs.model == rhs.model
    }

    var body: some View {
        let btnSize = sizing.actionButtonSize
        let rowContent = HStack(spacing: 6) {
            HStack(spacing: 7) {
                leadingSignalGlyph()
                    .frame(width: 16, height: 16)

                if isRenaming {
                    OrbitMacInlineRenameField(
                        initialText: model.title,
                        placeholder: OrbitL10n.tr("Workspace title"),
                        fontSize: sizing.titleFontSize,
                        fontWeight: .medium,
                        textColor: NSColor(palette.fgPrimary),
                        onCommit: { newTitle in
                            router.commitInlineRenameWorkspace(
                                hostId: model.hostId,
                                workspaceId: model.workspaceId,
                                currentTitle: model.title,
                                newTitle: newTitle
                            )
                        },
                        onCancel: {
                            router.cancelInlineRenameWorkspace(
                                hostId: model.hostId,
                                workspaceId: model.workspaceId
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
                    HStack(spacing: 4) {
                        Text(model.title)
                            .font(.system(size: sizing.titleFontSize, weight: .medium))
                            .foregroundStyle(
                                model.collapsedHasSelectedMember || isHovered
                                    ? palette.fgPrimary
                                    : palette.fgSecondary
                            )
                            .lineLimit(1)

                        if model.isCollapsed, let subtitle = model.soleMemberSubtitle, !subtitle.isEmpty {
                            Text("· \(subtitle)")
                                .font(.system(size: sizing.metaFontSize))
                                .foregroundStyle(palette.fgFaint)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)
                }
            }

            if !isRenaming {
                // Reserve clean trailing space for overlaid hover `⋯` + clickable peer count pill (`3 ▾`) or `+`
                let trailingWidth: CGFloat = (isHovered ? btnSize + 4 : 0) + (model.peerCount > 0 ? 36 : btnSize)
                Color.clear.frame(width: trailingWidth, height: btnSize)
            }
        }
        .padding(.leading, sizing.horizontalInnerPadding + model.leadingIndent)
        .padding(.trailing, sizing.horizontalInnerPadding)
        .frame(height: sizing.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())

        Group {
            if isRenaming {
                rowContent
                    .orbitNativeSidebarRowSurface(
                        isSelected: false,
                        isHovered: false,
                        isPressed: false,
                        cornerRadius: sizing.rowCornerRadius
                    )
            } else {
                Button {
                    router.selectCuratedWorkspace(model)
                } label: {
                    rowContent
                }
                .buttonStyle(
                    OrbitMacSidebarRowButtonStyle(
                        isSelected: model.collapsedHasSelectedMember,
                        externalHovered: isHovered,
                        cornerRadius: sizing.rowCornerRadius
                    )
                )
            }
        }
        .overlay(alignment: .trailing) {
            if !isRenaming {
                HStack(spacing: 3) {
                    if isHovered {
                        Button {
                            OrbitMacSidebarNativeMenuController.shared.presentWorkspaceMenu(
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
                        .help(OrbitL10n.tr("Workspace options"))
                    }

                    if model.peerCount > 0 {
                        Button {
                            isPeerPopoverPresented.toggle()
                        } label: {
                            HStack(spacing: 2) {
                                Text("\(model.peerCount)")
                                    .font(.system(size: sizing.metaFontSize, weight: .medium))
                                    .monospacedDigit()
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                            }
                            .foregroundStyle(isPeerPopoverPresented ? palette.fgPrimary : palette.fgMuted)
                            .padding(.horizontal, 6)
                            .frame(height: max(18, btnSize - 2))
                            .background(
                                Capsule()
                                    .fill(Color(nsColor: isPeerPopoverPresented ? .systemFill : .quaternarySystemFill))
                            )
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Show workspace peer conversations"))
                        .popover(isPresented: $isPeerPopoverPresented, arrowEdge: .trailing) {
                            OrbitMacWorkspacePeerPopoverView(
                                model: model,
                                router: router,
                                onDismiss: { isPeerPopoverPresented = false }
                            )
                            .environment(\.orbitPalette, palette)
                        }
                    } else {
                        Button {
                            router.spawnWorkspacePeer(model: model)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: sizing.metaFontSize, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: btnSize, height: btnSize)
                        }
                        .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                        .help(OrbitL10n.tr("New Peer Conversation"))
                    }
                }
                .padding(.trailing, sizing.horizontalInnerPadding)
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: sizing.rowCornerRadius, style: .continuous)
                    .strokeBorder(palette.accentSky, lineWidth: 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: sizing.rowCornerRadius, style: .continuous)
                            .fill(palette.accentSky.opacity(0.09))
                    )
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .dropDestination(for: String.self) { items, _ in
            router.handleDrop(wireStrings: items, ontoWorkspace: model)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .help(workspaceTooltip())
        .orbitNativeContextMenu(isEnabled: !isRenaming) {
            OrbitMacSidebarNativeMenuController.shared.buildWorkspaceMenu(
                model: model,
                router: router
            )
        }
    }

    @ViewBuilder
    private func leadingSignalGlyph() -> some View {
        switch model.signal {
        case .conflict:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.warning)
        case .awaitingPermission:
            Circle()
                .fill(palette.warning)
                .frame(width: 6, height: 6)
        case .error:
            Circle()
                .fill(palette.danger)
                .frame(width: 6, height: 6)
        case .running:
            OrbitMacSidebarSpinner(size: 12)
        case .unread:
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6, height: 6)
        case .timer:
            Image(systemName: "alarm")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgFaint)
        case .idle:
            Image(systemName: model.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up")
                .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                .foregroundStyle(palette.fgMuted)
        }
    }

    private func workspaceTooltip() -> String {
        var parts: [String] = [model.title]
        if let branch = model.gitBranch, !branch.isEmpty {
            parts.append("⎇ \(branch)")
        }
        if model.hasConflict {
            parts.append(OrbitL10n.tr("Conflict requires resolution"))
        }
        parts.append(OrbitProjectMatcher.formatTildeProjectPath(model.cwd))
        return parts.joined(separator: "\n")
    }
}

/// Drop-capable empty hint row inside an expanded curated workspace so conversations can be dragged
/// directly into an empty or fully-promoted workspace body.
struct OrbitMacWorkspaceEmptyHintRow: View, Equatable {
    let projectId: String
    let workspaceId: String
    let allMembersPromoted: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let router: OrbitMacSidebarActionRouter

    @Environment(\.orbitPalette) private var palette
    @State private var isDropTargeted: Bool = false

    static func == (lhs: OrbitMacWorkspaceEmptyHintRow, rhs: OrbitMacWorkspaceEmptyHintRow) -> Bool {
        lhs.router === rhs.router
            && lhs.sizing == rhs.sizing
            && lhs.projectId == rhs.projectId
            && lhs.workspaceId == rhs.workspaceId
            && lhs.allMembersPromoted == rhs.allMembersPromoted
    }

    var body: some View {
        HStack(spacing: 7) {
            Color.clear.frame(width: 16, height: 16)
            Text(
                allMembersPromoted
                    ? OrbitL10n.tr("All conversations shown above")
                    : OrbitL10n.tr("Empty group")
            )
            .font(.system(size: sizing.secondaryFontSize))
            .foregroundStyle(isDropTargeted ? palette.accentSky : palette.fgFaint)
            .lineLimit(1)
            Spacer()
        }
        .padding(.leading, sizing.horizontalInnerPadding + 14)
        .padding(.trailing, sizing.horizontalInnerPadding)
        .frame(height: sizing.secondaryRowHeight)
        .contentShape(Rectangle())
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: sizing.secondaryCornerRadius, style: .continuous)
                    .strokeBorder(palette.accentSky, lineWidth: 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: sizing.secondaryCornerRadius, style: .continuous)
                            .fill(palette.accentSky.opacity(0.09))
                    )
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: String.self) { items, _ in
            router.handleDropIntoEmptyWorkspace(
                wireStrings: items,
                projectId: projectId,
                workspaceId: workspaceId
            )
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }
}

/// Inline peer directory popover opened from a Curated Mission Workspace's trailing `3 ▾` pill.
struct OrbitMacWorkspacePeerPopoverView: View {
    let model: OrbitSidebarWorkspaceHeaderModel
    let router: OrbitMacSidebarActionRouter
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var filterText: String = ""

    private var workspace: FfiSidebarWorkspaceGroup? {
        let key = OrbitMacSidebarPresentation.workspaceKey(hostId: model.hostId, workspaceId: model.workspaceId)
        return router.structuralIndex?.workspaceByKey[key]
    }

    private var visiblePeers: [FfiSidebarConversation] {
        let all = (workspace?.conversations ?? []).filter {
            OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent)
        }
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter { conv in
            let title = OrbitMacSidebarPresentation.effectiveTitle(for: conv.agent)
            if OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: title) != nil {
                return true
            }
            if let handle = conv.agent.handle,
               OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: handle) != nil {
                return true
            }
            return false
        }
    }

    var body: some View {
        let allVisible = (workspace?.conversations ?? []).filter {
            OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent)
        }
        let peers = visiblePeers
        let selectedHost = router.store?.fleet.selectedHostId
        let selectedAgent = router.store?.fleet.selectedAgentId

        VStack(spacing: 0) {
            // Popover header
            HStack(spacing: 6) {
                Image(systemName: model.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if let branch = model.gitBranch, !branch.isEmpty {
                        Text(branch)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    onDismiss()
                    router.openWorkspaceMissionBoard(model)
                } label: {
                    Image(systemName: "rectangle.3.group")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                .help(OrbitL10n.tr("Open Mission Board"))

                Button {
                    onDismiss()
                    router.toggleWorkspaceExpanded(model)
                } label: {
                    Image(systemName: model.isCollapsed ? "list.bullet.indent" : "list.bullet")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                .help(model.isCollapsed ? OrbitL10n.tr("Expand in Sidebar") : OrbitL10n.tr("Collapse in Sidebar"))

                Button {
                    onDismiss()
                    router.spawnWorkspacePeer(model: model)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
                .help(OrbitL10n.tr("New Peer Conversation"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            if model.hasConflict {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.warning)
                    Text(OrbitL10n.tr("Workspace conflict detected"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(OrbitL10n.tr("Resolve")) {
                        router.resolveWorkspaceConflict(model: model)
                        onDismiss()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.warning)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(palette.warning.opacity(0.12))
            }

            if allVisible.count >= 4 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgFaint)
                    TextField(OrbitL10n.tr("Filter peers…"), text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(Color(nsColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            OrbitMacHairline()

            if peers.isEmpty {
                VStack(spacing: 8) {
                    Text(
                        allVisible.isEmpty
                            ? OrbitL10n.tr("No peer conversations yet")
                            : OrbitL10n.tr("No matching peers")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(peers, id: \.agent.agentId) { conv in
                            let title = OrbitMacSidebarPresentation.effectiveTitle(for: conv.agent)
                            let isSelected = selectedHost == conv.hostId && selectedAgent == conv.agent.agentId
                            let isUnread = OrbitMacSidebarPresentation.isEffectiveUnread(
                                conversation: conv,
                                selectedHostId: selectedHost,
                                selectedAgentId: selectedAgent,
                                isConversationMode: true,
                                isDraftNewSession: false
                            )
                            let glyph = OrbitMacSidebarPresentation.resolveLeftGlyph(
                                agent: conv.agent,
                                isWorktree: conv.isWorktree,
                                isUnread: isUnread
                            )
                            Button {
                                router.selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                                onDismiss()
                            } label: {
                                HStack(spacing: 7) {
                                    OrbitMacSidebarLeftGlyphSlot(
                                        glyph: glyph,
                                        worktreeBranch: conv.agent.worktreeBranch
                                    )
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 4) {
                                            Text(title)
                                                .font(.system(size: 13, weight: (isSelected || isUnread) ? .medium : .regular))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                            if let handle = conv.agent.handle, !handle.isEmpty {
                                                Text(handle.hasPrefix("@") ? handle : "@\(handle)")
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.fgFaint)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Text("\(conv.agent.providerLabel) · \(conv.agent.statusLabel)")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    if conv.agent.isRunningOrAsync {
                                        OrbitMacSidebarSpinner(size: 12)
                                    } else if let epoch = OrbitMacSidebarPresentation.parseRfc3339EpochSec(conv.agent.updatedAtRfc3339) {
                                        OrbitSidebarRelativeTimeText(epochSec: epoch, fontSize: 11)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(OrbitMacSidebarRowButtonStyle(isSelected: isSelected, cornerRadius: 7))
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(width: 300)
    }
}
