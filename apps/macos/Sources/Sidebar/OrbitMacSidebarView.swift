import SwiftUI

// MARK: - Raycast Agents-Inspired Calm Multi-Host macOS Sidebar
// Hosted inside AppKit `NSSplitViewItem(sidebarWithViewController:)` so macOS 14/15 vibrancy
// and macOS 26/27 Liquid Glass apply automatically with zero manual NSVisualEffectView hacks!

struct OrbitMacSidebarView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onOpenSettings: () -> Void
    @FocusState.Binding var isSearchFocused: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredRowId: String?

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sidebar = store.fleet.sidebar
        let multiHost = store.fleet.hosts.count > 1

        VStack(spacing: 0) {
            // Subtle search bar + New Session button
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField(
                        OrbitL10n.tr("Filter sessions…"),
                        text: Binding(
                            get: { store.fleet.searchQuery },
                            set: { next in
                                store.fleet.searchQuery = next
                                store.scheduleSidebarSearchRefresh()
                            }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isSearchFocused)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

                Button {
                    store.startNewSessionDraft()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("New Session (⌘N)"))
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 8)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let attention = sidebar?.needsAttention, !attention.isEmpty {
                        sectionHeader(OrbitL10n.tr("Needs Attention"), count: attention.count, accent: palette.warning, palette: palette)
                        VStack(spacing: 2) {
                            ForEach(attention) { item in
                                conversationRow(item, showHostBadge: multiHost, palette: palette)
                            }
                        }
                    }

                    if let pinned = sidebar?.pinnedConversations, !pinned.isEmpty {
                        sectionHeader(OrbitL10n.tr("Pinned"), count: pinned.count, accent: nil, palette: palette)
                        VStack(spacing: 2) {
                            ForEach(pinned) { item in
                                conversationRow(item, showHostBadge: multiHost, palette: palette)
                            }
                        }
                    }

                    if let projects = sidebar?.projects, !projects.isEmpty {
                        ForEach(projects) { project in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Text(project.name)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                    if let branch = project.gitBranch, !branch.isEmpty {
                                        Text(branch)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    Button {
                                        store.startNewSessionDraft(hostId: project.hostId, cwd: project.primaryCwd)
                                    } label: {
                                        Image(systemName: "plus")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    .buttonStyle(.plain)
                                    .help(OrbitL10n.tr("New session in project"))
                                }
                                .padding(.horizontal, 10)
                                .padding(.top, 2)

                                let allRows = project.conversations + project.workspaces.flatMap(\.conversations)
                                VStack(spacing: 2) {
                                    ForEach(allRows) { item in
                                        conversationRow(item, showHostBadge: multiHost, palette: palette)
                                    }
                                }
                            }
                        }
                    } else if store.bootState == .ready {
                        Text(OrbitL10n.tr("No active conversations yet"))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgFaint)
                            .padding(.horizontal, 12)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 12)
            }

            OrbitMacHairline()

            // Bottom Fleet Status + Native Settings Footer
            HStack(spacing: 8) {
                let onlineCount = store.fleet.hosts.filter {
                    $0.connectionState == .onlineDirect || $0.connectionState == .onlineRelay
                }.count
                Circle()
                    .fill(onlineCount > 0 ? palette.direct : palette.fgMuted)
                    .frame(width: 7, height: 7)
                Text(
                    store.fleet.hosts.isEmpty
                        ? OrbitL10n.tr("Connecting…")
                        : OrbitL10n.fmt("%d/%d hosts online", onlineCount, store.fleet.hosts.count)
                )
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)

                Spacer(minLength: 4)

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Settings (⌘,)"))
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
        }
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
    }

    @ViewBuilder
    private func sectionHeader(_ title: String, count: Int, accent: Color?, palette: OrbitPalette) -> some View {
        HStack(spacing: 5) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(accent ?? palette.fgFaint)
            Text("\(count)")
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(accent ?? palette.fgFaint)
            Spacer()
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private func conversationRow(_ item: FfiSidebarConversation, showHostBadge: Bool, palette: OrbitPalette) -> some View {
        let isSelected = !store.isDraftNewSession
            && store.fleet.selectedHostId == item.hostId
            && store.fleet.selectedAgentId == item.agent.agentId
        let isHovered = hoveredRowId == item.id
        let dotColor: Color? = {
            if item.agent.isAwaitingPermission { return palette.warning }
            if item.agent.isForegroundRunning || item.agent.isRunning { return palette.direct }
            if item.isUnread { return palette.accentSky }
            return nil
        }()

        Button {
            store.selectSession(hostId: item.hostId, agentId: item.agent.agentId)
        } label: {
            HStack(spacing: 7) {
                OrbitProviderIcon(provider: item.agent.provider, size: 14)

                Text(item.agent.title.isEmpty ? item.agent.agentId : item.agent.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if showHostBadge, let host = store.fleet.hosts.first(where: { $0.hostId == item.hostId }) {
                    Text(host.displayName)
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                }

                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: preferences.density.sidebarRowHeight)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : (isHovered ? palette.subtleFill : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredRowId = hovering ? item.id : (hoveredRowId == item.id ? nil : hoveredRowId)
        }
    }
}

/// Thin SwiftUI host view binding `@FocusState` cleanly for AppKit `NSHostingController`.
struct OrbitMacSidebarHostView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let focusSearchNonce: Int
    let onOpenSettings: () -> Void

    @FocusState private var isSearchFocused: Bool

    var body: some View {
        OrbitMacSidebarView(
            store: store,
            preferences: preferences,
            onOpenSettings: onOpenSettings,
            isSearchFocused: $isSearchFocused
        )
        .onChange(of: focusSearchNonce) { _, _ in
            isSearchFocused = true
        }
    }
}
