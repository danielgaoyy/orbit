import SwiftUI

// MARK: - Workspace, Search, Section Header & Pagination Rows for FleetDrawerView

extension FleetDrawerView {
    var searchGlobalButton: some View {
        Button {
            triggerGlobalSearchFromDrawer()
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Search across all hosts"))
                    .font(DrawerTypography.rowTitle(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 8)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            OrbitSidebarRowButtonStyle(
                isSelected: false,
                restingFill: palette.elevated,
                strokeColor: palette.hairline
            )
        )
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 6, leading: DrawerLayout.rowOuterInset, bottom: 6, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    func searchEmptyState(query: String) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(OrbitL10n.fmt("No matches for \"%@\"", query))
                .font(DrawerTypography.rowTitle(.regular))
                .foregroundStyle(palette.fgMuted)

            Button {
                OrbitHaptics.trigger(.light)
                store.drawerSearchQuery = ""
            } label: {
                Text(OrbitL10n.tr("Clear search"))
                    .font(DrawerTypography.meta(.medium))
                    .foregroundStyle(palette.primary)
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
        }
        .padding(.horizontal, DrawerLayout.rowInnerLeading)
        .padding(.vertical, OrbitSpacing.md)
        .listRowInsets(EdgeInsets(top: 2, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    func searchProjectRow(
        hostId: String, name: String, cwd: String, branch: String?, hostDisplayName: String?
    ) -> some View {
        let resolvedHost = chrome.state.hostsById[hostId]
        let compactHost: String? = {
            guard chrome.state.hostCount > 1 else { return nil }
            if let label = resolvedHost?.compactLabel, !label.isEmpty { return label }
            if let fallback = hostDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
                return OrbitFormatters.compactHostLabel(hostId: hostId, displayName: fallback, in: store.hosts)
            }
            return nil
        }()
        return Button {
            OrbitHaptics.trigger(.selection)
            store.startNewSessionDraft(cwd: cwd, hostId: hostId)
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                OrbitProjectTitleHostLayout(spacing: 6) {
                    Text(name)
                        .font(DrawerTypography.rowTitle(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let compactHost {
                        HStack(spacing: 4) {
                            if let state = resolvedHost?.connectionState {
                                Circle()
                                    .fill(palette.connectionColor(state))
                                    .frame(width: 5.5, height: 5.5)
                                    .accessibilityHidden(true)
                            }
                            Text(compactHost)
                                .font(DrawerTypography.badge())
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(softSurfaceFill, in: Capsule())
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: OrbitSpacing.xs)

                if let br = branch, !br.isEmpty {
                    Text(br)
                        .font(DrawerTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 84, alignment: .trailing)
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 7)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 1, leading: DrawerLayout.rowOuterInset, bottom: 1, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    func emptyProjectBanner(isFiltered: Bool) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(
                isFiltered
                    ? OrbitL10n.tr("No active or unread conversations")
                    : OrbitL10n.tr("No projects yet")
            )
            .font(DrawerTypography.rowTitle(.regular))
            .foregroundStyle(palette.fgMuted)

            if isFiltered {
                Button {
                    OrbitHaptics.trigger(.light)
                    store.sidebarThreadFilter = .all
                } label: {
                    Text(OrbitL10n.tr("Show all conversations"))
                        .font(DrawerTypography.meta(.medium))
                        .foregroundStyle(palette.primary)
                        .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
            }
        }
        .padding(.horizontal, DrawerLayout.rowInnerLeading)
        .padding(.vertical, OrbitSpacing.sm)
        .listRowInsets(EdgeInsets(top: 2, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    func organizingProgressRow(status: FfiWorkspaceOrganizeStatus) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 11, lineWidth: 1.35)
            Text(status.message.isEmpty ? OrbitL10n.tr("AI organizing workspaces…") : status.message)
                .font(DrawerTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, DrawerLayout.rowInnerLeading + DrawerLayout.workspaceIndent)
        .padding(.trailing, DrawerLayout.rowInnerTrailing)
        .padding(.vertical, 6)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .listRowInsets(EdgeInsets(top: 1, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    func workspaceHeaderRow(
        workspace: FfiSidebarWorkspaceGroup,
        project: FfiSidebarProjectGroup,
        isCollapsed: Bool
    ) -> some View {
        let extraDirs = project.directories.dropFirst()
        let status = sidebarState.workspaceStatusByKey[
            OrbitSidebarProjectionBuilder.workspaceKey(projectId: project.id, workspaceId: workspace.workspaceId)
        ]
        let memberCount = max(status?.activeThreadCount ?? 0, Int(workspace.peerCount))
        let hasThreads = memberCount > 0
        let hasActiveMember = status?.hasActiveMember == true
        let soleSubtitle = (isCollapsed && memberCount == 1)
            ? OrbitWorkspaceNavigationLogic.soleMemberSubtitle(
                workspaceTitle: workspace.title,
                soleMemberTitle: status?.soleMemberTitle
            )
            : nil
        let awaitingCount = status?.awaitingCount ?? 0
        let errorCount = status?.errorCount ?? 0
        let runningCount = status?.runningCount ?? 0
        let unreadCount = status?.unreadCount ?? 0
        let timerCount = status?.timerCount ?? 0
        let workspaceStatusA11y: String = {
            if workspace.hasConflict { return OrbitL10n.tr("Conflict warning") }
            if awaitingCount > 0 { return OrbitL10n.tr("Approval required") }
            if errorCount > 0 { return OrbitL10n.tr("Error") }
            if runningCount > 0 { return OrbitL10n.tr("Working") }
            if unreadCount > 0 { return OrbitL10n.tr("Unread") }
            if timerCount > 0 { return OrbitL10n.tr("Timer waiting") }
            return ""
        }()

        return HStack(spacing: 2) {
            // Desktop `#182` parity: tapping curated workspace row opens its active/last-visited session.
            Button {
                OrbitHaptics.trigger(.selection)
                store.openWorkspacePrimarySession(hostId: project.hostId, workspaceId: workspace.workspaceId)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: workspace.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(hasActiveMember ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 18, height: 18, alignment: .center)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(workspace.title)
                            .font(.system(.footnote, design: .default, weight: hasActiveMember ? .semibold : .medium))
                            .foregroundStyle(hasActiveMember ? palette.fgPrimary : palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let soleSubtitle {
                            Text(soleSubtitle)
                                .font(DrawerTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 2)
                }
                .padding(.leading, DrawerLayout.rowInnerLeading + DrawerLayout.workspaceIndent)
                .padding(.vertical, soleSubtitle == nil ? 6 : 5)
                .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(
                OrbitSidebarRowButtonStyle(
                    isSelected: isCollapsed && hasActiveMember,
                    selectedFill: selectedRowFill
                )
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(workspace.title)
            .accessibilityValue(
                workspaceStatusA11y.isEmpty
                    ? OrbitL10n.fmt("%d sessions", memberCount)
                    : "\(OrbitL10n.fmt("%d sessions", memberCount)), \(workspaceStatusA11y)"
            )

            // Priority signal cluster: Conflict > Approval > Error > Running > Unread > Timer (C10)
            if workspace.hasConflict {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.warning)
                    .padding(.trailing, 3)
                    .accessibilityHidden(true)
            } else if awaitingCount > 0 {
                HStack(spacing: 3) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 6, height: 6)
                    if awaitingCount > 1 {
                        Text("\(awaitingCount)")
                            .font(DrawerTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                    }
                }
                .padding(.trailing, 3)
                .accessibilityHidden(true)
            } else if errorCount > 0 {
                Circle()
                    .fill(palette.danger)
                    .frame(width: 6, height: 6)
                    .padding(.trailing, 3)
                    .accessibilityHidden(true)
            } else if runningCount > 0 {
                HStack(spacing: 3) {
                    OrbitSpinnerRingView(color: palette.fgSecondary, size: 10.5, lineWidth: 1.3)
                    if runningCount > 1 {
                        Text("\(runningCount)")
                            .font(DrawerTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .padding(.trailing, 3)
                .accessibilityHidden(true)
            } else if unreadCount > 0 {
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 5.5, height: 5.5)
                    .padding(.trailing, 3)
                    .accessibilityHidden(true)
            } else if timerCount > 0 {
                Image(systemName: "alarm")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.trailing, 3)
                    .accessibilityHidden(true)
            }

            // Trailing `N ▾` Directory trigger (when populated) or `+` New Session (when empty)
            if hasThreads {
                Button {
                    OrbitHaptics.trigger(.selection)
                    closeDrawerIfCompact()
                    store.presentSheetSafely(
                        .workspaceSessionDirectory(hostId: project.hostId, workspaceId: workspace.workspaceId)
                    )
                } label: {
                    HStack(spacing: 3) {
                        Text("\(memberCount)")
                            .font(DrawerTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(softSurfaceFill, in: Capsule())
                    .frame(minWidth: DrawerLayout.trailingActionButtonWidth, minHeight: DrawerLayout.projectHeaderMinHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
                .accessibilityLabel(OrbitL10n.fmt("Open %@ directory (%d sessions)", workspace.title, memberCount))
            } else {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.startNewSessionDraft(
                        cwd: workspace.cwd,
                        extraDirs: Array(extraDirs),
                        workspaceId: workspace.workspaceId,
                        hostId: project.hostId
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .hoverEffect(.highlight)
                        .frame(width: DrawerLayout.trailingActionButtonWidth, height: DrawerLayout.projectHeaderMinHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
                .accessibilityLabel(OrbitL10n.fmt("New Session in %@", workspace.title))
            }
        }
        .padding(.trailing, DrawerLayout.trailingActionOuterOffset)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .contextMenu {
            Section {
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        store.toggleWorkspaceCollapsed(workspace.workspaceId)
                    }
                } label: {
                    Label(
                        isCollapsed ? OrbitL10n.tr("Expand Inline") : OrbitL10n.tr("Collapse Inline"),
                        systemImage: isCollapsed ? "chevron.down.circle" : "chevron.up.circle"
                    )
                }

                Button {
                    store.startNewSessionDraft(
                        cwd: workspace.cwd,
                        extraDirs: Array(extraDirs),
                        workspaceId: workspace.workspaceId,
                        hostId: project.hostId
                    )
                } label: {
                    Label(OrbitL10n.tr("New Conversation in Workspace"), systemImage: "square.and.pencil")
                }

                Button {
                    closeDrawerIfCompact()
                    store.openWorkspaceBoard(workspaceId: workspace.workspaceId, hostId: project.hostId)
                } label: {
                    Label(OrbitL10n.tr("Open Mission Board"), systemImage: "doc.richtext")
                }

                Button {
                    closeDrawerIfCompact()
                    store.presentSheetSafely(.spawnPeer(workspaceId: workspace.workspaceId, hostId: project.hostId))
                } label: {
                    Label(OrbitL10n.tr("Add Workspace Peer"), systemImage: "person.badge.plus")
                }

                if workspace.isWorktree || project.isGitRepo {
                    Button {
                        closeDrawerIfCompact()
                        store.presentSheetSafely(.worktreeHandoff(hostId: project.hostId, workspaceId: workspace.workspaceId))
                    } label: {
                        Label(OrbitL10n.tr("Worktree Handoff"), systemImage: "arrow.triangle.branch")
                    }
                }

                if !project.hostId.isEmpty {
                    Button {
                        store.renameTarget = .workspace(
                            hostId: project.hostId,
                            workspaceId: workspace.workspaceId,
                            currentTitle: workspace.title
                        )
                    } label: {
                        Label(OrbitL10n.tr("Rename Workspace"), systemImage: "pencil")
                    }
                }

                let otherWorkspaces = (sidebarState.curatedActiveWorkspacesByProjectId[project.id] ?? [])
                    .filter { $0.workspaceId != workspace.workspaceId }
                if !otherWorkspaces.isEmpty {
                    Menu {
                        ForEach(otherWorkspaces) { target in
                            Button(target.title) {
                                confirmMergeWorkspace = MergeWorkspaceRequest(
                                    hostId: project.hostId,
                                    sourceWorkspaceId: workspace.workspaceId,
                                    sourceTitle: workspace.title,
                                    targetWorkspaceId: target.workspaceId,
                                    targetTitle: target.title,
                                    threadCount: memberCount
                                )
                            }
                        }
                    } label: {
                        Label(OrbitL10n.tr("Merge Into…"), systemImage: "arrow.triangle.merge")
                    }
                }
            }

            Section {
                if hasThreads {
                    Button {
                        confirmArchiveWorkspace = ArchiveWorkspaceRequest(
                            hostId: project.hostId,
                            workspaceId: workspace.workspaceId,
                            title: workspace.title,
                            keepUnclassified: true
                        )
                    } label: {
                        Label(OrbitL10n.tr("Dissolve (Keep Sessions)"), systemImage: "tray")
                    }

                    Button(role: .destructive) {
                        confirmArchiveWorkspace = ArchiveWorkspaceRequest(
                            hostId: project.hostId,
                            workspaceId: workspace.workspaceId,
                            title: workspace.title,
                            keepUnclassified: false
                        )
                    } label: {
                        Label(OrbitL10n.tr("Archive Workspace & Sessions"), systemImage: "archivebox")
                    }
                } else {
                    Button(role: .destructive) {
                        confirmArchiveWorkspace = ArchiveWorkspaceRequest(
                            hostId: project.hostId,
                            workspaceId: workspace.workspaceId,
                            title: workspace.title,
                            keepUnclassified: true,
                            isEmptyDelete: true
                        )
                    } label: {
                        Label(OrbitL10n.tr("Delete Workspace"), systemImage: "trash")
                    }
                }
            }
        }
        .listRowInsets(EdgeInsets(top: 3, leading: DrawerLayout.rowOuterInset, bottom: 1, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    func emptyWorkspacePlaceholderRow(
        workspace: FfiSidebarWorkspaceGroup,
        project: FfiSidebarProjectGroup
    ) -> some View {
        Button {
            OrbitHaptics.trigger(.selection)
            store.startNewSessionDraft(
                cwd: workspace.cwd,
                extraDirs: Array(project.directories.dropFirst()),
                workspaceId: workspace.workspaceId,
                hostId: project.hostId
            )
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 12))
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("Start first conversation"))
                    .font(DrawerTypography.meta(.regular))
                Spacer()
            }
            .foregroundStyle(palette.fgMuted)
            .padding(.leading, DrawerLayout.rowInnerLeading + DrawerLayout.workspaceChildIndent + DrawerLayout.iconColumnWidth + DrawerLayout.iconTitleSpacing)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 6)
            .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
        .listRowInsets(EdgeInsets(top: 0, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    func unclassifiedInboxHeaderRow(
        project: FfiSidebarProjectGroup,
        count: Int,
        isCollapsed: Bool,
        unclassifiedIds: [String]
    ) -> some View {
        HStack(spacing: 4) {
            Button {
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    store.toggleInboxCollapsed(projectId: project.id, currentlyCollapsed: isCollapsed)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 18, height: 18, alignment: .center)
                        .accessibilityHidden(true)

                    HStack(spacing: 5) {
                        Text(OrbitL10n.fmt("Unassigned (%d)", count))
                            .font(DrawerTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isCollapsed)
                            .accessibilityHidden(true)
                    }

                    Spacer(minLength: 2)
                }
                .padding(.leading, DrawerLayout.rowInnerLeading + DrawerLayout.workspaceIndent)
                .padding(.vertical, 6)
                .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
            .accessibilityElement(children: .combine)
            .accessibilityValue(OrbitL10n.tr(isCollapsed ? "Collapsed" : "Expanded"))

            Button {
                OrbitHaptics.trigger(.selection)
                store.organizeProjectWorkspaces(
                    projectRoot: project.primaryCwd,
                    agentIds: unclassifiedIds,
                    autoApply: true,
                    hostId: project.hostId
                )
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .medium))
                        .accessibilityHidden(true)
                    Text(OrbitL10n.tr("AI Organize"))
                        .font(DrawerTypography.meta(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 6)
                .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
            .padding(.trailing, DrawerLayout.rowInnerTrailing - 6)
        }
        .listRowInsets(EdgeInsets(top: 4, leading: DrawerLayout.rowOuterInset, bottom: 1, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: - Section Headers & Pagination

    func sectionHeaderRow(
        _ title: String,
        count: Int? = nil,
        accentColor: Color? = nil,
        topPadding: CGFloat = 14
    ) -> some View {
        HStack(spacing: OrbitSpacing.xs) {
            Text(title)
                .font(DrawerTypography.sectionHeader())
                .foregroundStyle(accentColor ?? palette.fgMuted)

            if let count = count, count > 0 {
                Text("\(count)")
                    .font(DrawerTypography.meta(.semibold))
                    .foregroundStyle((accentColor ?? palette.fgMuted).opacity(0.85))
            }

            Spacer()
        }
        .padding(.leading, DrawerLayout.rowInnerLeading)
        .padding(.trailing, DrawerLayout.rowInnerTrailing)
        .padding(.top, topPadding)
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .listRowInsets(EdgeInsets(top: 0, leading: DrawerLayout.rowOuterInset, bottom: 0, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    func showMoreLessRow(projectId: String, hiddenCount: Int, isExpandedAll: Bool) -> some View {
        Button {
            OrbitHaptics.trigger(.light)
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                if isExpandedAll {
                    store.expandedMoreProjectIds.remove(projectId)
                } else {
                    store.expandedMoreProjectIds.insert(projectId)
                }
            }
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Color.clear
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth)
                    .accessibilityHidden(true)

                Text(isExpandedAll ? OrbitL10n.tr("Show less") : OrbitL10n.fmt("Show %d more…", hiddenCount))
                    .font(DrawerTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted.opacity(0.85))

                Spacer()
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 6)
            .frame(minHeight: DrawerLayout.projectHeaderMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: false, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .listRowInsets(EdgeInsets(top: 1, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

// MARK: - Top Global Nav, Unpaired & Filter Banner Rows

extension FleetDrawerView {
    @ViewBuilder
    var globalNavRows: some View {
        let isPersonalAgentSelected = !chrome.state.isShowingGlobalOverview && chrome.state.isPersonalAgentSelected
        let isAutomationsSelected = chrome.state.isAutomationsSelected
        let pendingCount = chrome.state.personalAgentNeedsYouCount
        let activeScheduleCount = chrome.state.activeScheduleCount

        // 1. Automations
        Button {
            OrbitHaptics.trigger(.selection)
            closeDrawerIfCompact()
            store.presentSheetSafely(.automations)
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(isAutomationsSelected ? palette.fgPrimary : palette.fgSecondary)
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Automations"))
                    .font(DrawerTypography.navTitle(isAutomationsSelected ? .semibold : .regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if activeScheduleCount > 0 {
                    Text("\(activeScheduleCount)")
                        .font(DrawerTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 7)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: isAutomationsSelected, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .accessibilityLabel(OrbitL10n.tr("Automations"))
        .accessibilityValue(
            activeScheduleCount > 0
                ? OrbitL10n.fmt("%d active schedules", activeScheduleCount)
                : ""
        )
        .accessibilityAddTraits(isAutomationsSelected ? .isSelected : [])
        .listRowInsets(EdgeInsets(top: 6, leading: DrawerLayout.rowOuterInset, bottom: 1, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)

        // 2. Personal Agent
        Button {
            OrbitHaptics.trigger(.selection)
            store.openPersonalAgentOrOverview()
        } label: {
            HStack(spacing: DrawerLayout.iconTitleSpacing) {
                Image(systemName: "sparkles")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(isPersonalAgentSelected ? palette.fgPrimary : palette.fgSecondary)
                    .frame(width: DrawerLayout.iconColumnWidth, height: DrawerLayout.iconColumnWidth, alignment: .center)
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Personal Agent"))
                    .font(DrawerTypography.navTitle(isPersonalAgentSelected ? .semibold : .regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(DrawerTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, DrawerLayout.rowInnerLeading)
            .padding(.trailing, DrawerLayout.rowInnerTrailing)
            .padding(.vertical, 7)
            .frame(minHeight: DrawerLayout.singleLineMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitSidebarRowButtonStyle(isSelected: isPersonalAgentSelected, selectedFill: selectedRowFill))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: DrawerLayout.rowCornerRadius, style: .continuous))
        .hoverEffect(.highlight)
        .accessibilityLabel(OrbitL10n.tr("Personal Agent"))
        .accessibilityValue(
            pendingCount > 0
                ? OrbitL10n.fmt("%d pending approvals", pendingCount)
                : ""
        )
        .accessibilityAddTraits(isPersonalAgentSelected ? .isSelected : [])
        .listRowInsets(EdgeInsets(top: 1, leading: DrawerLayout.rowOuterInset, bottom: 2, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    var unpairedDrawerContent: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            Text(
                chrome.state.hasLocalDaemon
                    ? OrbitL10n.tr("Local Orbit daemon detected on this Mac.")
                    : OrbitL10n.tr("Pair your workstation or Linux devbox to inspect projects and live conversations.")
            )
            .font(OrbitTypography.subhead(.regular))
            .foregroundStyle(palette.fgSecondary)

            if chrome.state.hasLocalDaemon {
                Button {
                    OrbitHaptics.trigger(.selection)
                    _ = store.connectLocalSimulatorHost()
                } label: {
                    HStack(spacing: OrbitSpacing.xs) {
                        Image(systemName: "bolt.horizontal.circle.fill")
                            .font(OrbitTypography.iconSmall)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Connect Local Host"))
                            .font(OrbitTypography.subhead(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(height: OrbitSpacing.chromeCircleSize)
                    .background(palette.primary, in: Capsule())
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: false))
            }
        }
        .padding(.horizontal, DrawerLayout.rowInnerLeading)
        .padding(.vertical, OrbitSpacing.lg)
        .listRowInsets(EdgeInsets(top: 6, leading: DrawerLayout.rowOuterInset, bottom: 4, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    var activeUnreadFilterBannerRow: some View {
        HStack(spacing: OrbitSpacing.xs) {
            Text(OrbitL10n.tr("Showing active & unread"))
                .font(DrawerTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                OrbitHaptics.trigger(.light)
                store.sidebarThreadFilter = .all
            } label: {
                Text(OrbitL10n.tr("Reset"))
                    .font(DrawerTypography.meta(.semibold))
                    .foregroundStyle(palette.accentSky)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, DrawerLayout.rowInnerLeading)
        .padding(.vertical, 2)
        .listRowInsets(EdgeInsets(top: 0, leading: DrawerLayout.rowOuterInset, bottom: 4, trailing: DrawerLayout.rowOuterInset))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}
