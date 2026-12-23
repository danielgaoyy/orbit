import Combine
import SwiftUI

// MARK: - Isolated Hydration & Empty State Observer

@MainActor
private final class StageHydrationStateObserver: ObservableObject {
    let statePublisher: AnyPublisher<(Bool, String?), Never>

    init(stageState: OrbitStageStreamState) {
        self.statePublisher = stageState.$isStageHydrating
            .combineLatest(stageState.$activeStageLoadError)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .eraseToAnyPublisher()
    }
}

struct StageEmptyOrHydratingStateView: View {
    @ObservedObject var store: OrbitIosStore
    let stageState: OrbitStageStreamState
    let topInset: CGFloat
    let bottomInset: CGFloat

    @StateObject private var observer: StageHydrationStateObserver
    @State private var isStageHydrating: Bool
    @State private var activeStageLoadError: String?
    @Environment(\.orbitPalette) private var palette
    @ScaledMetric(relativeTo: .title2) private var stateIconSize: CGFloat = 24

    init(
        store: OrbitIosStore,
        stageState: OrbitStageStreamState,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) {
        self.store = store
        self.stageState = stageState
        self.topInset = topInset
        self.bottomInset = bottomInset
        self._observer = StateObject(wrappedValue: StageHydrationStateObserver(stageState: stageState))
        self._isStageHydrating = State(initialValue: stageState.isStageHydrating)
        self._activeStageLoadError = State(initialValue: stageState.activeStageLoadError)
    }

    private var usesNativeScrollContentMargins: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    var body: some View {
        GeometryReader { viewport in
            let centeredHeight = max(0, viewport.size.height - topInset - bottomInset)

            ScrollView {
                VStack(spacing: OrbitSpacing.md) {
                    Spacer(minLength: 24)
                    if isStageHydrating {
                        OrbitSpinnerRingView(color: palette.primary, size: 22)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Loading conversation…"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    } else if let err = activeStageLoadError, !err.isEmpty {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: min(stateIconSize, 36), weight: .medium))
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.xl)
                        Button {
                            OrbitHaptics.trigger(.selection)
                            if let hid = store.selectedHostId, let aid = store.selectedAgentId {
                                store.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        } label: {
                            Text(OrbitL10n.tr("Retry"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.vertical, 8)
                                .background(palette.subtleFill, in: Capsule())
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if store.isActiveAgentPersonalAgent {
                        Image(systemName: "sparkles")
                            .font(.system(size: min(stateIconSize, 36), weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Ask your Personal Agent to coordinate hosts, sessions, or tasks"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.xl)
                    } else {
                        let isOnline = store.activeHost.map { OrbitFormatters.isHostOnline($0.connectionState) } ?? true
                        Image(systemName: isOnline ? "text.bubble" : "wifi.slash")
                            .font(.system(size: min(stateIconSize, 36), weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(
                            isOnline
                                ? OrbitL10n.tr("Ready — send a message to continue")
                                : OrbitL10n.tr("Host offline — reconnect to continue")
                        )
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, OrbitSpacing.xl)
                    }
                    Spacer(minLength: 24)
                }
                .frame(maxWidth: .infinity, minHeight: centeredHeight)
                .padding(.top, topInset)
                .padding(.bottom, usesNativeScrollContentMargins ? 0 : bottomInset)
            }
            .modifier(StageScrollInsetsModifier(top: topInset, bottom: bottomInset))
            .orbitSoftScrollEdgeEffect()
            .scrollDismissesKeyboard(.interactively)
        }
        .onReceive(observer.statePublisher) { hydrating, error in
            if isStageHydrating != hydrating { isStageHydrating = hydrating }
            if activeStageLoadError != error { activeStageLoadError = error }
        }
    }
}

// MARK: - Unpaired Onboarding Zero-State

struct StageUnpairedZeroStateView: View {
    @ObservedObject var store: OrbitIosStore
    let topInset: CGFloat
    let bottomInset: CGFloat

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        GeometryReader { viewport in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: OrbitSpacing.lg) {
                    Spacer(minLength: 24)

                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "network")
                            .font(OrbitTypography.title)
                            .foregroundStyle(palette.primary)
                            .frame(width: 48, height: 48)
                            .background(palette.primary.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .accessibilityHidden(true)

                        Text(OrbitL10n.tr("Connect to Your Computer"))
                            .font(OrbitTypography.title)
                            .foregroundStyle(palette.fgPrimary)
                            .accessibilityAddTraits(.isHeader)

                        let pairHintRaw = OrbitL10n.tr("Open Orbit on your computer (or run `orbit pair` in a terminal) and scan the QR code to connect.")
                        Group {
                            if let parsed = try? AttributedString(
                                markdown: pairHintRaw,
                                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                            ) {
                                Text(parsed)
                            } else {
                                Text(pairHintRaw.replacingOccurrences(of: "`", with: ""))
                            }
                        }
                        .orbitSubheadStyle()
                        .foregroundStyle(palette.fgSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, OrbitSpacing.xl)
                    }

                    VStack(spacing: OrbitSpacing.sm) {
                        if store.localDaemonUri != nil {
                            Button {
                                _ = store.connectLocalSimulatorHost()
                            } label: {
                                HStack(spacing: OrbitSpacing.sm) {
                                    Image(systemName: "bolt.horizontal.circle.fill")
                                        .font(OrbitTypography.icon)
                                        .accessibilityHidden(true)
                                    Text(OrbitL10n.tr("Connect Local Simulator Host"))
                                        .font(OrbitTypography.subhead(.semibold))
                                }
                                .foregroundStyle(palette.onPrimary)
                                .padding(.horizontal, OrbitSpacing.lg)
                                .frame(minWidth: 240, minHeight: OrbitSpacing.hitTarget)
                                .background(palette.primary)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            store.hapticLight()
                            store.presentSheetSafely(.qrPair)
                        } label: {
                            HStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "qrcode.viewfinder")
                                    .font(OrbitTypography.icon)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Scan QR Code"))
                                    .font(OrbitTypography.subhead(.semibold))
                            }
                            .foregroundStyle(store.localDaemonUri == nil ? palette.onPrimary : palette.fgPrimary)
                            .padding(.horizontal, OrbitSpacing.lg)
                            .frame(minWidth: 240, minHeight: OrbitSpacing.hitTarget)
                            .background(store.localDaemonUri == nil ? palette.primary : palette.elevated)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(store.localDaemonUri == nil ? Color.clear : palette.hairline, lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(.plain)

                        if store.pasteboardHasStrings {
                            Button {
                                if let uri = store.readPairingUriFromClipboard() {
                                    _ = store.pairHost(uri: uri)
                                } else {
                                    store.presentSheetSafely(.qrPair)
                                }
                            } label: {
                                HStack(spacing: OrbitSpacing.xs) {
                                    Image(systemName: "doc.on.clipboard")
                                        .font(OrbitTypography.iconSmall)
                                        .accessibilityHidden(true)
                                    Text(OrbitL10n.tr("Paste Pairing URI"))
                                        .font(OrbitTypography.subhead(.medium))
                                }
                                .foregroundStyle(palette.fgSecondary)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Spacer(minLength: 24)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, topInset)
                .padding(.bottom, bottomInset)
                .frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
            .orbitSoftScrollEdgeEffect()
        }
    }
}

// MARK: - New Session Minimalist Zen Canvas (Plan B)

struct StageNewSessionZeroStateView: View {
    @ObservedObject var store: OrbitIosStore
    let topInset: CGFloat
    let bottomInset: CGFloat
    @Binding var isProjectPickerPresented: Bool

    @Environment(\.orbitPalette) private var palette
    @ScaledMetric(relativeTo: .title2) private var launchpadHeadlineSize: CGFloat = 23
    @State private var projectSearchQuery: String = ""
    @State private var cachedFilteredLaunchpadProjects: [FfiLaunchpadProject] = []

    private var usesNativeScrollContentMargins: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    private var activeProjectLabel: String {
        if let matched = store.launchpadProjects.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.path, store.activeCwd)
        }) {
            return matched.name
        }
        return OrbitFormatters.shortPath(store.activeCwd)
    }

    private var activeLaunchpadProject: FfiLaunchpadProject? {
        store.launchpadProjects.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.path, store.activeCwd)
        })
    }

    private var activeGitInspection: FfiGitReposInspection? {
        store.gitReposInspection(for: store.activeCwd)
    }

    private var isActiveFolderGitRepo: Bool {
        if let insp = activeGitInspection { return insp.isGitRepo }
        if let proj = activeLaunchpadProject { return proj.isGitRepo }
        return store.activeGitBranch != nil
    }

    private var activeNestedGitRepos: [FfiNestedGitRepo] {
        if let insp = activeGitInspection, !insp.nestedGitRepos.isEmpty {
            return insp.nestedGitRepos
        }
        return activeLaunchpadProject?.nestedGitRepos ?? []
    }

    private var activeWorktreeLabel: String {
        guard store.draftUseWorktree else { return OrbitL10n.tr("Local") }
        if let nestedPath = store.draftWorktreeRepoPath, !nestedPath.isEmpty {
            return OrbitL10n.fmt("Worktree · %@", OrbitFormatters.shortPath(nestedPath))
        }
        return OrbitL10n.tr("Worktree")
    }

    private var draftSelectedWorkspaceTitle: String {
        if let wsId = store.draftWorkspaceId,
           let ws = store.activeProjectCuratedWorkspaces.first(where: { $0.workspaceId == wsId }) {
            return ws.title
        }
        return OrbitL10n.tr("Unassigned")
    }

    private func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    var body: some View {
        GeometryReader { geo in
            let centeredHeight = max(0, geo.size.height - topInset - bottomInset - OrbitSpacing.md)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    Spacer(minLength: OrbitSpacing.xl)

                    Text(OrbitL10n.tr("What would you like to build?"))
                        .font(.system(size: min(launchpadHeadlineSize, 36), weight: .medium, design: .default))
                        .tracking(-0.35)
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.84)
                        .accessibilityAddTraits(.isHeader)

                    // Compact Contextual Readiness Pills: [Project ▾] [Workspace ▾] [Host ▾] [Local / Worktree ▾]
                    launchpadReadinessPillsRow
                        .padding(.top, 10)

                    // Quiet single-line Git branch or host connection caption
                    if let host = store.activeHost, !OrbitFormatters.isHostOnline(host.connectionState) {
                        let compactHost = OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(palette.connectionColor(host.connectionState))
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                            Text("\(OrbitFormatters.compactTopBarConnectionLabel(for: host)) · \(compactHost)")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.top, 6)
                        .accessibilityElement(children: .combine)
                    } else if let branch = store.activeGitBranch, !branch.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(store.draftUseWorktree ? OrbitL10n.fmt("Worktree from %@", branch) : branch)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.top, 6)
                        .accessibilityElement(children: .combine)
                    } else if !isActiveFolderGitRepo {
                        let nestedCount = activeNestedGitRepos.count
                        Text(
                            nestedCount == 0
                                ? OrbitL10n.tr("Local folder (not a Git repo)")
                                : (nestedCount == 1
                                    ? OrbitL10n.fmt("Multi-repo folder · %d nested Git repo", nestedCount)
                                    : OrbitL10n.fmt("Multi-repo folder · %d nested Git repos", nestedCount))
                        )
                        .font(OrbitTypography.meta(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .padding(.top, 6)
                    }

                    Spacer(minLength: OrbitSpacing.xl)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .frame(minWidth: geo.size.width, minHeight: centeredHeight)
                .padding(.top, topInset)
                .padding(.bottom, usesNativeScrollContentMargins ? OrbitSpacing.md : bottomInset + OrbitSpacing.md)
            }
            .modifier(StageScrollInsetsModifier(top: topInset, bottom: bottomInset))
            .orbitSoftScrollEdgeEffect()
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await store.pullToRefreshStage()
            }
            .onAppear {
                recomputeFilteredLaunchpadProjects()
                store.requestGitReposInspection(for: store.activeCwd)
            }
            .onChange(of: store.activeCwd) { _, nextCwd in
                store.requestGitReposInspection(for: nextCwd)
            }
            .onChange(of: projectSearchQuery) {
                recomputeFilteredLaunchpadProjects()
            }
            .onChange(of: store.launchpadProjects) { _, projects in
                if projects.count <= 8 && isProjectPickerPresented {
                    isProjectPickerPresented = false
                }
                recomputeFilteredLaunchpadProjects()
            }
        }
    }

    private var launchpadReadinessPillsRow: some View {
        OrbitFlowLayout(spacing: OrbitSpacing.sm, rowSpacing: 0, alignment: .center) {
            launchpadProjectPickerControl

            if store.isDraftNewSession && !store.activeProjectCuratedWorkspaces.isEmpty {
                launchpadWorkspaceMenu
            }

            if store.hosts.count > 1, let activeHost = store.activeHost {
                launchpadHostMenu(activeHost: activeHost)
            }

            if store.isDraftNewSession {
                launchpadExecutionMenu
            }
        }
    }

    @ViewBuilder
    private var launchpadProjectPickerControl: some View {
        let pillLabel = launchpadPillLabel {
            Image(systemName: "folder")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .accessibilityHidden(true)
            Text(activeProjectLabel)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .accessibilityHidden(true)
        }

        if store.launchpadProjects.count <= 8 {
            Menu {
                Section(OrbitL10n.tr("Projects")) {
                    if store.launchpadProjects.isEmpty {
                        Button {} label: {
                            Text(OrbitL10n.tr("No projects"))
                        }
                        .disabled(true)
                    } else {
                        ForEach(store.launchpadProjects) { proj in
                            let isSelected = OrbitPathLogic.areCanonicalPathsEqual(proj.path, store.activeCwd)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                store.draftWorkspaceId = nil
                                store.selectWorkspaceDirectory(proj.path)
                            } label: {
                                launchpadMenuItemLabel(
                                    title: proj.name,
                                    subtitle: nonEmptyTrimmed(proj.branch),
                                    systemImage: "folder",
                                    isSelected: isSelected
                                )
                            }
                        }
                    }
                }

                Section {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.openDirectoryBrowser()
                    } label: {
                        Label(OrbitL10n.tr("Add new project…"), systemImage: "folder.badge.plus")
                    }
                }
            } label: {
                pillLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.fmt("Project: %@", activeProjectLabel))
        } else {
            Button {
                store.hapticLight()
                projectSearchQuery = ""
                recomputeFilteredLaunchpadProjects()
                isProjectPickerPresented.toggle()
            } label: {
                pillLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.fmt("Project: %@", activeProjectLabel))
            .orbitCompactPopover(
                isPresented: $isProjectPickerPresented,
                arrowEdge: .top,
                palette: palette
            ) {
                projectPickerPopover(projects: cachedFilteredLaunchpadProjects)
            }
        }
    }

    private var launchpadWorkspaceMenu: some View {
        Menu {
            Section(OrbitL10n.tr("Target Workspace")) {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.draftWorkspaceId = nil
                } label: {
                    launchpadMenuItemLabel(
                        title: OrbitL10n.tr("Unassigned"),
                        subtitle: OrbitL10n.tr("Start standalone in project inbox"),
                        systemImage: "tray",
                        isSelected: store.draftWorkspaceId == nil
                    )
                }

                ForEach(store.activeProjectCuratedWorkspaces, id: \.workspaceId) { ws in
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.draftWorkspaceId = ws.workspaceId
                    } label: {
                        launchpadMenuItemLabel(
                            title: ws.title,
                            subtitle: nonEmptyTrimmed(ws.missionGoal),
                            systemImage: "square.stack.3d.up",
                            isSelected: store.draftWorkspaceId == ws.workspaceId
                        )
                    }
                }
            }
        } label: {
            launchpadPillLabel {
                Image(systemName: store.draftWorkspaceId != nil ? "square.stack.3d.up" : "tray")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(store.draftWorkspaceId != nil ? palette.accentViolet : palette.fgSecondary)
                    .accessibilityHidden(true)
                Text(draftSelectedWorkspaceTitle)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Workspace: %@", draftSelectedWorkspaceTitle))
    }

    private func launchpadHostMenu(activeHost: FfiHostCard) -> some View {
        let activeHostLabel = OrbitFormatters.compactHostLabel(for: activeHost, in: store.hosts)
        return Menu {
            Section(OrbitL10n.tr("Hosts")) {
                ForEach(store.hosts, id: \.hostId) { host in
                    let label = OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
                    let route = OrbitFormatters.compactTopBarConnectionLabel(for: host)
                    let detail = host.lastPingMs.map { "\(route) · \($0)ms" } ?? route
                    let isSelected = host.hostId == store.selectedHostId
                    let icon = OrbitFormatters.isHostOnline(host.connectionState)
                        ? "desktopcomputer"
                        : "bolt.slash"
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.selectHost(host.hostId)
                    } label: {
                        launchpadMenuItemLabel(
                            title: label,
                            subtitle: detail,
                            systemImage: icon,
                            isSelected: isSelected
                        )
                    }
                }
            }
        } label: {
            launchpadPillLabel {
                Circle()
                    .fill(palette.connectionColor(activeHost.connectionState))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(activeHostLabel)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Host: %@", activeHostLabel))
    }

    private var launchpadExecutionMenu: some View {
        let canWorktreeRoot = isActiveFolderGitRepo
        let nestedRepos = activeNestedGitRepos
        let branch = nonEmptyTrimmed(store.activeGitBranch)
        let localSubtitle = branch.map { OrbitL10n.fmt("Edit directly on %@", $0) }
            ?? OrbitL10n.tr("Work directly in project folder")
        let worktreeSubtitle = branch.map { OrbitL10n.fmt("New branch from %@", $0) }
            ?? OrbitL10n.tr("Isolated Git worktree for parallel tasks")

        return Menu {
            Section(OrbitL10n.tr("Execution")) {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.draftWorktreeRepoPath = nil
                    store.setDraftUseWorktree(false)
                } label: {
                    launchpadMenuItemLabel(
                        title: OrbitL10n.tr("Local"),
                        subtitle: localSubtitle,
                        systemImage: "laptopcomputer",
                        isSelected: !store.draftUseWorktree
                    )
                }

                if canWorktreeRoot {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.draftWorktreeRepoPath = nil
                        store.setDraftUseWorktree(true)
                    } label: {
                        launchpadMenuItemLabel(
                            title: OrbitL10n.tr("Worktree"),
                            subtitle: worktreeSubtitle,
                            systemImage: "arrow.triangle.branch",
                            isSelected: store.draftUseWorktree && store.draftWorktreeRepoPath == nil
                        )
                    }
                } else if nestedRepos.isEmpty {
                    Button {} label: {
                        launchpadMenuItemLabel(
                            title: OrbitL10n.tr("Worktree unavailable"),
                            subtitle: OrbitL10n.tr("Selected folder is not a Git repository"),
                            systemImage: "arrow.triangle.branch",
                            isSelected: false
                        )
                    }
                    .disabled(true)
                }
            }

            if !canWorktreeRoot && !nestedRepos.isEmpty {
                Section(OrbitL10n.tr("Worktree in Nested Repo")) {
                    ForEach(nestedRepos) { repo in
                        let isSelected = store.draftUseWorktree
                            && OrbitPathLogic.areCanonicalPathsEqual(store.draftWorktreeRepoPath ?? "", repo.path)
                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.draftWorktreeRepoPath = repo.path
                            store.setDraftUseWorktree(true)
                        } label: {
                            launchpadMenuItemLabel(
                                title: repo.name,
                                subtitle: nonEmptyTrimmed(repo.gitBranch ?? repo.relativePath),
                                systemImage: "arrow.triangle.branch",
                                isSelected: isSelected
                            )
                        }
                    }
                }
            }
        } label: {
            launchpadPillLabel {
                Image(systemName: store.draftUseWorktree ? "arrow.triangle.branch" : "laptopcomputer")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .accessibilityHidden(true)
                Text(activeWorktreeLabel)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Execution environment: %@", activeWorktreeLabel))
    }

    @ViewBuilder
    private func launchpadMenuItemLabel(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        isSelected: Bool
    ) -> some View {
        let icon = isSelected ? "checkmark" : systemImage
        if let subtitle = nonEmptyTrimmed(subtitle) {
            Text(title)
            Text(subtitle)
            Image(systemName: icon)
        } else {
            Label(title, systemImage: icon)
        }
    }

    private var isPathProjectQuery: Bool {
        projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).contains("/")
    }

    private func recomputeFilteredLaunchpadProjects() {
        let source = store.launchpadProjects
        let q = projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            if cachedFilteredLaunchpadProjects != source {
                cachedFilteredLaunchpadProjects = source
            }
            return
        }

        let tokens = q.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else {
            if cachedFilteredLaunchpadProjects != source {
                cachedFilteredLaunchpadProjects = source
            }
            return
        }

        let isPathMode = q.contains("/")

        func isSegmentBoundary(_ text: String, at index: String.Index) -> Bool {
            guard index > text.startIndex else { return true }
            guard index < text.endIndex else { return false }
            let prevIdx = text.index(before: index)
            let prev = text[prevIdx]
            if prev == "-" || prev == "_" || prev == "." || prev == "/" || prev == " " {
                return true
            }
            let curr = text[index]
            return prev.isLowercase && curr.isUppercase
        }

        func scoreToken(_ originalText: String, tokenLower: String) -> Int? {
            let lower = originalText.lowercased()
            if lower == tokenLower { return 0 }
            if lower.hasPrefix(tokenLower) { return 1 }

            var searchStart = lower.startIndex
            var firstMatch: String.Index?
            while searchStart < lower.endIndex,
                  let range = lower.range(of: tokenLower, range: searchStart..<lower.endIndex)
            {
                if firstMatch == nil { firstMatch = range.lowerBound }
                let offset = lower.distance(from: lower.startIndex, to: range.lowerBound)
                if let origIdx = originalText.index(
                    originalText.startIndex,
                    offsetBy: offset,
                    limitedBy: originalText.endIndex
                ), isSegmentBoundary(originalText, at: origIdx) {
                    return 2
                }
                searchStart = lower.index(after: range.lowerBound)
            }
            return firstMatch != nil ? 3 : nil
        }

        func scoreProject(_ proj: FfiLaunchpadProject) -> Int? {
            if isPathMode {
                let tildePath = OrbitPathLogic.compactPath(proj.path)
                var worst = 0
                for token in tokens {
                    let r1 = scoreToken(tildePath, tokenLower: token)
                    let r2 = scoreToken(proj.path, tokenLower: token)
                    let best: Int
                    switch (r1, r2) {
                    case let (lhs?, rhs?): best = min(lhs, rhs)
                    case let (lhs?, nil): best = lhs
                    case let (nil, rhs?): best = rhs
                    case (nil, nil): return nil
                    }
                    worst = max(worst, best)
                }
                return worst
            }

            if tokens.count == 1 {
                return scoreToken(proj.name, tokenLower: tokens[0])
            }

            var worst = 0
            for token in tokens {
                guard let rank = scoreToken(proj.name, tokenLower: token) else {
                    return nil
                }
                worst = max(worst, rank)
            }
            return worst + 1
        }

        let next = source.enumerated()
            .compactMap { idx, proj -> (idx: Int, rank: Int, proj: FfiLaunchpadProject)? in
                guard let rank = scoreProject(proj) else { return nil }
                return (idx, rank, proj)
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.idx < rhs.idx
            }
            .map(\.proj)

        if cachedFilteredLaunchpadProjects != next {
            cachedFilteredLaunchpadProjects = next
        }
    }

    private func compactParentDir(for path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        guard let slashIdx = trimmed.lastIndex(of: "/"), slashIdx > trimmed.startIndex else {
            return OrbitPathLogic.compactPath(trimmed)
        }
        return OrbitPathLogic.compactPath(String(trimmed[..<slashIdx]))
    }

    private func projectPickerPopover(projects: [FfiLaunchpadProject]) -> some View {
        let count = max(1, projects.count)
        let listHeight = min(CGFloat(count) * 48 + 8, 248)
        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: OrbitL10n.tr("Projects"))
                .padding(.horizontal, 10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
                TextField(OrbitL10n.tr("Filter projects…"), text: $projectSearchQuery)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 8)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)

            ScrollView(.vertical, showsIndicators: true) {
                projectRowsStack(projects: projects)
            }
            .frame(height: listHeight)

            OrbitHairline()
                .padding(.horizontal, 20)
                .padding(.vertical, 2)

            OrbitPopoverActionRow(
                title: OrbitL10n.tr("Add new project…"),
                systemImage: "folder.badge.plus"
            ) {
                isProjectPickerPresented = false
                store.openDirectoryBrowser()
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 10)
        .frame(width: 276)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func projectRowsStack(projects: [FfiLaunchpadProject]) -> some View {
        let pathMode = isPathProjectQuery
        return VStack(alignment: .leading, spacing: 2) {
            if projects.isEmpty {
                Text(projectSearchQuery.isEmpty ? OrbitL10n.tr("No projects") : OrbitL10n.tr("No matching projects"))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            } else {
                ForEach(projects) { proj in
                    let isSelected = OrbitPathLogic.areCanonicalPathsEqual(proj.path, store.activeCwd)
                    let rawSubtitle = pathMode ? compactParentDir(for: proj.path) : proj.branch
                    OrbitPopoverOptionRow(
                        title: proj.name,
                        subtitle: nonEmptyTrimmed(rawSubtitle),
                        systemImage: "folder",
                        isSelected: isSelected
                    ) {
                        OrbitHaptics.trigger(.selection)
                        store.draftWorkspaceId = nil
                        store.selectWorkspaceDirectory(proj.path)
                        isProjectPickerPresented = false
                    }
                }
            }
        }
        .padding(.horizontal, 10)
    }

    private func launchpadPillLabel<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 5) {
            content()
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(minHeight: 32)
        .background(palette.subtleFill)
        .clipShape(Capsule())
        .frame(minHeight: OrbitSpacing.hitTarget)
        .contentShape(Rectangle())
    }
}
