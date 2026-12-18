import SwiftUI

// MARK: - On-Demand Per-Session Right Inspector (`OrbitSidePanelScopeStore` SSOT)

struct OrbitMacInspectorView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var fileFilter: String = ""

    private let quickTabs: [(kind: OrbitSidePanelTabKind, title: String, icon: String)] = [
        (.overview, "Overview", "list.bullet.rectangle"),
        (.review, "Review", "arrow.left.arrow.right"),
        (.files, "Files", "folder"),
    ]

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let activeKind = store.sidePanel.activeTab?.kind ?? .overview

        VStack(spacing: 0) {
            // Crisp Inspector Tab Strip
            HStack(spacing: 4) {
                ForEach(quickTabs, id: \.kind) { tab in
                    let isSelected = activeKind == tab.kind
                    Button {
                        store.openInspectorTab(tab.kind, title: OrbitL10n.tr(tab.title))
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11, weight: .medium))
                            Text(OrbitL10n.tr(tab.title))
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        }
                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(
                            isSelected ? palette.activeRowFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 4)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Close Inspector (⌘\\)"))
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(palette.drawer)

            OrbitMacHairline()

            Group {
                switch activeKind {
                case .review:
                    reviewPane(palette: palette)
                case .files, .fileViewer:
                    filesPane(palette: palette)
                default:
                    overviewPane(palette: palette)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.drawer)
        }
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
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

                if let diffs = store.activeStageStore?.stage?.sessionTurnDiffs, !diffs.isEmpty {
                    Text(OrbitL10n.tr("Modified Files"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    VStack(spacing: 4) {
                        ForEach(diffs, id: \.path) { file in
                            Button {
                                store.openInspectorTab(.review, targetId: file.path)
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

    @ViewBuilder
    private func reviewPane(palette: OrbitPalette) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(store.activeGitReview?.branch ?? OrbitL10n.tr("Git Review"))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer()
                    OrbitMacPillButton(title: OrbitL10n.tr("Refresh"), systemImage: "arrow.clockwise") {
                        Task { @MainActor in await store.refreshActiveInspectorContent() }
                    }
                }

                if let review = store.activeGitReview, !review.diffFiles.isEmpty {
                    ForEach(review.diffFiles, id: \.path) { file in
                        OrbitMacSurfaceCard(cornerRadius: 9, fill: palette.code) {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 6) {
                                    Text(file.path)
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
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
                                .padding(.vertical, 7)

                                OrbitMacHairline()

                                VStack(alignment: .leading, spacing: 1) {
                                    ForEach(Array(file.lines.prefix(60).enumerated()), id: \.offset) { _, line in
                                        HStack(spacing: 6) {
                                            Text(linePrefix(line.kind))
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(lineColor(line.kind, palette: palette))
                                            Text(line.content)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(lineColor(line.kind, palette: palette))
                                                .lineLimit(1)
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 1)
                                        .background(lineBackground(line.kind, palette: palette))
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                } else {
                    Text(OrbitL10n.tr("Working tree clean"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.top, 16)
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func filesPane(palette: OrbitPalette) -> some View {
        let filtered = fileFilter.isEmpty
            ? Array(store.activeWorkspaceFiles.prefix(200))
            : store.activeWorkspaceFiles.filter { $0.localizedCaseInsensitiveContains(fileFilter) }.prefix(200).map { $0 }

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

            if let preview = store.activeFilePreview, let path = store.activeFilePreviewPath {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Button {
                            store.clearFilePreview()
                        } label: {
                            Label(OrbitL10n.tr("Files"), systemImage: "chevron.left")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.plain)
                        Text(OrbitPathLogic.basename(path))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    OrbitMacHairline()

                    ScrollView([.vertical, .horizontal]) {
                        Text(preview.content)
                            .font(preferences.density.scaledCodeFont)
                            .foregroundStyle(palette.fgPrimary)
                            .textSelection(.enabled)
                            .padding(12)
                    }
                    .background(palette.code)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered, id: \.self) { path in
                            Button {
                                Task { @MainActor in await store.loadFilePreview(path: path) }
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

    private func linePrefix(_ kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader: return "@@"
        default: return " "
        }
    }

    private func lineColor(_ kind: FfiDiffLineKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .added: return palette.added
        case .removed: return palette.removed
        case .hunkHeader: return palette.accentSky
        default: return palette.fgSecondary
        }
    }

    private func lineBackground(_ kind: FfiDiffLineKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .added: return palette.added.opacity(0.10)
        case .removed: return palette.removed.opacity(0.10)
        default: return Color.clear
        }
    }
}
