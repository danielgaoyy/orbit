import SwiftUI

// MARK: - Unified Floating Workspace Stage Pane (iOS 16.4–27 Liquid Glass + Feather Veil)

struct WorkspaceStagePane: View {
    @ObservedObject var store: OrbitIosStore
    let showSidebarButton: Bool
    var isSidebarVisible: Bool = false
    var isSplitLayout: Bool = false
    let canShowInlineInspector: Bool
    var isWideBriefingLayout: Bool = false
    var isBriefingRailVisible: Bool = false
    var topSafeAreaInset: CGFloat = 0
    var headerLeadingOcclusionInset: CGFloat = 0
    var headerTrailingOcclusionInset: CGFloat = 0
    var isCompactingContext: Bool = false
    var isForkingConversation: Bool = false
    let onToggleSidebar: () -> Void
    var onToggleBriefingRail: () -> Void = {}
    var onOpenWorkspaceScripts: (String, String, String) -> Void = { _, _, _ in }
    var onOpenWorktreeHandoff: (String?, String) -> Void = { _, _ in }
    var onOpenContextOccupancy: () -> Void = {}
    var onForkConversation: (String, String, Bool) -> Void = { _, _, _ in }
    var onCompactContext: (String, String) -> Void = { _, _ in }
    var onHeaderHeightChange: (CGFloat) -> Void = { _ in }

    @Environment(\.orbitPalette) private var palette
    @State private var measuredBarHeight: CGFloat = OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2

    private static var defaultBarHeight: CGFloat {
        OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2
    }

    private func triggerOverviewOrBriefing(ctx: WorkspaceHeaderContext) {
        OrbitHaptics.trigger(.selection)
        if ctx.model.mode == .personalAgent {
            if isWideBriefingLayout {
                onToggleBriefingRail()
            } else {
                store.presentSheetSafely(.personalAgentBriefing)
            }
        } else {
            store.openSessionOverview()
        }
    }

    var body: some View {
        let ctx = WorkspaceHeaderContext(
            store: store,
            canShowInlineInspector: canShowInlineInspector
        )
        let effectiveHeaderHeight = max(Self.defaultBarHeight, measuredBarHeight)

        ZStack(alignment: .top) {
            StreamStageView(
                store: store,
                topHeaderInset: effectiveHeaderHeight,
                isBriefingRailDockedVisible: isWideBriefingLayout && isBriefingRailVisible,
                onOpenBriefingRail: isWideBriefingLayout ? {
                    if !isBriefingRailVisible {
                        onToggleBriefingRail()
                    }
                } : nil,
                onScrolledFromTopChanged: nil
            )

            // Solid status-bar cap + header backdrop; when pinned top chrome (peer strip / find bar / away banner)
            // is visible inside `StreamStageView`, clamp flush at `effectiveHeaderHeight` so pinned chrome is never
            // fogged, and let `StreamStageView` render the feather veil directly beneath the pinned chrome.
            WorkspaceHeaderBackdropVeil(
                topSafeAreaInset: topSafeAreaInset,
                headerHeight: effectiveHeaderHeight
            )

            WorkspaceTopBar(
                store: store,
                showSidebarButton: showSidebarButton,
                isSidebarVisible: isSidebarVisible,
                isSplitLayout: isSplitLayout,
                canShowInlineInspector: canShowInlineInspector,
                isWideBriefingLayout: isWideBriefingLayout,
                isBriefingRailVisible: isBriefingRailVisible,
                headerLeadingOcclusionInset: headerLeadingOcclusionInset,
                headerTrailingOcclusionInset: headerTrailingOcclusionInset,
                isCompactingContext: isCompactingContext,
                isForkingConversation: isForkingConversation,
                onToggleSidebar: onToggleSidebar,
                onToggleBriefingRail: onToggleBriefingRail,
                onTriggerOverviewOrBriefing: { triggerOverviewOrBriefing(ctx: ctx) },
                onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                onOpenWorktreeHandoff: onOpenWorktreeHandoff,
                onOpenContextOccupancy: onOpenContextOccupancy,
                onForkConversation: onForkConversation,
                onCompactContext: onCompactContext,
                precomputedContext: ctx
            )
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            let clamped = max(Self.defaultBarHeight, proxy.size.height)
                            if abs(clamped - measuredBarHeight) > 0.5 {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) { measuredBarHeight = clamped }
                            }
                            onHeaderHeightChange(clamped)
                        }
                        .onChange(of: proxy.size.height) { _, height in
                            let clamped = max(Self.defaultBarHeight, height)
                            if abs(clamped - measuredBarHeight) > 0.5 {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) { measuredBarHeight = clamped }
                            }
                            onHeaderHeightChange(clamped)
                        }
                }
            }
            .animation(nil, value: store.selectedAgentId)
        }
    }
}

// MARK: - Unified Floating Workspace Top Bar (44pt + 6pt×2 = 56pt, Circular Liquid Glass / UltraThinMaterial)

private struct WorkspaceHeaderBackdropVeil: View {
    let topSafeAreaInset: CGFloat
    let headerHeight: CGFloat
    @Environment(\.orbitStageDockMetrics) private var dockMetrics
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let hasPinnedChrome = (dockMetrics?.topChromeHeight ?? 0) > 0.5
        VStack(spacing: 0) {
            if topSafeAreaInset > 0 {
                palette.canvas
                    .frame(height: topSafeAreaInset)
            }
            if hasPinnedChrome {
                // Keep flush behind `WorkspaceTopBar` so `WorkspacePeerStripView` / `findInChatBar` /
                // `personalAgentAwayBanner` are never fogged; `StreamStageView` renders the feather beneath them.
                palette.canvas
                    .frame(height: headerHeight)
            } else {
                OrbitHeaderVeil(height: headerHeight + 24)
            }
        }
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct WorkspaceTopBar: View {
    @ObservedObject var store: OrbitIosStore
    let showSidebarButton: Bool
    var isSidebarVisible: Bool = false
    var isSplitLayout: Bool = false
    let canShowInlineInspector: Bool
    var isWideBriefingLayout: Bool = false
    var isBriefingRailVisible: Bool = false
    var headerLeadingOcclusionInset: CGFloat = 0
    var headerTrailingOcclusionInset: CGFloat = 0
    var isCompactingContext: Bool = false
    var isForkingConversation: Bool = false
    let onToggleSidebar: () -> Void
    var onToggleBriefingRail: () -> Void = {}
    var onTriggerOverviewOrBriefing: () -> Void = {}
    var onOpenWorkspaceScripts: (String, String, String) -> Void = { _, _, _ in }
    var onOpenWorktreeHandoff: (String?, String) -> Void = { _, _ in }
    var onOpenContextOccupancy: () -> Void = {}
    var onForkConversation: (String, String, Bool) -> Void = { _, _, _ in }
    var onCompactContext: (String, String) -> Void = { _, _ in }
    fileprivate var precomputedContext: WorkspaceHeaderContext? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        store: OrbitIosStore,
        showSidebarButton: Bool,
        isSidebarVisible: Bool = false,
        isSplitLayout: Bool = false,
        canShowInlineInspector: Bool,
        isWideBriefingLayout: Bool = false,
        isBriefingRailVisible: Bool = false,
        headerLeadingOcclusionInset: CGFloat = 0,
        headerTrailingOcclusionInset: CGFloat = 0,
        isCompactingContext: Bool = false,
        isForkingConversation: Bool = false,
        onToggleSidebar: @escaping () -> Void,
        onToggleBriefingRail: @escaping () -> Void = {},
        onTriggerOverviewOrBriefing: @escaping () -> Void = {},
        onOpenWorkspaceScripts: @escaping (String, String, String) -> Void = { _, _, _ in },
        onOpenWorktreeHandoff: @escaping (String?, String) -> Void = { _, _ in },
        onOpenContextOccupancy: @escaping () -> Void = {},
        onForkConversation: @escaping (String, String, Bool) -> Void = { _, _, _ in },
        onCompactContext: @escaping (String, String) -> Void = { _, _ in }
    ) {
        self._store = ObservedObject(wrappedValue: store)
        self.showSidebarButton = showSidebarButton
        self.isSidebarVisible = isSidebarVisible
        self.isSplitLayout = isSplitLayout
        self.canShowInlineInspector = canShowInlineInspector
        self.isWideBriefingLayout = isWideBriefingLayout
        self.isBriefingRailVisible = isBriefingRailVisible
        self.headerLeadingOcclusionInset = headerLeadingOcclusionInset
        self.headerTrailingOcclusionInset = headerTrailingOcclusionInset
        self.isCompactingContext = isCompactingContext
        self.isForkingConversation = isForkingConversation
        self.onToggleSidebar = onToggleSidebar
        self.onToggleBriefingRail = onToggleBriefingRail
        self.onTriggerOverviewOrBriefing = onTriggerOverviewOrBriefing
        self.onOpenWorkspaceScripts = onOpenWorkspaceScripts
        self.onOpenWorktreeHandoff = onOpenWorktreeHandoff
        self.onOpenContextOccupancy = onOpenContextOccupancy
        self.onForkConversation = onForkConversation
        self.onCompactContext = onCompactContext
        self.precomputedContext = nil
    }

    fileprivate init(
        store: OrbitIosStore,
        showSidebarButton: Bool,
        isSidebarVisible: Bool = false,
        isSplitLayout: Bool = false,
        canShowInlineInspector: Bool,
        isWideBriefingLayout: Bool = false,
        isBriefingRailVisible: Bool = false,
        headerLeadingOcclusionInset: CGFloat = 0,
        headerTrailingOcclusionInset: CGFloat = 0,
        isCompactingContext: Bool = false,
        isForkingConversation: Bool = false,
        onToggleSidebar: @escaping () -> Void,
        onToggleBriefingRail: @escaping () -> Void = {},
        onTriggerOverviewOrBriefing: @escaping () -> Void = {},
        onOpenWorkspaceScripts: @escaping (String, String, String) -> Void = { _, _, _ in },
        onOpenWorktreeHandoff: @escaping (String?, String) -> Void = { _, _ in },
        onOpenContextOccupancy: @escaping () -> Void = {},
        onForkConversation: @escaping (String, String, Bool) -> Void = { _, _, _ in },
        onCompactContext: @escaping (String, String) -> Void = { _, _ in },
        precomputedContext: WorkspaceHeaderContext
    ) {
        self._store = ObservedObject(wrappedValue: store)
        self.showSidebarButton = showSidebarButton
        self.isSidebarVisible = isSidebarVisible
        self.isSplitLayout = isSplitLayout
        self.canShowInlineInspector = canShowInlineInspector
        self.isWideBriefingLayout = isWideBriefingLayout
        self.isBriefingRailVisible = isBriefingRailVisible
        self.headerLeadingOcclusionInset = headerLeadingOcclusionInset
        self.headerTrailingOcclusionInset = headerTrailingOcclusionInset
        self.isCompactingContext = isCompactingContext
        self.isForkingConversation = isForkingConversation
        self.onToggleSidebar = onToggleSidebar
        self.onToggleBriefingRail = onToggleBriefingRail
        self.onTriggerOverviewOrBriefing = onTriggerOverviewOrBriefing
        self.onOpenWorkspaceScripts = onOpenWorkspaceScripts
        self.onOpenWorktreeHandoff = onOpenWorktreeHandoff
        self.onOpenContextOccupancy = onOpenContextOccupancy
        self.onForkConversation = onForkConversation
        self.onCompactContext = onCompactContext
        self.precomputedContext = precomputedContext
    }

    var body: some View {
        let ctx = precomputedContext ?? WorkspaceHeaderContext(
            store: store,
            canShowInlineInspector: canShowInlineInspector
        )
        // 44pt hit targets hold 40pt circles (2pt side inset), so 14pt horizontal padding aligns circles to 16pt (OrbitSpacing.lg).
        let chromeEdgePadding = OrbitSpacing.lg - ((OrbitSpacing.hitTarget - OrbitSpacing.chromeCircleSize) * 0.5)

        OrbitGlassContainer(spacing: OrbitSpacing.xs) {
            HStack(spacing: OrbitSpacing.xs) {
                if ctx.model.showsLeadingBack {
                    OrbitFloatingChromeButton(
                        systemName: "chevron.left",
                        accessibilityLabel: OrbitL10n.tr("Back to Parent Session")
                    ) {
                        ctx.navigateBackToParent()
                    }
                } else if showSidebarButton {
                    let pendingApprovals = !isSidebarVisible ? store.totalPendingApprovals : 0
                    let sidebarLabel: String = isSplitLayout
                        ? (isSidebarVisible ? OrbitL10n.tr("Collapse Sidebar") : OrbitL10n.tr("Expand Sidebar"))
                        : (isSidebarVisible ? OrbitL10n.tr("Close Sidebar") : OrbitL10n.tr("Open Sidebar"))
                    OrbitFloatingChromeButton(
                        systemName: "sidebar.left",
                        accessibilityLabel: sidebarLabel,
                        isActive: false,
                        badgeColor: pendingApprovals > 0 ? palette.warning : nil,
                        action: onToggleSidebar
                    )
                    .accessibilityIdentifier("Toggle Fleet Sidebar")
                    .accessibilityValue(
                        pendingApprovals > 0
                            ? OrbitL10n.fmt(
                                pendingApprovals == 1 ? "%d pending approval" : "%d pending approvals",
                                pendingApprovals
                            )
                            : ""
                    )
                }

                if ctx.model.mode != .draft {
                    WorkspaceHeaderTitleTrigger(
                        ctx: ctx,
                        onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                        onOpenWorktreeHandoff: onOpenWorktreeHandoff
                    )
                }

                Spacer(minLength: OrbitSpacing.xs)

                if store.hosts.isEmpty {
                    if !isSidebarVisible {
                        OrbitFloatingChromeButton(
                            systemName: "gearshape",
                            accessibilityLabel: OrbitL10n.tr("Settings")
                        ) {
                            OrbitHaptics.trigger(.selection)
                            store.presentSheetSafely(.settings)
                        }
                    }
                } else {
                    if ctx.model.showsOverviewButton {
                        let isBriefingActive = ctx.model.mode == .personalAgent
                            && isWideBriefingLayout
                            && isBriefingRailVisible
                        let isOverviewPanelVisible = isBriefingActive
                            || (ctx.model.mode != .personalAgent
                                && canShowInlineInspector
                                && store.isPadDiffInspectorVisible
                                && store.padInspectorTab == .overview)
                        let dotColor = ctx.overviewDotColor(
                            palette: palette,
                            isOverviewVisible: isOverviewPanelVisible
                        )
                        OrbitFloatingChromeButton(
                            systemName: "list.bullet.rectangle",
                            accessibilityLabel: ctx.model.mode == .personalAgent
                                ? OrbitL10n.tr("Personal Agent Briefing")
                                : OrbitL10n.tr("Session Overview"),
                            isActive: isOverviewPanelVisible,
                            badgeColor: dotColor,
                            action: onTriggerOverviewOrBriefing
                        )
                        .accessibilityValue(ctx.overviewBadgeAccessibilityValue(isOverviewVisible: isOverviewPanelVisible))
                    }

                    // Suppress `•••` on Global Overview & Personal Agent Setup (no menu actions); NO badge dot on `•••`!
                    if ctx.model.mode != .overview && ctx.model.mode != .paSetup {
                        Menu {
                            workspaceHeaderMoreMenuItems(
                                store: store,
                                palette: palette,
                                canShowInlineInspector: canShowInlineInspector,
                                reduceMotion: reduceMotion,
                                ctx: ctx,
                                isWideBriefingLayout: isWideBriefingLayout,
                                isBriefingRailVisible: isBriefingRailVisible,
                                isCompactingContext: isCompactingContext,
                                isForkingConversation: isForkingConversation,
                                onToggleBriefingRail: onToggleBriefingRail,
                                onOpenWorkspaceScripts: onOpenWorkspaceScripts,
                                onOpenWorktreeHandoff: onOpenWorktreeHandoff,
                                onOpenContextOccupancy: onOpenContextOccupancy,
                                onForkConversation: onForkConversation,
                                onCompactContext: onCompactContext
                            )
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(OrbitTypography.icon)
                                .imageScale(.medium)
                                .foregroundStyle(palette.fgPrimary)
                                .frame(width: OrbitSpacing.chromeCircleSize, height: OrbitSpacing.chromeCircleSize)
                                .orbitGlassSurface(
                                    in: Circle(),
                                    interactive: true,
                                    fallbackFill: palette.elevated,
                                    fallbackBorder: palette.hairline,
                                    fallbackShadowOpacity: palette.isDark ? 0.18 : 0.06
                                )
                                .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(OrbitL10n.tr("More Actions"))
                        .accessibilityIdentifier("More Actions")
                        .simultaneousGesture(
                            TapGesture().onEnded {
                                if let agent = ctx.activeAgent, !agent.isPersonalRouter {
                                    store.refreshContextOccupancy(force: false)
                                }
                            }
                        )
                    }
                }
            }
        }
        .padding(.leading, chromeEdgePadding + headerLeadingOcclusionInset)
        .padding(.trailing, chromeEdgePadding + headerTrailingOcclusionInset)
        .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
        .frame(minHeight: OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

// MARK: - iPad 3rd-Column Multi-Tab Inspector (Overview / Diff / Board / Files / Side Q&A)

struct PadMultiTabInspectorView: View {
    @ObservedObject var store: OrbitIosStore
    var trailingOcclusionInset: CGFloat = 0
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var inspectorDockMetrics = OrbitStageDockMetrics()

    private var availableTabs: [OrbitPadInspectorTab] {
        var tabs: [OrbitPadInspectorTab] = [.overview, .diff]
        if let ws = store.activeWorkspace, ws.isCurated || store.activeWorkspacePeers.count > 1 {
            tabs.append(.board)
        }
        tabs.append(.files)
        tabs.append(.sideQuestion)
        if store.inlineSubagentInspectorTarget != nil {
            tabs.append(.subagent)
        }
        return tabs
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(availableTabs) { tab in
                                let selected = store.padInspectorTab == tab
                                Button {
                                    store.hapticLight()
                                    store.padInspectorTab = tab
                                    store.syncSidePanelScopeOpenTab(
                                        tab,
                                        title: tab == .subagent ? store.inlineSubagentInspectorTarget?.title : nil,
                                        targetId: tab == .subagent ? store.inlineSubagentInspectorTarget?.id : nil
                                    )
                                    if tab == .diff {
                                        store.refreshGitReview()
                                    } else if tab == .files && store.workspaceFilesList.isEmpty {
                                        store.refreshWorkspaceFiles()
                                    } else if tab == .board, let wsId = store.activeWorkspace?.workspaceId {
                                        store.fetchWorkspaceBoardAndEvents(wsId, hostId: store.selectedHostId)
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: tab.systemImage)
                                            .font(.system(size: 11, weight: .medium))
                                        Text(
                                            tab == .subagent
                                                ? (store.inlineSubagentInspectorTarget?.title ?? OrbitL10n.tr(tab.label))
                                                : OrbitL10n.tr(tab.label)
                                        )
                                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .foregroundStyle(selected ? palette.primary : palette.fgMuted)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .background(
                                        selected ? palette.primary.opacity(0.14) : Color.clear,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(selected ? palette.primary.opacity(0.35) : Color.clear, lineWidth: 0.75)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(tab)
                            }
                        }
                    }
                    .onAppear {
                        DispatchQueue.main.async {
                            proxy.scrollTo(store.padInspectorTab, anchor: .center)
                        }
                    }
                    .onChange(of: store.padInspectorTab) { _, nextTab in
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            proxy.scrollTo(nextTab, anchor: .center)
                        }
                    }
                }

                Button {
                    store.hapticLight()
                    OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                        store.closeInlineInspector()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Close Inspector"))
            }
            .padding(.leading, OrbitSpacing.sm)
            .padding(.trailing, OrbitSpacing.sm + trailingOcclusionInset)
            .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
            .frame(minHeight: OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2)
            .background(palette.drawer)

            OrbitHairline()

            switch store.padInspectorTab {
            case .overview:
                SessionOverviewPanel(store: store)
            case .diff:
                GitDiffInspectorView(store: store)
            case .board:
                if let wsId = store.activeWorkspace?.workspaceId {
                    WorkspaceBoardPanel(store: store, workspaceId: wsId, hostId: store.selectedHostId)
                } else {
                    SessionOverviewPanel(store: store)
                }
            case .files:
                WorkspaceFilesPanel(
                    store: store,
                    initialPath: store.activeWorkspaceFilePath,
                    onOpenDiff: { path, _, _ in
                        store.jumpToDiffFilePath = path
                        store.refreshGitReview()
                        store.padInspectorTab = .diff
                        store.syncSidePanelScopeOpenTab(.diff, targetId: path)
                    }
                )
            case .sideQuestion:
                SideQuestionPanel(store: store)
            case .subagent:
                if let target = store.inlineSubagentInspectorTarget {
                    SubagentInspectorSheet(
                        store: store,
                        target: target,
                        isInlinePane: true,
                        onClose: {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.panel, reduceMotion: reduceMotion) {
                                store.sidePanelScopeStore.closeTab(id: "subagent:\(target.id)")
                                store.inlineSubagentInspectorTarget = nil
                                store.padInspectorTab = .overview
                            }
                        }
                    )
                } else {
                    SessionOverviewPanel(store: store)
                }
            }
        }
        .environment(\.orbitStageDockMetrics, inspectorDockMetrics)
        .background(palette.drawer)
        .onChange(of: availableTabs) { _, tabs in
            if !tabs.contains(store.padInspectorTab) {
                store.padInspectorTab = .overview
            }
        }
    }
}

struct OrbitRenameAlertModifier: ViewModifier {
    @ObservedObject var store: OrbitIosStore
    let isEnabled: Bool
    let onCommit: (OrbitRenameTarget, String, String) -> Void

    @State private var editingTarget: OrbitRenameTarget?
    @State private var primaryField = ""
    @State private var secondaryField = ""

    private var requestedTarget: OrbitRenameTarget? {
        isEnabled ? store.renameTarget : nil
    }

    private var title: String {
        switch editingTarget {
        case .agent: return OrbitL10n.tr("Rename Conversation")
        case .workspace: return OrbitL10n.tr("Rename Workspace")
        case .project: return OrbitL10n.tr("Rename Project")
        case nil: return OrbitL10n.tr("Rename")
        }
    }

    func body(content: Content) -> some View {
        content
            .onAppear { prepareFields(for: requestedTarget) }
            .onChange(of: requestedTarget) { _, nextTarget in
                prepareFields(for: nextTarget)
            }
            .alert(
                title,
                isPresented: Binding(
                    get: { editingTarget != nil && editingTarget == requestedTarget },
                    set: { if !$0 { clearRequest() } }
                )
            ) {
                TextField(OrbitL10n.tr("Title"), text: $primaryField)
                if case .agent = editingTarget {
                    TextField(OrbitL10n.tr("Peer @handle (optional)"), text: $secondaryField)
                }
                Button(OrbitL10n.tr("Save")) {
                    if let target = editingTarget {
                        onCommit(target, primaryField, secondaryField)
                    }
                    clearRequest()
                }
                if case let .agent(hid, aid, _, _) = editingTarget {
                    Button(OrbitL10n.tr("Reset to Auto-Title")) {
                        store.resetAgentToAutoTitle(hostId: hid, agentId: aid)
                        clearRequest()
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel, action: clearRequest)
            } message: {
                if case .agent = editingTarget {
                    Text(OrbitL10n.tr("Title appears in the sidebar; optional @handle labels peer tabs."))
                } else {
                    Text(OrbitL10n.tr("Enter a new display name."))
                }
            }
    }

    private func prepareFields(for target: OrbitRenameTarget?) {
        switch target {
        case let .agent(_, _, title, handle):
            primaryField = title
            secondaryField = handle ?? ""
        case let .workspace(_, _, title), let .project(_, _, title):
            primaryField = title
            secondaryField = ""
        case nil:
            break
        }
        editingTarget = target
    }

    private func clearRequest() {
        if let editingTarget, editingTarget == requestedTarget {
            store.renameTarget = nil
        }
    }
}
