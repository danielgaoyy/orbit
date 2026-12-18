import SwiftUI

// MARK: - Full Multi-Tab Right Side Panel Workbench (`docs/design/side-panel.md` 100% Parity)

struct OrbitMacInspectorView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var fileFilter: String = ""

    private let catalogTabs: [(kind: OrbitSidePanelTabKind, title: String, icon: String)] = [
        (.overview, "Overview", "list.bullet.rectangle"),
        (.review, "Review", "arrow.left.arrow.right"),
        (.files, "Files", "folder"),
        (.terminal, "Terminal", "terminal"),
        (.sideQuestion, "/btw", "bubble.left.and.text.bubble.right"),
        (.board, "Board", "rectangle.3.group"),
        (.scripts, "Scripts", "play.square.stack"),
        (.artifacts, "Artifacts", "sparkles.rectangle.stack"),
        (.browser, "Browser", "globe"),
    ]

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let openTabs = store.sidePanel.tabs
        let activeTab = store.sidePanel.activeTab
        let secondaryTab = store.sidePanel.splitSecondaryTab

        VStack(spacing: 0) {
            // Multi-Tab Strip (`OrbitSidePanelScopeStore` SSOT — zero flash across session switches!)
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if openTabs.isEmpty {
                            ForEach(catalogTabs.prefix(4), id: \.kind) { quick in
                                Button {
                                    store.openInspectorTab(quick.kind, title: OrbitL10n.tr(quick.title))
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: quick.icon)
                                            .font(.system(size: 10.5, weight: .medium))
                                        Text(OrbitL10n.tr(quick.title))
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(.horizontal, 8)
                                    .frame(height: 25)
                                    .background(palette.subtleFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        } else {
                            ForEach(openTabs) { tab in
                                let isSelected = activeTab?.id == tab.id
                                let isSplit = secondaryTab?.id == tab.id
                                HStack(spacing: 4) {
                                    Button {
                                        store.sidePanel.selectTab(id: tab.id)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: iconName(for: tab.kind))
                                                .font(.system(size: 10.5, weight: .medium))
                                            Text(tab.title)
                                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                                .lineLimit(1)
                                            if isSplit {
                                                Image(systemName: "rectangle.split.1x2")
                                                    .font(.system(size: 9))
                                                    .foregroundStyle(palette.accentSky)
                                            }
                                        }
                                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        closeWorkbenchTab(tab)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundStyle(palette.fgFaint)
                                            .frame(width: 14, height: 14)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.leading, 8)
                                .padding(.trailing, 5)
                                .frame(height: 25)
                                .background(
                                    isSelected ? palette.activeRowFill : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contextMenu {
                                    if openTabs.count > 1 && !isSelected {
                                        Button(isSplit ? OrbitL10n.tr("Unsplit Tab") : OrbitL10n.tr("Open in Split Below")) {
                                            store.sidePanel.setSplitSecondaryTab(id: isSplit ? nil : tab.id)
                                        }
                                    }
                                    Button(OrbitL10n.tr("Close Tab")) {
                                        closeWorkbenchTab(tab)
                                    }
                                }
                            }
                        }
                    }
                }

                Spacer(minLength: 4)

                // Add Tab Menu (`⌘T` / full 9 workbench surfaces + Reopen Closed `⌘⇧T`)
                Menu {
                    ForEach(catalogTabs, id: \.kind) { entry in
                        Button {
                            store.openInspectorTab(entry.kind, title: OrbitL10n.tr(entry.title))
                        } label: {
                            Label(OrbitL10n.tr(entry.title), systemImage: entry.icon)
                        }
                    }
                    Divider()
                    Button {
                        _ = store.sidePanel.reopenLastClosedTab()
                    } label: {
                        Label(OrbitL10n.tr("Reopen Closed Tab (⌘⇧T)"), systemImage: "arrow.uturn.backward")
                    }
                    if secondaryTab != nil {
                        Button {
                            store.sidePanel.setSplitSecondaryTab(id: nil)
                        } label: {
                            Label(OrbitL10n.tr("Close Split Pane"), systemImage: "rectangle")
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Open Workbench Tab"))

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Close Side Panel (⌘\\)"))
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(palette.drawer)

            OrbitMacHairline()

            if let secondaryTab, secondaryTab.id != activeTab?.id {
                VStack(spacing: 0) {
                    tabContent(for: activeTab, palette: palette)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    OrbitMacHairline()
                    tabContent(for: secondaryTab, palette: palette)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(palette.drawer)
            } else {
                tabContent(for: activeTab, palette: palette)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.drawer)
            }
        }
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
    }

    @ViewBuilder
    private func tabContent(for tab: OrbitSidePanelTab?, palette: OrbitPalette) -> some View {
        switch tab?.kind ?? .overview {
        case .overview:
            overviewPane(palette: palette)
        case .review:
            OrbitMacReviewWorkbenchView(store: store, preferences: preferences, initialSelectedPath: tab?.targetId)
        case .files:
            filesExplorerPane(palette: palette)
        case .fileViewer:
            if let path = tab?.targetId, !path.isEmpty {
                OrbitMacCodeEditorView(store: store, preferences: preferences, path: path)
            } else {
                filesExplorerPane(palette: palette)
            }
        case .terminal:
            OrbitMacTerminalWorkbenchView(store: store, preferences: preferences, terminalId: tab?.targetId)
        case .subagent, .peerSplit:
            OrbitMacSubagentWorkbenchView(store: store, preferences: preferences, targetAgentId: tab?.targetId)
        case .sideQuestion:
            OrbitMacSideQuestionWorkbenchView(store: store, preferences: preferences)
        case .board:
            OrbitMacWorkspaceBoardWorkbenchView(store: store, preferences: preferences)
        case .scripts:
            OrbitMacScriptsWorkbenchView(store: store, preferences: preferences)
        case .artifacts:
            OrbitMacArtifactsWorkbenchView(store: store, preferences: preferences)
        case .browser:
            OrbitMacBrowserWorkbenchView(store: store, preferences: preferences)
        }
    }

    @ViewBuilder
    private func overviewPane(palette: OrbitPalette) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let agent = store.activeAgent {
                    OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 7) {
                                OrbitProviderIcon(provider: agent.provider, size: 16)
                                Text(agent.title.isEmpty ? agent.agentId : agent.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                            }
                            metadataRow(OrbitL10n.tr("Host"), value: store.fleet.activeHost?.displayName ?? store.fleet.selectedHostId ?? "—", palette: palette)
                            metadataRow(OrbitL10n.tr("Model"), value: agent.model ?? agent.providerLabel, palette: palette)
                            metadataRow(OrbitL10n.tr("Workspace"), value: OrbitPathLogic.shortPath(agent.cwd), palette: palette, monospaced: true)
                            if let branch = store.activeBranch {
                                metadataRow(OrbitL10n.tr("Branch"), value: branch, palette: palette, monospaced: true)
                            }
                        }
                        .padding(12)
                    }
                } else {
                    Text(OrbitL10n.tr("Select a session to inspect details"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.fgMuted)
                        .padding(16)
                }

                // Quick Workbench Launchpad Grid
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    quickCard(title: "Terminal", icon: "terminal", kind: .terminal, palette: palette)
                    quickCard(title: "Review", icon: "arrow.left.arrow.right", kind: .review, palette: palette)
                    quickCard(title: "/btw", icon: "bubble.left.and.text.bubble.right", kind: .sideQuestion, palette: palette)
                    quickCard(title: "Board", icon: "rectangle.3.group", kind: .board, palette: palette)
                    quickCard(title: "Scripts", icon: "play.square.stack", kind: .scripts, palette: palette)
                    quickCard(title: "Artifacts", icon: "sparkles.rectangle.stack", kind: .artifacts, palette: palette)
                }

                if let diffs = store.activeStageStore?.stage?.sessionTurnDiffs, !diffs.isEmpty {
                    Text(OrbitL10n.tr("Modified Files"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    VStack(spacing: 4) {
                        ForEach(diffs, id: \.path) { file in
                            Button {
                                store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: file.path)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(OrbitPathLogic.basename(file.path))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("+\(file.additions)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.added)
                                    Text("-\(file.deletions)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.removed)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    private func quickCard(title: String, icon: String, kind: OrbitSidePanelTabKind, palette: OrbitPalette) -> some View {
        Button {
            store.openInspectorTab(kind, title: OrbitL10n.tr(title))
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr(title))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func filesExplorerPane(palette: OrbitPalette) -> some View {
        let filtered = fileFilter.isEmpty
            ? Array(store.activeWorkspaceFiles.prefix(250))
            : store.activeWorkspaceFiles.filter { $0.localizedCaseInsensitiveContains(fileFilter) }.prefix(250).map { $0 }

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Filter workspace files…"), text: $fileFilter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            OrbitMacHairline()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filtered, id: \.self) { path in
                        Button {
                            store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(path), targetId: path)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                Text(path)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    private func closeWorkbenchTab(_ tab: OrbitSidePanelTab) {
        if tab.kind == .terminal,
           let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId {
            let resolvedTermId = (tab.targetId?.isEmpty == false ? tab.targetId : nil)
                ?? store.activeTerminalId
                ?? "slot-1"
            OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: resolvedTermId)
        }
        store.sidePanel.closeTab(id: tab.id)
    }

    private func iconName(for kind: OrbitSidePanelTabKind) -> String {
        switch kind {
        case .overview: return "list.bullet.rectangle"
        case .review: return "arrow.left.arrow.right"
        case .files: return "folder"
        case .fileViewer: return "doc.text"
        case .terminal: return "terminal"
        case .subagent, .peerSplit: return "person.2.wave.2"
        case .sideQuestion: return "bubble.left.and.text.bubble.right"
        case .board: return "rectangle.3.group"
        case .scripts: return "play.square.stack"
        case .artifacts: return "sparkles.rectangle.stack"
        case .browser: return "globe"
        }
    }

    @ViewBuilder
    private func metadataRow(_ label: String, value: String, palette: OrbitPalette, monospaced: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11.5, weight: .medium, design: monospaced ? .monospaced : .default))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
        }
    }
}
