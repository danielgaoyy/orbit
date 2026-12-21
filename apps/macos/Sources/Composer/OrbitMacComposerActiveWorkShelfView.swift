import AppKit
import Foundation
import OrbitAppleDesign
import SwiftUI

// MARK: - Pure Presentation Logic for Composer Active Subagents & Background Tasks Shelf

public struct OrbitComposerActiveWorkSummary: Equatable, Sendable {
    public let activeSubagents: [OrbitOverviewSubagentItem]
    public let activeBackgroundTasks: [FfiSessionBackgroundTask]
    public let awaitingSubagentCount: Int
    public let runningSubagentCount: Int
    public let runningTaskCount: Int
    public let headline: String
    public let detailHint: String?

    public var hasApprovalAlert: Bool {
        awaitingSubagentCount > 0
    }

    public var totalActiveCount: Int {
        activeSubagents.count + activeBackgroundTasks.count
    }

    public init(
        activeSubagents: [OrbitOverviewSubagentItem],
        activeBackgroundTasks: [FfiSessionBackgroundTask],
        awaitingSubagentCount: Int,
        runningSubagentCount: Int,
        runningTaskCount: Int,
        headline: String,
        detailHint: String?
    ) {
        self.activeSubagents = activeSubagents
        self.activeBackgroundTasks = activeBackgroundTasks
        self.awaitingSubagentCount = awaitingSubagentCount
        self.runningSubagentCount = runningSubagentCount
        self.runningTaskCount = runningTaskCount
        self.headline = headline
        self.detailHint = detailHint
    }
}

public enum OrbitComposerActiveWorkShelfLogic {
    /// Projects ONLY live, actionable work for the Composer docked shelf:
    /// - Subagents in `.awaitingPermission` (sorted first) or `.running`
    /// - Running non-timer background tasks (shell/async processes; quiet armed timers stay in Overview)
    /// Returns `nil` when nothing is actively running or awaiting approval so the shelf collapses to 0pt.
    public static func resolve(
        subagents: [OrbitOverviewSubagentItem],
        backgroundTasks: [FfiSessionBackgroundTask]
    ) -> OrbitComposerActiveWorkSummary? {
        let awaitingSubagents = subagents.filter { $0.status == .awaitingPermission }
        let runningSubagents = subagents.filter { $0.status == .running }
        let orderedSubagents = awaitingSubagents + runningSubagents

        let activeTasks = backgroundTasks.filter {
            $0.status == .running && !OrbitMacStageOverviewLogic.isTimerBackgroundTask($0)
        }

        guard !orderedSubagents.isEmpty || !activeTasks.isEmpty else {
            return nil
        }

        var parts: [String] = []
        if !awaitingSubagents.isEmpty {
            parts.append(
                awaitingSubagents.count == 1
                    ? OrbitL10n.tr("1 subagent needs approval")
                    : OrbitL10n.fmt("%d subagents need approval", awaitingSubagents.count)
            )
        }
        if !runningSubagents.isEmpty {
            parts.append(
                runningSubagents.count == 1
                    ? OrbitL10n.tr("1 subagent working")
                    : OrbitL10n.fmt("%d subagents working", runningSubagents.count)
            )
        }
        if !activeTasks.isEmpty {
            parts.append(
                activeTasks.count == 1
                    ? OrbitL10n.tr("1 background task running")
                    : OrbitL10n.fmt("%d background tasks running", activeTasks.count)
            )
        }

        let detailHint: String? = {
            if let firstAwaiting = awaitingSubagents.first {
                return clippedHint(firstAwaiting.title)
            }
            if orderedSubagents.count == 1 && activeTasks.isEmpty {
                return clippedHint(orderedSubagents[0].title)
            }
            if activeTasks.count == 1 && orderedSubagents.isEmpty {
                let t = activeTasks[0]
                return clippedHint(t.title.isEmpty ? t.subtitle : t.title)
            }
            if let firstSub = orderedSubagents.first {
                return clippedHint(firstSub.title)
            }
            if let firstTask = activeTasks.first {
                return clippedHint(firstTask.title.isEmpty ? firstTask.subtitle : firstTask.title)
            }
            return nil
        }()

        return OrbitComposerActiveWorkSummary(
            activeSubagents: orderedSubagents,
            activeBackgroundTasks: activeTasks,
            awaitingSubagentCount: awaitingSubagents.count,
            runningSubagentCount: runningSubagents.count,
            runningTaskCount: activeTasks.count,
            headline: parts.joined(separator: " · "),
            detailHint: detailHint
        )
    }

    private static func clippedHint(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= 40 {
            return cleaned
        }
        return String(cleaned.prefix(39)) + "…"
    }
}

// MARK: - Floating Liquid Glass Active Subagents & Background Tasks Shelf Above Composer

public struct OrbitMacComposerActiveWorkShelfView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var stageStore: OrbitStageStore
    public let hostId: String
    public let agentId: String
    public var bottomSpacing: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var isHeaderHovered: Bool = false
    @State private var isStoppingBackground: Bool = false

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        stageStore: OrbitStageStore,
        hostId: String,
        agentId: String,
        bottomSpacing: CGFloat = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.stageStore = stageStore
        self.hostId = hostId
        self.agentId = agentId
        self.bottomSpacing = bottomSpacing
    }

    public var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let insights = stageStore.insights
        let rawBackgroundTasks = insights?.backgroundTasks ?? []
        let insightsSubagents = insights?.subagents ?? []
        let agentCard = stageStore.agentCard
        // Fast O(1) short-circuit BEFORE touching `store.fleet.hostDetailsById`, `store.fleet.hosts`,
        // or `store.sidePanel.isOpen` so normal sessions — including sessions with only *settled*
        // historical subagents/tasks in `insights` — never re-evaluate on unrelated fleet updates.
        let hasLiveBackgroundTask = rawBackgroundTasks.contains {
            $0.status == .running && !OrbitMacStageOverviewLogic.isTimerBackgroundTask($0)
        }
        let hasLiveInsightsSubagent = insightsSubagents.contains { $0.status == .running }
        let hasCandidateWork = hasLiveBackgroundTask
            || hasLiveInsightsSubagent
            || agentCard?.hasRunningSubagents == true
            || agentCard?.hasBackgroundTasks == true
            || agentCard?.isBackgroundWaiting == true
            || store.fleet.totalPendingApprovals > 0
        if !hasCandidateWork {
            EmptyView()
        } else {
            activeWorkBody(
                insightsSubagents: insightsSubagents,
                rawBackgroundTasks: rawBackgroundTasks,
                agentCard: agentCard
            )
        }
    }

    @ViewBuilder
    private func activeWorkBody(
        insightsSubagents: [FfiSessionSubagentEntry],
        rawBackgroundTasks: [FfiSessionBackgroundTask],
        agentCard: FfiAgentCard?
    ) -> some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = "\(hostId)::\(agentId)"
        let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
        let allSubagents = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: hostId,
            parentAgentId: agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: hostsById,
            insightsSubagents: insightsSubagents,
            archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
            backgroundTasks: rawBackgroundTasks
        )
        let summary = OrbitComposerActiveWorkShelfLogic.resolve(
            subagents: allSubagents,
            backgroundTasks: rawBackgroundTasks
        )
        let hasPendingDecisions = !stageStore.pendingPermissions.isEmpty
            || !stageStore.pendingQuestions.isEmpty
            || stageStore.pendingPlanApproval != nil
        let isForegroundRunning = agentCard?.isForegroundRunning ?? false
        let canStopBackground = !isForegroundRunning && ((summary?.runningTaskCount ?? 0) > 0)
        let activeSideTab = store.sidePanel.isOpen ? store.sidePanel.activeTab : nil

        Group {
            if let summary {
                let isOpen = isExpanded && !hasPendingDecisions
                let subagentAvatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(allSubagents)
                let previewAvatars = Array(summary.activeSubagents.prefix(3))

                VStack(alignment: .leading, spacing: 0) {
                    // Compact Single-Line Header (36pt, matches PlanShelf & GoalShelf)
                    HStack(spacing: 6) {
                        Button {
                            guard !hasPendingDecisions else { return }
                            OrbitMotion.withResolvedAnimation(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion) {
                                isExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                leadingGlyph(
                                    summary: summary,
                                    previewAvatars: previewAvatars,
                                    avatarsById: subagentAvatarsById,
                                    palette: palette
                                )

                                Text(summary.headline)
                                    .font(.system(size: 13, weight: summary.hasApprovalAlert ? .semibold : .medium))
                                    .foregroundStyle(
                                        summary.hasApprovalAlert
                                            ? palette.warning
                                            : palette.fgPrimary
                                    )
                                    .lineLimit(1)

                                if !isOpen, let hint = summary.detailHint, !hint.isEmpty {
                                    Text("·")
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.fgFaint)

                                    Text(hint)
                                        .font(.system(size: 13))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }

                                Spacer(minLength: 6)

                                if summary.totalActiveCount > 1 && !isOpen {
                                    Text("\(summary.totalActiveCount)")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(
                                            summary.hasApprovalAlert ? palette.warning : palette.fgMuted
                                        )
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            (summary.hasApprovalAlert
                                                ? palette.warning.opacity(0.14)
                                                : palette.subtleFill),
                                            in: Capsule()
                                        )
                                }

                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(summary.hasApprovalAlert ? palette.warning : palette.fgMuted)
                                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                                    .animation(
                                        OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion),
                                        value: isOpen
                                    )
                            }
                            .padding(.horizontal, 13)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(hasPendingDecisions)
                        .orbitPointingHandCursor(!hasPendingDecisions)
                    }
                    .background(
                        isHeaderHovered && !hasPendingDecisions ? palette.subtleFill.opacity(0.55) : Color.clear,
                        in: UnevenRoundedRectangle(
                            topLeadingRadius: 16,
                            bottomLeadingRadius: isOpen ? 0 : 16,
                            bottomTrailingRadius: isOpen ? 0 : 16,
                            topTrailingRadius: 16,
                            style: .continuous
                        )
                    )
                    .onHover { isHeaderHovered = $0 }

                    // Expanded Ledger Body (bottom-anchored so header glides cleanly above Composer)
                    OrbitMacCollapsibleRegion(
                        isExpanded: isOpen,
                        anchor: .bottom,
                        resetIdentity: scope,
                        showTopHairline: true
                    ) {
                        OrbitMacBoundedScrollBox(maxHeight: 196) {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(summary.activeSubagents) { item in
                                    OrbitActiveWorkSubagentRow(
                                        item: item,
                                        parentHostId: hostId,
                                        avatarAsset: subagentAvatarsById[item.id],
                                        isSelected: isSubagentRowSelected(item, activeSideTab: activeSideTab),
                                        palette: palette,
                                        onOpen: { openSubagent(item) },
                                        onOpenLog: item.logPath.map { logPath in
                                            { openLogFile(path: logPath, targetHostId: item.hostId) }
                                        }
                                    )
                                }

                                ForEach(summary.activeBackgroundTasks, id: \.id) { task in
                                    OrbitActiveWorkBackgroundTaskRow(
                                        task: task,
                                        palette: palette,
                                        canStop: canStopBackground,
                                        isStopping: isStoppingBackground,
                                        onSelect: {
                                            if let path = task.logPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                                               !path.isEmpty {
                                                openLogFile(path: path, targetHostId: hostId)
                                            } else {
                                                store.ui.openOverviewSectionRequest = .tasks
                                                store.toggleOverviewPanel(preferences: preferences, openOverride: true)
                                            }
                                        },
                                        onStop: { stopBackgroundTasks() }
                                    )
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 7)
                        }
                    }
                }
                .opacity(hasPendingDecisions ? 0.72 : 1.0)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .orbitLiquidGlassSurface(cornerRadius: 16)
                .overlay {
                    if summary.hasApprovalAlert {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(palette.warning.opacity(0.45), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.bottom, bottomSpacing)
                .environment(\.orbitPalette, palette)
            }
        }
        .onChange(of: scope) { _, _ in
            isExpanded = false
            isHeaderHovered = false
            isStoppingBackground = false
        }
        .onChange(of: summary == nil) { _, isEmpty in
            if isEmpty && isExpanded {
                isExpanded = false
            }
        }
    }

    @ViewBuilder
    private func leadingGlyph(
        summary: OrbitComposerActiveWorkSummary,
        previewAvatars: [OrbitOverviewSubagentItem],
        avatarsById: [String: OrbitSubagentAvatarAsset],
        palette: OrbitPalette
    ) -> some View {
        if !previewAvatars.isEmpty {
            HStack(spacing: -6) {
                ForEach(Array(previewAvatars.enumerated()), id: \.element.id) { idx, item in
                    OrbitSubagentAvatarView(
                        seed: item.avatarSeed,
                        size: 20,
                        assetOverride: avatarsById[item.id],
                        status: item.avatarStatus,
                        showStatusBadge: false
                    )
                    .padding(1)
                    .background(palette.elevated.opacity(0.95), in: Circle())
                    .zIndex(Double(previewAvatars.count - idx))
                }
            }
        } else if summary.hasApprovalAlert {
            OrbitLucideIcon(.shieldAlert, size: 14)
                .foregroundStyle(palette.warning)
                .frame(width: 16, height: 16)
        } else {
            OrbitMacActivitySpinner(.inline)
                .frame(width: 16, height: 16)
        }
    }

    private func isSubagentRowSelected(
        _ item: OrbitOverviewSubagentItem,
        activeSideTab: OrbitSidePanelTab?
    ) -> Bool {
        guard activeSideTab?.kind == .subagent else { return false }
        if let childId = item.childAgentId, !childId.isEmpty {
            let scopedTarget = (!item.hostId.isEmpty && item.hostId != hostId)
                ? "\(item.hostId)::\(childId)"
                : childId
            return activeSideTab?.targetId == scopedTarget
                || activeSideTab?.targetId == childId
                || activeSideTab?.targetId == "\(item.hostId)::\(childId)"
        }
        if let pid = item.providerSubagentId, !pid.isEmpty {
            let scopedTarget = (!item.hostId.isEmpty && item.hostId != hostId)
                ? "\(item.hostId)::\(pid)"
                : pid
            return activeSideTab?.providerSubagentId == pid
                || activeSideTab?.targetId == scopedTarget
                || activeSideTab?.targetId == pid
                || activeSideTab?.targetId == item.id
        }
        return false
    }

    private func openSubagent(_ item: OrbitOverviewSubagentItem) {
        if let childId = item.childAgentId, !childId.isEmpty {
            let targetId = (!item.hostId.isEmpty && item.hostId != hostId)
                ? "\(item.hostId)::\(childId)"
                : childId
            store.openInspectorTab(
                .subagent,
                title: item.title,
                targetId: targetId,
                parentAgentId: item.parentAgentId ?? agentId,
                explicitHostId: item.hostId.isEmpty ? nil : item.hostId
            )
        } else if let pid = item.providerSubagentId, !pid.isEmpty {
            let targetId = (!item.hostId.isEmpty && item.hostId != hostId)
                ? "\(item.hostId)::\(pid)"
                : pid
            store.openInspectorTab(
                .subagent,
                title: item.title,
                targetId: targetId,
                providerSubagentId: pid,
                parentAgentId: item.parentAgentId ?? agentId,
                explicitHostId: item.hostId.isEmpty ? nil : item.hostId
            )
        }
    }

    private func openLogFile(path: String, targetHostId: String) {
        store.openInspectorTab(
            .fileViewer,
            title: OrbitPathLogic.basename(path),
            targetId: path,
            explicitHostId: targetHostId.isEmpty ? nil : targetHostId
        )
    }

    private func stopBackgroundTasks() {
        guard !isStoppingBackground, let core = store.session?.core else { return }
        let targetHost = hostId
        let targetAgent = agentId
        isStoppingBackground = true
        Task { @MainActor in
            defer { isStoppingBackground = false }
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: targetHost, agentId: targetAgent)
            }
        }
    }
}

// MARK: - Expanded Active Subagent Row

private struct OrbitActiveWorkSubagentRow: View {
    let item: OrbitOverviewSubagentItem
    let parentHostId: String
    let avatarAsset: OrbitSubagentAvatarAsset?
    let isSelected: Bool
    let palette: OrbitPalette
    let onOpen: () -> Void
    let onOpenLog: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    private var isClickable: Bool {
        if item.isManaged, let childId = item.childAgentId, !childId.isEmpty {
            return true
        }
        if let providerSub = item.providerSubagentId, !providerSub.isEmpty {
            return true
        }
        return false
    }

    private var isAwaiting: Bool {
        item.status == .awaitingPermission
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    OrbitSubagentAvatarView(
                        seed: item.avatarSeed,
                        size: 22,
                        assetOverride: avatarAsset,
                        status: item.avatarStatus,
                        showStatusBadge: false
                    )

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(item.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            if let provider = item.provider {
                                OrbitProviderIcon(provider: provider, size: 11)
                            }
                            if let model = item.model, !model.isEmpty {
                                Text(model)
                                    .lineLimit(1)
                            }
                            if let hostName = item.hostName, !hostName.isEmpty, item.hostId != parentHostId {
                                Text("· \(hostName)")
                                    .lineLimit(1)
                            }
                            Text("· \(isAwaiting ? OrbitL10n.tr("Approval Required") : OrbitL10n.tr("Running"))")
                                .foregroundStyle(isAwaiting ? palette.warning : palette.direct)
                                .lineLimit(1)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                    }

                    Spacer(minLength: 6)

                    if isAwaiting {
                        HStack(spacing: 3) {
                            Text(OrbitL10n.tr("overview.review", defaultValue: "Review"))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                    } else if isClickable {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgFaint)
                            .opacity(isHovered || isSelected ? 1 : 0.6)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isClickable)
            .orbitPointingHandCursor(isClickable)

            if isHovered, let onOpenLog {
                Button(action: onOpenLog) {
                    Image(systemName: "doc.plaintext")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 24, height: 24)
                        .background(palette.subtleFill, in: Circle())
                }
                .buttonStyle(.plain)
                .orbitPointingHandCursor()
                .padding(.trailing, 4)
                .help(OrbitL10n.tr("Open Log"))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(
                    isSelected
                        ? palette.activeRowFill
                        : (isHovered ? palette.subtleFill.opacity(0.7) : Color.clear)
                )
        )
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Expanded Active Background Task Row

private struct OrbitActiveWorkBackgroundTaskRow: View {
    let task: FfiSessionBackgroundTask
    let palette: OrbitPalette
    let canStop: Bool
    let isStopping: Bool
    let onSelect: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        let titleText = task.title.isEmpty ? task.subtitle : task.title
        let previewText: String? = {
            if let cmd = task.command?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cmd.isEmpty,
               cmd != titleText {
                return cmd
            }
            return OrbitMacStageOverviewLogic.cleanBackgroundOutputPreview(task.outputPreview)
        }()

        HStack(spacing: 6) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    OrbitMacActivitySpinner(.inline)
                        .frame(width: 22, height: 22)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(titleText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if let previewText, !previewText.isEmpty {
                            Text(previewText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 6)

                    if let startedAtMs = task.startedAtMs {
                        elapsedLabel(startedAtMs: startedAtMs)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()

            if isHovered && canStop {
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.danger)
                        .frame(width: 24, height: 24)
                        .background(palette.danger.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(isStopping)
                .orbitPointingHandCursor(!isStopping)
                .padding(.trailing, 4)
                .help(OrbitL10n.tr("Stop Tasks"))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHovered ? palette.subtleFill.opacity(0.7) : Color.clear)
        )
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private func elapsedLabel(startedAtMs: Int64) -> some View {
        OrbitMacSecondClockView(isActive: true) { nowMs in
            let elapsed = max(0, nowMs - startedAtMs)
            if elapsed >= 1_000 {
                Text(OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: elapsed))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
            }
        }
    }
}
