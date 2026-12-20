import SwiftUI

// MARK: - Shared Workspace Header Context, Title Trigger & Menus (Mobile Header v2)

enum HeaderTruncation: Equatable {
    case tail
    case middle

    var swiftUI: Text.TruncationMode {
        switch self {
        case .tail: return .tail
        case .middle: return .middle
        }
    }
}

struct HeaderSubtitleParts: Equatable {
    let leading: String
    let separator: String?
    let trailing: String?
    let leadingTruncation: HeaderTruncation
    let trailingTruncation: HeaderTruncation
    let leadingPriority: Double
    let trailingPriority: Double

    static let empty = HeaderSubtitleParts(
        leading: "",
        separator: nil,
        trailing: nil,
        leadingTruncation: .tail,
        trailingTruncation: .tail,
        leadingPriority: 0,
        trailingPriority: 0
    )

    static func single(_ text: String, truncation: HeaderTruncation = .tail) -> HeaderSubtitleParts {
        HeaderSubtitleParts(
            leading: text,
            separator: nil,
            trailing: nil,
            leadingTruncation: truncation,
            trailingTruncation: .tail,
            leadingPriority: 0,
            trailingPriority: 0
        )
    }

    static func pair(
        leading: String,
        separator: String,
        trailing: String,
        leadingTruncation: HeaderTruncation,
        trailingTruncation: HeaderTruncation,
        leadingPriority: Double,
        trailingPriority: Double
    ) -> HeaderSubtitleParts {
        let cleanLeading = leading.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTrailing = trailing.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanLeading.isEmpty {
            return .single(cleanTrailing, truncation: trailingTruncation)
        }
        if cleanTrailing.isEmpty {
            return .single(cleanLeading, truncation: leadingTruncation)
        }
        return HeaderSubtitleParts(
            leading: cleanLeading,
            separator: separator,
            trailing: cleanTrailing,
            leadingTruncation: leadingTruncation,
            trailingTruncation: trailingTruncation,
            leadingPriority: leadingPriority,
            trailingPriority: trailingPriority
        )
    }

    var isEmpty: Bool {
        leading.isEmpty && (trailing?.isEmpty ?? true)
    }

    var plainText: String {
        guard let trailing, !trailing.isEmpty else { return leading }
        guard let separator, !separator.isEmpty else { return "\(leading) \(trailing)" }
        return "\(leading) \(separator) \(trailing)"
    }
}

@MainActor
struct WorkspaceHeaderContext {
    let store: OrbitIosStore
    let canShowInlineInspector: Bool

    let activeHost: FfiHostCard?
    let activeAgent: FfiAgentCard?
    let scopedHostId: String?
    let parentHostId: String?
    let parentAgentId: String?
    let parentAgentTitle: String?
    let isConnectionHealthy: Bool
    let isConnecting: Bool
    let isWorktree: Bool
    let resolvedGitBranch: String
    let compactHostLabel: String
    let model: OrbitHeaderDisplayModel
    let primaryTitle: String
    let subtitleParts: HeaderSubtitleParts
    let renderedSubtitleText: String
    let transportHeaderSummary: String?

    init(store: OrbitIosStore, canShowInlineInspector: Bool) {
        self.store = store
        self.canShowInlineInspector = canShowInlineInspector

        let activeHost = store.activeHost
        let activeAgent = store.isDraftNewSession ? nil : store.activeAgent
        self.activeHost = activeHost
        self.activeAgent = activeAgent
        self.scopedHostId = activeHost?.hostId ?? store.selectedHostId

        let parentAgentId: String? = {
            guard let agent = activeAgent, let pid = agent.parentAgentId, !pid.isEmpty else { return nil }
            return pid
        }()
        let parentHostId: String? = {
            guard let agent = activeAgent, parentAgentId != nil else { return nil }
            let trimmed = agent.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? store.selectedHostId : trimmed
        }()
        let parentAgentTitle: String? = {
            guard let pid = parentAgentId else { return nil }
            let phid = parentHostId ?? store.selectedHostId
            let title = store.detail(forHostId: phid)?.agents.first(where: { $0.agentId == pid })?.title
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty ? OrbitL10n.tr("Parent Session") : title
        }()
        self.parentAgentId = parentAgentId
        self.parentHostId = parentHostId
        self.parentAgentTitle = parentAgentTitle

        let isConnectionHealthy: Bool = {
            guard let host = activeHost else { return false }
            switch host.connectionState {
            case .onlineDirect, .onlineRelay:
                return true
            case .connectingDirect, .connectingRelay, .disconnected:
                return false
            }
        }()
        let isConnecting: Bool = {
            guard let host = activeHost else { return false }
            switch host.connectionState {
            case .connectingDirect, .connectingRelay:
                return true
            case .onlineDirect, .onlineRelay, .disconnected:
                return false
            }
        }()
        self.isConnectionHealthy = isConnectionHealthy
        self.isConnecting = isConnecting

        let isWorktree: Bool = {
            if let branch = activeAgent?.worktreeBranch,
               !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return store.activeWorkspace?.isWorktree == true
        }()
        let resolvedGitBranch: String = {
            if let wb = activeAgent?.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !wb.isEmpty {
                return wb
            }
            if let wsBranch = store.activeWorkspace?.gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !wsBranch.isEmpty {
                return wsBranch
            }
            return store.activeGitBranch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }()
        self.isWorktree = isWorktree
        self.resolvedGitBranch = resolvedGitBranch

        let compactHostLabel: String = {
            guard let host = activeHost else { return "" }
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }()
        self.compactHostLabel = compactHostLabel

        let model = OrbitHeaderDisplayLogic.resolve(OrbitHeaderDisplayInput(
            hasPairedHosts: !store.hosts.isEmpty,
            isShowingGlobalOverview: store.isShowingGlobalOverview,
            isShowingPaSetup: store.isShowingPersonalAgentSetup,
            isPersonalAgentSession: activeAgent?.isPersonalRouter == true,
            isDraft: !store.hosts.isEmpty && !store.isShowingGlobalOverview && !store.isShowingPersonalAgentSetup && activeAgent == nil,
            isNetworkOffline: store.isNetworkOffline,
            agentTitle: activeAgent?.title ?? "",
            parentAgentTitle: parentAgentTitle,
            activeCwd: store.activeCwd,
            hostName: compactHostLabel,
            hostCount: store.hosts.count,
            isConnectionHealthy: isConnectionHealthy,
            isConnecting: isConnecting,
            gitBranch: resolvedGitBranch,
            isWorktree: isWorktree
        ))
        self.model = model

        switch model.titleKind {
        case .orbit:
            self.primaryTitle = "Orbit"
        case .overview:
            self.primaryTitle = OrbitL10n.tr("Overview")
        case .personalAgent:
            self.primaryTitle = OrbitL10n.tr("Personal Agent")
        case .newConversation:
            self.primaryTitle = OrbitL10n.tr("New Conversation")
        case .text:
            self.primaryTitle = model.titleText
        }

        let subtitleParts: HeaderSubtitleParts = {
            switch model.subtitleKind {
            case .none:
                return .empty
            case .hostsCount:
                let count = store.hosts.count
                return .single(OrbitL10n.fmt(count == 1 ? "%d host" : "%d hosts", count))
            case .networkOffline:
                return .single(OrbitL10n.tr("No Internet"))
            case .connecting:
                return .single(OrbitL10n.tr("Reconnecting…"))
            case .offline:
                return .single(OrbitL10n.tr("Offline · Tap to reconnect"))
            case .subagentParent:
                let parent = model.subtitlePrimary.isEmpty ? OrbitL10n.tr("Parent Session") : model.subtitlePrimary
                return .pair(
                    leading: OrbitL10n.tr("Subagent"),
                    separator: "·",
                    trailing: parent,
                    leadingTruncation: .tail,
                    trailingTruncation: .tail,
                    leadingPriority: 1,
                    trailingPriority: 0
                )
            case .worktreeBranch:
                return .single(model.subtitlePrimary, truncation: .middle)
            case .hostWorktree:
                return .pair(
                    leading: model.subtitlePrimary,
                    separator: "·",
                    trailing: model.subtitleSecondary,
                    leadingTruncation: .middle,
                    trailingTruncation: .middle,
                    leadingPriority: 0,
                    trailingPriority: 1
                )
            case .hostRepo:
                return .pair(
                    leading: model.subtitlePrimary,
                    separator: "/",
                    trailing: model.subtitleSecondary,
                    leadingTruncation: .middle,
                    trailingTruncation: .tail,
                    leadingPriority: 0,
                    trailingPriority: 1
                )
            case .repoBranch:
                return .pair(
                    leading: model.subtitlePrimary,
                    separator: "·",
                    trailing: model.subtitleSecondary,
                    leadingTruncation: .tail,
                    trailingTruncation: .middle,
                    leadingPriority: 1,
                    trailingPriority: 0
                )
            case .repo:
                return .single(model.subtitlePrimary, truncation: .tail)
            case .hostSelectProject:
                return .pair(
                    leading: model.subtitlePrimary,
                    separator: "·",
                    trailing: OrbitL10n.tr("Select folder"),
                    leadingTruncation: .middle,
                    trailingTruncation: .tail,
                    leadingPriority: 0,
                    trailingPriority: 1
                )
            case .selectProject:
                return .single(OrbitL10n.tr("Select folder"))
            }
        }()
        self.subtitleParts = subtitleParts
        self.renderedSubtitleText = subtitleParts.plainText

        if let host = activeHost {
            let route = OrbitFormatters.compactTopBarConnectionLabel(for: host)
            let routeSegment: String = {
                if let ping = host.lastPingMs, isConnectionHealthy {
                    return "\(route) (\(ping)ms)"
                }
                return route
            }()
            var segments = [compactHostLabel.isEmpty ? host.hostId : compactHostLabel, routeSegment]
            if !resolvedGitBranch.isEmpty {
                segments.append(resolvedGitBranch)
            }
            if !model.isCwdUnset {
                let compactCwd = OrbitFormatters.compactPath(store.activeCwd)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !compactCwd.isEmpty {
                    segments.append(compactCwd)
                }
            }
            self.transportHeaderSummary = segments.joined(separator: " · ")
        } else {
            self.transportHeaderSummary = nil
        }
    }

    var scopedContextOccupancy: FfiContextOccupancyBreakdown? {
        guard let agent = activeAgent,
              !agent.isPersonalRouter,
              let breakdown = store.activeContextOccupancy else {
            return nil
        }
        if !breakdown.agentId.isEmpty && breakdown.agentId != agent.agentId {
            return nil
        }
        return breakdown
    }

    var terminalCount: Int {
        store.currentHostDetail?.terminals.count ?? 0
    }

    var diffMenuSubtitle: String? {
        let totals = store.diffTotals
        guard totals.fileCount > 0 else { return nil }
        let fileLabel = totals.fileCount == 1
            ? OrbitL10n.fmt("%d file", totals.fileCount)
            : OrbitL10n.fmt("%d files", totals.fileCount)
        if totals.additions > 0 || totals.deletions > 0 {
            return "\(fileLabel) · +\(totals.additions) -\(totals.deletions)"
        }
        return fileLabel
    }

    var subagentCount: Int {
        store.visibleManagedSubagents.count + store.visibleProviderSubagents.count
    }

    var isPinned: Bool {
        guard let hid = scopedHostId, let aid = activeAgent?.agentId else { return false }
        return store.isThreadPinned(hostId: hid, agentId: aid)
    }

    func overviewDotColor(palette: OrbitPalette, isOverviewVisible: Bool = false) -> Color? {
        guard let agent = activeAgent, let hid = scopedHostId else { return nil }
        switch store.topBarOverviewBadgeTone(forAgent: agent, hostId: hid, isOverviewVisible: isOverviewVisible) {
        case .critical: return palette.warning
        case .accent: return palette.direct
        case .muted: return palette.accentSky
        case .none: return nil
        }
    }

    func overviewBadgeAccessibilityValue(isOverviewVisible: Bool = false) -> String {
        guard let agent = activeAgent, let hid = scopedHostId else { return "" }
        if isOverviewVisible { return "" }
        if agent.isPersonalRouter {
            let needsYou = Int(store.personalAgentBriefing?.counts.needsYou ?? store.totalPendingApprovals)
            if needsYou > 0 {
                return OrbitL10n.fmt(needsYou == 1 ? "%d pending approval" : "%d pending approvals", needsYou)
            }
            let running = Int(store.personalAgentBriefing?.counts.running ?? 0)
            if running > 0 {
                return OrbitL10n.tr("Active update")
            }
            return ""
        }
        switch store.topBarOverviewBadgeTone(forAgent: agent, hostId: hid, isOverviewVisible: false) {
        case .critical: return OrbitL10n.tr("Attention needed")
        case .accent: return OrbitL10n.tr("Active update")
        case .muted: return OrbitL10n.tr("Activity available")
        case .none: return ""
        }
    }

    func navigateBackToParent(hostId explicitHostId: String? = nil, agentId explicitAgentId: String? = nil) {
        guard let pid = explicitAgentId ?? parentAgentId, !pid.isEmpty else { return }
        let phid = explicitHostId ?? parentHostId
        OrbitHaptics.trigger(.selection)
        if let phid, !phid.isEmpty {
            store.selectAgent(hostId: phid, agentId: pid)
        } else {
            store.selectAgent(pid)
        }
    }
}

@MainActor
@ViewBuilder
private func workspaceHeaderFolderMenuButtons(
    store: OrbitIosStore,
    scopedHostId: String?,
    isCwdUnset: Bool
) -> some View {
    Button {
        store.hapticLight()
        store.openDirectoryBrowser(hostId: scopedHostId)
    } label: {
        Label(OrbitL10n.tr("Open Folder"), systemImage: "folder")
    }

    if !isCwdUnset {
        let cwdSnapshot = store.activeCwd
        Button {
            store.copyPathToClipboard(cwdSnapshot)
        } label: {
            Label(OrbitL10n.tr("Copy Path"), systemImage: "square.on.square")
        }
    }
}

@MainActor
@ViewBuilder
private func workspaceHeaderEnvironmentMenuItems(
    store: OrbitIosStore,
    canShowInlineInspector: Bool,
    reduceMotion: Bool,
    ctx: WorkspaceHeaderContext,
    onOpenWorkspaceScripts: @escaping (String, String, String) -> Void,
    onOpenWorktreeHandoff: @escaping (String?, String) -> Void
) -> some View {
    let scopedHostId = ctx.scopedHostId

    // Native non-interactive Section header when host telemetry is present; headerless Section when nil (Parity-7).
    if let summary = ctx.transportHeaderSummary, !summary.isEmpty {
        Section {
            workspaceHeaderFolderMenuButtons(
                store: store,
                scopedHostId: scopedHostId,
                isCwdUnset: ctx.model.isCwdUnset
            )
        } header: {
            Text(summary)
        }
    } else {
        Section {
            workspaceHeaderFolderMenuButtons(
                store: store,
                scopedHostId: scopedHostId,
                isCwdUnset: ctx.model.isCwdUnset
            )
        }
    }

    Section(OrbitL10n.tr("Workspace Tools")) {
        Button {
            OrbitHaptics.trigger(.selection)
            store.openWorkspaceFiles(hostId: scopedHostId)
        } label: {
            Text(OrbitL10n.tr("Files"))
            if !store.workspaceFilesList.isEmpty {
                Text("\(store.workspaceFilesList.count)")
            }
            Image(systemName: "folder")
        }

        Button {
            OrbitHaptics.trigger(.selection)
            if canShowInlineInspector {
                store.refreshGitReview()
                store.padInspectorTab = .diff
                store.syncSidePanelScopeOpenTab(.diff)
                OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                    store.isPadDiffInspectorVisible = true
                }
            } else {
                store.openGitDiff(hostId: scopedHostId)
            }
        } label: {
            Text(OrbitL10n.tr("Git Review"))
            if let diffSubtitle = ctx.diffMenuSubtitle {
                Text(diffSubtitle)
            }
            Image(systemName: "arrow.left.arrow.right")
        }

        Button {
            OrbitHaptics.trigger(.selection)
            store.openTerminal(hostId: scopedHostId)
        } label: {
            Text(OrbitL10n.tr("Terminal"))
            if ctx.terminalCount > 0 {
                Text(OrbitL10n.fmt("%d active", ctx.terminalCount))
            }
            Image(systemName: "terminal")
        }

        if let ws = store.activeWorkspace {
            Button {
                OrbitHaptics.trigger(.selection)
                store.openWorkspaceBoard(workspaceId: ws.workspaceId, hostId: scopedHostId)
            } label: {
                Text(OrbitL10n.tr("Mission Board"))
                if ws.boardRevision > 0 {
                    Text("v\(ws.boardRevision)")
                }
                Image(systemName: "doc.richtext")
            }

            if let hid = scopedHostId {
                Button {
                    onOpenWorkspaceScripts(hid, ws.workspaceId, ws.title)
                } label: {
                    let runningScripts = store.workspaceScripts(hostId: hid, workspaceId: ws.workspaceId)
                        .filter { $0.status == .running }
                        .count
                    Text(OrbitL10n.tr("Dev Scripts"))
                    if runningScripts > 0 {
                        Text(OrbitL10n.fmt("%d running", runningScripts))
                    }
                    Image(systemName: "play.rectangle")
                }
            }

            let hasWorktreeHandoff = ws.isWorktree
                || (ctx.activeAgent?.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                || store.activeWorkspacePeers.contains(where: {
                    $0.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                })
            if hasWorktreeHandoff {
                Button {
                    onOpenWorktreeHandoff(scopedHostId, ws.workspaceId)
                } label: {
                    Label(OrbitL10n.tr("Worktree Handoff"), systemImage: "arrow.triangle.branch")
                }
            }
        }

        if let aid = ctx.activeAgent?.agentId, store.activeWorkspace == nil {
            let curatedWorkspaces = store.activeProjectCuratedWorkspaces
            if !curatedWorkspaces.isEmpty {
                Menu {
                    Section {
                        ForEach(curatedWorkspaces, id: \.workspaceId) { ws in
                            Button {
                                store.moveAgentToWorkspace(
                                    agentId: aid,
                                    targetWorkspaceId: ws.workspaceId,
                                    hostId: scopedHostId
                                )
                            } label: {
                                Label(ws.title, systemImage: "square.stack.3d.up")
                            }
                        }
                    }
                    Section {
                        Button {
                            let proj = store.activeProjectGroup
                            store.presentSheetSafely(.createWorkspace(
                                hostId: scopedHostId,
                                projectRoot: store.activeProjectRoot,
                                projectName: proj?.name ?? OrbitFormatters.shortPath(store.activeProjectRoot),
                                isGitRepo: proj?.isGitRepo ?? store.isActiveCwdGitRepo,
                                moveAgentId: aid
                            ))
                        } label: {
                            Label(OrbitL10n.tr("New Mission Workspace…"), systemImage: "plus.rectangle.on.folder")
                        }
                    }
                } label: {
                    Label(OrbitL10n.tr("Group into Workspace…"), systemImage: "tray.and.arrow.up")
                }
            }
        }
    }
}

private struct WorkspaceHeaderTitleLabel: View, Equatable {
    let primaryTitle: String
    let subtitleParts: HeaderSubtitleParts
    let subtitleKind: OrbitHeaderSubtitleKind
    let degradedTone: OrbitHeaderDegradedTone
    let showsTitleChevron: Bool
    let isDark: Bool

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .headline) private var singleLineTitleSize: CGFloat = 17
    @ScaledMetric(relativeTo: .headline) private var sessionTitleSize: CGFloat = 16
    @ScaledMetric(relativeTo: .caption) private var subtitleSize: CGFloat = 12
    @ScaledMetric(relativeTo: .caption2) private var inlineGlyphSize: CGFloat = 11
    @ScaledMetric(relativeTo: .caption2) private var chevronGlyphSize: CGFloat = 10

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.primaryTitle == rhs.primaryTitle
            && lhs.subtitleParts == rhs.subtitleParts
            && lhs.subtitleKind == rhs.subtitleKind
            && lhs.degradedTone == rhs.degradedTone
            && lhs.showsTitleChevron == rhs.showsTitleChevron
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let hasSubtitle = !subtitleParts.isEmpty
        VStack(alignment: .leading, spacing: 1) {
            Text(primaryTitle)
                .font(.system(size: hasSubtitle ? sessionTitleSize : singleLineTitleSize, weight: .semibold, design: .default))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            if hasSubtitle {
                HStack(spacing: 4) {
                    switch degradedTone {
                    case .none:
                        if subtitleKind == .worktreeBranch || subtitleKind == .hostWorktree {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: inlineGlyphSize, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                    case .connecting:
                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 10)
                    case .warning:
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    case .danger:
                        Circle()
                            .fill(palette.danger)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }

                    segmentedSubtitleText

                    if showsTitleChevron {
                        Image(systemName: "chevron.down")
                            .font(.system(size: chevronGlyphSize, weight: .semibold))
                            .foregroundStyle(palette.fgMuted.opacity(0.75))
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.xs)
        .padding(.vertical, OrbitSpacing.xs)
        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var segmentedSubtitleText: some View {
        let color = subtitleColor(for: degradedTone)
        let font = Font.system(size: subtitleSize, weight: .regular, design: .default).monospacedDigit()
        if let trailing = subtitleParts.trailing, !trailing.isEmpty {
            HStack(spacing: 3) {
                Text(subtitleParts.leading)
                    .font(font)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(subtitleParts.leadingTruncation.swiftUI)
                    .layoutPriority(subtitleParts.leadingPriority)

                if let separator = subtitleParts.separator, !separator.isEmpty {
                    Text(separator)
                        .font(font)
                        .foregroundStyle(color.opacity(0.72))
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(2)
                        .accessibilityHidden(true)
                }

                Text(trailing)
                    .font(font)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(subtitleParts.trailingTruncation.swiftUI)
                    .layoutPriority(subtitleParts.trailingPriority)
            }
        } else {
            Text(subtitleParts.leading)
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(subtitleParts.leadingTruncation.swiftUI)
        }
    }

    private func subtitleColor(for tone: OrbitHeaderDegradedTone) -> Color {
        switch tone {
        case .none: return palette.fgMuted
        case .connecting: return palette.fgSecondary
        case .warning: return palette.warning
        case .danger: return palette.danger
        }
    }
}

struct WorkspaceHeaderTitleTrigger: View {
    let ctx: WorkspaceHeaderContext
    let onOpenWorkspaceScripts: (String, String, String) -> Void
    let onOpenWorktreeHandoff: (String?, String) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .headline) private var singleLineTitleSize: CGFloat = 17

    var body: some View {
        let model = ctx.model
        let subtitle = ctx.renderedSubtitleText
        let combinedAccessibilityLabel = subtitle.isEmpty
            ? ctx.primaryTitle
            : "\(ctx.primaryTitle), \(subtitle)"
        let titleLabel = WorkspaceHeaderTitleLabel(
            primaryTitle: ctx.primaryTitle,
            subtitleParts: ctx.subtitleParts,
            subtitleKind: model.subtitleKind,
            degradedTone: model.degradedTone,
            showsTitleChevron: model.showsTitleChevron,
            isDark: palette.isDark
        )

        if model.mode == .draft {
            EmptyView()
        } else if model.titleAction == .pairHost {
            Button {
                OrbitHaptics.trigger(.selection)
                ctx.store.presentSheetSafely(.qrPair)
            } label: {
                Text(ctx.primaryTitle)
                    .font(.system(size: singleLineTitleSize, weight: .semibold, design: .default))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .padding(.horizontal, OrbitSpacing.xs)
                    .padding(.vertical, OrbitSpacing.xs)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Pair Host"))
            .accessibilityHint(OrbitL10n.tr("Opens QR code pairing to add a host"))
        } else if model.titleAction == .reconnect, let host = ctx.activeHost {
            Button {
                OrbitHaptics.trigger(.selection)
                ctx.store.reconnectHost(host.hostId)
            } label: {
                titleLabel.equatable()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(combinedAccessibilityLabel)
            .accessibilityHint(OrbitL10n.tr("Reconnects to this host"))
        } else if model.titleAction == .workspaceMenu {
            Menu {
                workspaceHeaderEnvironmentMenuItems(
                    store: ctx.store,
                    canShowInlineInspector: ctx.canShowInlineInspector,
                    reduceMotion: reduceMotion,
                    ctx: ctx,
                    onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                    onOpenWorktreeHandoff: onOpenWorktreeHandoff
                )
            } label: {
                titleLabel.equatable()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(combinedAccessibilityLabel)
            .accessibilityHint(OrbitL10n.tr("Opens workspace actions and connection details"))
        } else {
            titleLabel
                .equatable()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(combinedAccessibilityLabel)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

@MainActor
@ViewBuilder
func workspaceHeaderMoreMenuItems(
    store: OrbitIosStore,
    palette: OrbitPalette,
    canShowInlineInspector: Bool,
    reduceMotion: Bool = false,
    ctx: WorkspaceHeaderContext,
    isWideBriefingLayout: Bool = false,
    isBriefingRailVisible: Bool = false,
    isCompactingContext: Bool = false,
    isForkingConversation: Bool = false,
    onToggleBriefingRail: @escaping () -> Void = {},
    onOpenWorkspaceScripts: @escaping (String, String, String) -> Void,
    onOpenWorktreeHandoff: @escaping (String?, String) -> Void,
    onOpenContextOccupancy: @escaping () -> Void,
    onForkConversation: @escaping (String, String, Bool) -> Void,
    onCompactContext: @escaping (String, String) -> Void
) -> some View {
    if ctx.model.mode == .overview || ctx.model.mode == .paSetup {
        EmptyView()
    } else {
        let scopedHostId = ctx.scopedHostId

        if isWideBriefingLayout && ctx.model.mode == .personalAgent {
            Section {
                Button {
                    OrbitHaptics.trigger(.selection)
                    onToggleBriefingRail()
                } label: {
                    Label(
                        isBriefingRailVisible
                            ? OrbitL10n.tr("Hide Briefing")
                            : OrbitL10n.tr("Show Briefing"),
                        systemImage: "sidebar.right"
                    )
                }
            }
        }

        if let agent = ctx.activeAgent {
            let scopedOccupancy = ctx.scopedContextOccupancy
            let occupancyTier: OrbitOccupancyTier = scopedOccupancy.map {
                OrbitContextOccupancyLogic.tier(forPercent: $0.occupancyPercent)
            } ?? .normal

            // Parity-6: Top native telemetry Section for Context Window (strictly zero badge dot on `•••`!).
            if !agent.isPersonalRouter {
                Section {
                    Button {
                        onOpenContextOccupancy()
                    } label: {
                        OrbitContextOccupancyMenuLabel(breakdown: scopedOccupancy)
                    }
                }
            }

            // Preserve Workspace Tools access in `.subagent` mode where the title menu is disabled.
            if ctx.model.mode == .subagent {
                Section {
                    Menu {
                        workspaceHeaderEnvironmentMenuItems(
                            store: store,
                            canShowInlineInspector: canShowInlineInspector,
                            reduceMotion: reduceMotion,
                            ctx: ctx,
                            onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                            onOpenWorktreeHandoff: onOpenWorktreeHandoff
                        )
                    } label: {
                        Label(OrbitL10n.tr("Workspace Tools"), systemImage: "wrench.and.screwdriver")
                    }
                }
            }

            // Pure Conversation Actions (1:1 aligned with Desktop TopBar `•••` menu)
            Section {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.isStageFindBarVisible = true
                } label: {
                    Label(OrbitL10n.tr("Find in Chat"), systemImage: "magnifyingglass")
                }

                if !agent.isPersonalRouter {
                    let subagentCount = ctx.subagentCount
                    let bgRunningCount = store.activeRunningBackgroundTaskCount
                    if subagentCount > 0 || bgRunningCount > 0 {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.presentSheetSafely(.subagentsList)
                        } label: {
                            Text(OrbitL10n.tr("Subagents"))
                            if subagentCount > 0 {
                                Text("\(subagentCount)")
                            } else if bgRunningCount > 0 {
                                Text(OrbitL10n.fmt("%d running", bgRunningCount))
                            }
                            Image(systemName: "person.2")
                        }
                    }

                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.openSideQuestion()
                    } label: {
                        Text(OrbitL10n.tr("Side Question (/btw)"))
                        if !store.activeSideQuestions.isEmpty {
                            Text("\(store.activeSideQuestions.count)")
                        }
                        Image(systemName: "bubble.left.and.bubble.right")
                    }

                    Button {
                        if let hid = scopedHostId {
                            onCompactContext(hid, agent.agentId)
                        }
                    } label: {
                        Text(isCompactingContext ? OrbitL10n.tr("Compacting…") : OrbitL10n.tr("Compact Context"))
                        if !isCompactingContext && occupancyTier == .critical {
                            Text(OrbitL10n.tr("Context nearly full"))
                        } else if !isCompactingContext && occupancyTier == .warning {
                            Text(OrbitL10n.tr("Recommended"))
                        }
                        if !isCompactingContext && occupancyTier == .critical {
                            Image(systemName: "rectangle.compress.vertical")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(palette.danger, palette.danger)
                        } else if !isCompactingContext && occupancyTier == .warning {
                            Image(systemName: "rectangle.compress.vertical")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(palette.warning, palette.warning)
                        } else {
                            Image(systemName: "rectangle.compress.vertical")
                        }
                    }
                    .disabled(isCompactingContext || scopedHostId == nil)
                }
            }

            if !agent.isPersonalRouter {
                Section {
                    if let hid = scopedHostId {
                        Button {
                            onForkConversation(hid, agent.agentId, false)
                        } label: {
                            Label(
                                isForkingConversation ? OrbitL10n.tr("Forking…") : OrbitL10n.tr("Fork"),
                                systemImage: "arrow.triangle.branch"
                            )
                        }
                        .disabled(isForkingConversation)

                        if store.isActiveCwdGitRepo {
                            Button {
                                onForkConversation(hid, agent.agentId, true)
                            } label: {
                                Label(OrbitL10n.tr("Fork in Worktree"), systemImage: "folder.badge.plus")
                            }
                            .disabled(isForkingConversation)
                        }

                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.togglePinThread(hostId: hid, agentId: agent.agentId)
                        } label: {
                            Label(
                                ctx.isPinned ? OrbitL10n.tr("Unpin") : OrbitL10n.tr("Pin"),
                                systemImage: ctx.isPinned ? "pin.slash" : "pin"
                            )
                        }

                        Button {
                            store.renameTarget = .agent(
                                hostId: hid,
                                agentId: agent.agentId,
                                currentTitle: agent.title,
                                currentHandle: agent.handle
                            )
                        } label: {
                            Label(OrbitL10n.tr("Rename"), systemImage: "pencil")
                        }
                    }
                }
            }

            Section {
                if let hid = scopedHostId {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.copyThreadTranscript(hostId: hid, agentId: agent.agentId)
                    } label: {
                        Label(OrbitL10n.tr("Copy Transcript"), systemImage: "doc.on.doc")
                    }
                }

                Button {
                    OrbitHaptics.trigger(.selection)
                    store.presentSheetSafely(.transcriptExport(hostId: scopedHostId, agentId: agent.agentId))
                } label: {
                    Label(OrbitL10n.tr("Export Transcript"), systemImage: "square.and.arrow.up")
                }
            }

            if !agent.isPersonalRouter {
                Section {
                    if ctx.parentAgentId != nil {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.detachAgent(agent.agentId, hostId: scopedHostId)
                        } label: {
                            Label(OrbitL10n.tr("Detach Subagent"), systemImage: "arrow.up.right.square")
                        }
                    }

                    Button(role: .destructive) {
                        OrbitHaptics.trigger(.warning)
                        if let pid = ctx.parentAgentId, !pid.isEmpty {
                            let phid = ctx.parentHostId
                            store.archiveManagedSubagent(
                                agent.agentId,
                                childHostId: scopedHostId,
                                parentHostId: phid
                            )
                            ctx.navigateBackToParent(hostId: phid, agentId: pid)
                        } else {
                            store.archiveSession(agent.agentId, hostId: scopedHostId)
                        }
                    } label: {
                        Label {
                            Text(OrbitL10n.tr("Archive"))
                        } icon: {
                            Image(systemName: "archivebox")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(palette.danger, palette.danger)
                        }
                    }
                    .tint(nil)
                }
            }
        } else {
            // Draft state: keep workspace tools directly reachable from `•••`.
            workspaceHeaderEnvironmentMenuItems(
                store: store,
                canShowInlineInspector: canShowInlineInspector,
                reduceMotion: reduceMotion,
                ctx: ctx,
                onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                onOpenWorktreeHandoff: onOpenWorktreeHandoff
            )
        }
    }
}
