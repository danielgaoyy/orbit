import SwiftUI

// MARK: - Project Header Row (Equatable)

@MainActor
struct FleetDrawerProjectHeaderRow: View, Equatable {
    let store: OrbitIosStore
    let project: FfiSidebarProjectGroup
    let isCollapsed: Bool
    let isActiveDraft: Bool
    let hasMultipleHosts: Bool
    let host: FleetDrawerChrome.Snapshot.Host?
    let meta: OrbitSidebarProjectHeaderMeta?
    let activeWorkspaces: [FfiWorkspaceSummary]
    let archivedWorkspaces: [FfiWorkspaceSummary]
    let isCompactOverlay: Bool
    let onRenameProject: (FfiSidebarProjectGroup) -> Void
    let onConfirmRemoveProject: (FfiSidebarProjectGroup) -> Void
    let onConfirmArchiveWorkspace: (String, String, String, Bool) -> Void
    let onCreateQuickWorkspace: (FfiSidebarProjectGroup, FfiWorkspaceIsolation) -> Void
    let onRestoreArchivedWorkspace: (String, String, String) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store
            && lhs.isCollapsed == rhs.isCollapsed
            && lhs.isActiveDraft == rhs.isActiveDraft
            && lhs.hasMultipleHosts == rhs.hasMultipleHosts
            && lhs.isCompactOverlay == rhs.isCompactOverlay
            && lhs.host == rhs.host
            && lhs.meta == rhs.meta
            && lhs.activeWorkspaces == rhs.activeWorkspaces
            && lhs.archivedWorkspaces == rhs.archivedWorkspaces
            && lhs.project.id == rhs.project.id
            && lhs.project.hostId == rhs.project.hostId
            && lhs.project.name == rhs.project.name
            && lhs.project.primaryCwd == rhs.project.primaryCwd
            && lhs.project.directories == rhs.project.directories
            && lhs.project.pinnedProjectId == rhs.project.pinnedProjectId
            && lhs.project.isGitRepo == rhs.project.isGitRepo
            && lhs.project.unclassifiedConversations.count == rhs.project.unclassifiedConversations.count
    }

    private var selectedRowFill: Color {
        DrawerLayout.selectedRowFill(for: palette)
    }

    private var collapsedStatusA11y: String {
        if meta?.hasCollapsedApproval == true { return OrbitL10n.tr("Approval required") }
        if meta?.hasCollapsedError == true { return OrbitL10n.tr("Error") }
        if meta?.hasCollapsedRunning == true { return OrbitL10n.tr("Working") }
        if meta?.hasCollapsedUnread == true { return OrbitL10n.tr("Unread") }
        return ""
    }

    private func closeDrawerIfCompact() {
        guard isCompactOverlay else { return }
        OrbitMotion.withResolvedAnimation(OrbitMotion.drawerSpring, reduceMotion: reduceMotion) {
            store.isDrawerOpen = false
        }
    }

    var body: some View {
        let hostId = project.hostId
        let extraDirs = project.directories.dropFirst()
        let stateValue = OrbitL10n.tr(isCollapsed ? "Collapsed" : "Expanded")
        let a11yValue = collapsedStatusA11y.isEmpty ? stateValue : "\(stateValue), \(collapsedStatusA11y)"

        return HStack(spacing: 0) {
            Button {
                // `store.toggleProjectCollapsed` triggers the single haptic pulse (avoid double pulse).
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    store.toggleProjectCollapsed(project.id)
                }
            } label: {
                HStack(spacing: DrawerLayout.iconTitleSpacing) {
                    Image(systemName: "folder")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isActiveDraft ? palette.fgSecondary : palette.fgMuted)
                        .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                        .accessibilityHidden(true)

                    OrbitProjectTitleHostLayout(spacing: 6) {
                        HStack(spacing: 5) {
                            Text(project.name)
                                .font(DrawerTypography.projectTitle(.medium))
                                .foregroundStyle(isActiveDraft ? palette.fgPrimary : palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                                .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isCollapsed)
                                .fixedSize()
                                .layoutPriority(1)
                                .accessibilityHidden(true)
                        }

                        if hasMultipleHosts,
                           let host,
                           !host.compactLabel.isEmpty {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(palette.connectionColor(host.connectionState))
                                    .frame(width: 5.5, height: 5.5)
                                    .accessibilityHidden(true)
                                Text(host.compactLabel)
                                    .font(DrawerTypography.badge())
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(palette.subtleFill, in: Capsule())
                        }
                    }

                    Spacer(minLength: OrbitSpacing.xs)
                }
                .padding(.leading, DrawerLayout.rowInnerLeading)
                .padding(.vertical, 6)
                .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
            .hoverEffect(.highlight)
            .accessibilityElement(children: .combine)
            .accessibilityValue(a11yValue)

            if meta?.hasCollapsedApproval == true {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.warning)
                    .padding(.trailing, 2)
                    .accessibilityHidden(true)
            } else if meta?.hasCollapsedError == true {
                Circle()
                    .fill(palette.danger)
                    .frame(width: 6, height: 6)
                    .padding(.trailing, 2)
                    .accessibilityHidden(true)
            } else if meta?.hasCollapsedRunning == true {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 11, lineWidth: 1.35)
                    .padding(.trailing, 2)
            } else if meta?.hasCollapsedUnread == true {
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 6, height: 6)
                    .padding(.trailing, 2)
                    .accessibilityHidden(true)
            }

            Button {
                OrbitHaptics.trigger(.selection)
                store.startNewSessionDraft(cwd: project.primaryCwd, extraDirs: Array(extraDirs), hostId: hostId)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 30, height: 30)
                    .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .hoverEffect(.highlight)
                    .frame(width: DrawerLayout.trailingActionButtonWidth, height: DrawerLayout.projectHeaderMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
            .accessibilityLabel(OrbitL10n.fmt("New Conversation in %@", project.name))
        }
        .padding(.trailing, DrawerLayout.trailingActionOuterOffset)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .contextMenu {
            if let host, host.connectionState == .disconnected {
                Section {
                    Button {
                        OrbitHaptics.trigger(.action)
                        store.reconnectHost(hostId)
                    } label: {
                        Label(OrbitL10n.fmt("Reconnect %@", host.compactLabel), systemImage: "arrow.clockwise")
                    }
                }
            }

            // Group 1: Session & Directory Actions (Desktop SharedProjectMenu parity, H-03)
            Section {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.startNewSessionDraft(cwd: project.primaryCwd, extraDirs: Array(extraDirs), hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("New Session Here"), systemImage: "square.and.pencil")
                }

                Button {
                    OrbitHaptics.trigger(.selection)
                    closeDrawerIfCompact()
                    store.openDirectoryBrowser(initialPath: project.primaryCwd, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Open Directory"), systemImage: "folder")
                }

                Menu {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        closeDrawerIfCompact()
                        store.presentSheetSafely(.createWorkspace(
                            hostId: hostId,
                            projectRoot: project.primaryCwd,
                            projectName: project.name,
                            isGitRepo: project.isGitRepo,
                            moveAgentId: nil
                        ))
                    } label: {
                        Label(OrbitL10n.tr("Configure Workspace…"), systemImage: "slider.horizontal.3")
                    }

                    Button {
                        onCreateQuickWorkspace(project, .local)
                    } label: {
                        Label(OrbitL10n.tr("New Local Workspace"), systemImage: "square.stack.3d.up")
                    }

                    if project.isGitRepo {
                        Button {
                            onCreateQuickWorkspace(project, .worktree)
                        } label: {
                            Label(OrbitL10n.tr("New Worktree Workspace"), systemImage: "arrow.triangle.branch")
                        }
                    }
                } label: {
                    Label(OrbitL10n.tr("Create Workspace"), systemImage: "plus.rectangle.on.folder")
                }

                Button {
                    onRenameProject(project)
                } label: {
                    Label(OrbitL10n.tr("Rename Project"), systemImage: "pencil")
                }

                if project.pinnedProjectId == nil {
                    Button {
                        store.pinProject(name: project.name, directories: [project.primaryCwd], hostId: hostId)
                    } label: {
                        Label(OrbitL10n.tr("Pin Project"), systemImage: "pin")
                    }
                }
            }

            // Group 2: Active & Archived Workspaces (H-03, project.workspaceIds parity)
            if !activeWorkspaces.isEmpty || !archivedWorkspaces.isEmpty {
                Menu {
                    if !activeWorkspaces.isEmpty {
                        Section(OrbitL10n.tr("Active Workspaces")) {
                            ForEach(activeWorkspaces, id: \.workspaceId) { ws in
                                let displayTitle = ws.title.isEmpty ? OrbitFormatters.shortPath(ws.cwd) : ws.title
                                Menu {
                                    Button {
                                        store.startNewSessionDraft(
                                            cwd: ws.cwd,
                                            extraDirs: Array(extraDirs),
                                            workspaceId: ws.workspaceId,
                                            hostId: hostId
                                        )
                                    } label: {
                                        Label(OrbitL10n.tr("New Session Here"), systemImage: "square.and.pencil")
                                    }

                                    Button {
                                        store.renameTarget = .workspace(
                                            hostId: project.hostId,
                                            workspaceId: ws.workspaceId,
                                            currentTitle: ws.title
                                        )
                                    } label: {
                                        Label(OrbitL10n.tr("Rename Workspace"), systemImage: "pencil")
                                    }

                                    Section {
                                        Button {
                                            onConfirmArchiveWorkspace(project.hostId, ws.workspaceId, displayTitle, true)
                                        } label: {
                                            Label(OrbitL10n.tr("Dissolve (Keep Sessions)"), systemImage: "tray")
                                        }

                                        Button(role: .destructive) {
                                            onConfirmArchiveWorkspace(project.hostId, ws.workspaceId, displayTitle, false)
                                        } label: {
                                            Label(OrbitL10n.tr("Archive Workspace & Sessions"), systemImage: "archivebox")
                                        }
                                    }
                                } label: {
                                    Label(
                                        displayTitle,
                                        systemImage: ws.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up"
                                    )
                                }
                            }
                        }
                    }

                    if !archivedWorkspaces.isEmpty {
                        Section(OrbitL10n.tr("Archived Workspaces")) {
                            ForEach(archivedWorkspaces, id: \.workspaceId) { ws in
                                Button {
                                    onRestoreArchivedWorkspace(project.hostId, ws.workspaceId, ws.title)
                                } label: {
                                    Label(
                                        OrbitL10n.fmt("Restore %@", ws.title.isEmpty ? OrbitFormatters.shortPath(ws.cwd) : ws.title),
                                        systemImage: "arrow.uturn.backward"
                                    )
                                }
                            }
                        }
                    }
                } label: {
                    Label(OrbitL10n.tr("Workspaces"), systemImage: "square.stack.3d.up")
                }
            }

            // Group 3: Organization & Tools
            Section {
                if !project.unclassifiedConversations.isEmpty {
                    Button {
                        store.organizeProjectWorkspaces(
                            projectRoot: project.primaryCwd,
                            agentIds: project.unclassifiedConversations.map(\.agent.agentId),
                            autoApply: true,
                            hostId: hostId
                        )
                    } label: {
                        Label(OrbitL10n.tr("AI Organize Workspaces"), systemImage: "sparkles")
                    }
                }

                Button {
                    closeDrawerIfCompact()
                    store.selectWorkspaceDirectory(project.primaryCwd, hostId: hostId)
                    store.openWorkspaceFiles(hostId: hostId, rootCwd: project.primaryCwd)
                } label: {
                    Label(OrbitL10n.tr("Files"), systemImage: "doc.text.magnifyingglass")
                }

                Button {
                    store.inspectGitDiff(inCwd: project.primaryCwd, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Git Review"), systemImage: "arrow.left.arrow.right")
                }

                Button {
                    store.openTerminal(inCwd: project.primaryCwd, hostId: hostId)
                } label: {
                    Label(OrbitL10n.tr("Terminal"), systemImage: "terminal")
                }

                Button {
                    store.copyPathToClipboard(project.primaryCwd)
                } label: {
                    Label(OrbitL10n.tr("Copy Path"), systemImage: "square.on.square")
                }

                if let meta {
                    if meta.hostProjectIndex > 0 {
                        Button {
                            store.moveProject(
                                offset: -1, hostProjectSortOrderKeys: meta.hostProjectSortOrderKeys,
                                hostProjectIndex: meta.hostProjectIndex
                            )
                        } label: {
                            Label(OrbitL10n.tr("Move Project Up"), systemImage: "arrow.up")
                        }
                    }
                    if meta.hostProjectIndex + 1 < meta.hostProjectSortOrderKeys.count {
                        Button {
                            store.moveProject(
                                offset: 1, hostProjectSortOrderKeys: meta.hostProjectSortOrderKeys,
                                hostProjectIndex: meta.hostProjectIndex
                            )
                        } label: {
                            Label(OrbitL10n.tr("Move Project Down"), systemImage: "arrow.down")
                        }
                    }
                }
            }

            // Group 4: Destructive Project Management (supports both pinned & unpinned projects, C16)
            Section {
                if let pinnedId = project.pinnedProjectId {
                    Button {
                        store.unpinProject(pinnedId, hostId: project.hostId)
                    } label: {
                        Label(OrbitL10n.tr("Unpin Project"), systemImage: "pin.slash")
                    }
                }

                Button(role: .destructive) {
                    onConfirmRemoveProject(project)
                } label: {
                    Label(
                        project.pinnedProjectId != nil
                            ? OrbitL10n.tr("Remove Project")
                            : OrbitL10n.tr("Hide Project"),
                        systemImage: project.pinnedProjectId != nil ? "trash" : "eye.slash"
                    )
                }
            }
        }
    }
}

// MARK: - Sidebar Workspace v2 Actions

extension FleetDrawerView {
    func createQuickWorkspaceV2(
        project: FfiSidebarProjectGroup,
        isolation: FfiWorkspaceIsolation
    ) {
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            let outcome = await store.createWorkspaceV2(
                hostId: project.hostId,
                sourceCwd: project.primaryCwd,
                title: nil,
                isolation: isolation,
                worktreeMode: .branchOff
            )
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(project.hostId)
                store.showToast(
                    isolation == .worktree
                        ? OrbitL10n.tr("Created worktree workspace")
                        : OrbitL10n.tr("Created workspace")
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    func archiveProjectWorkspace(
        hostId: String,
        workspaceId: String,
        keepUnclassified: Bool,
        isEmptyDelete: Bool = false
    ) {
        OrbitHaptics.trigger(.warning)
        Task { @MainActor in
            let outcome = await store.archiveWorkspaceV2(
                hostId: hostId,
                workspaceId: workspaceId,
                keepAgentsUnclassified: keepUnclassified
            )
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                if !keepUnclassified {
                    store.clearStageIfActiveWorkspaceArchived(hostId: hostId, workspaceId: workspaceId)
                }
                store.reloadHostDetail(hostId)
                store.refreshSidebar()
                store.showToast(
                    isEmptyDelete
                        ? OrbitL10n.tr("Deleted workspace")
                        : keepUnclassified
                            ? OrbitL10n.tr("Dissolved workspace")
                            : OrbitL10n.tr("Archived workspace")
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    func restoreArchivedWorkspace(
        hostId: String,
        workspaceId: String,
        title: String
    ) {
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            let outcome = await store.unarchiveWorkspace(hostId: hostId, workspaceId: workspaceId)
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(hostId)
                store.showToast(
                    title.isEmpty
                        ? OrbitL10n.tr("Restored workspace")
                        : OrbitL10n.fmt("Restored %@", title)
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }
}
