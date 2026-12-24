import AppKit
import Foundation
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Pure Live Work Projection Logic (Subagents + Background Tasks Above Composer)

public enum OrbitComposerLiveWorkPrimaryAction: Equatable, Sendable {
    case openSubagent(OrbitOverviewSubagentItem)
    case openTaskLog(path: String, hostId: String)
    case openOverview(OrbitOverviewSectionID)
    case toggleExpand
}

public struct OrbitComposerLiveSubagentRowModel: Identifiable, Equatable, Sendable {
    public var id: String { item.id }
    public let item: OrbitOverviewSubagentItem
    public let avatarAsset: OrbitSubagentAvatarAsset?
    public let activityText: String?
    public let startedAtMs: Int64?

    public init(
        item: OrbitOverviewSubagentItem,
        avatarAsset: OrbitSubagentAvatarAsset?,
        activityText: String?,
        startedAtMs: Int64?
    ) {
        self.item = item
        self.avatarAsset = avatarAsset
        self.activityText = activityText
        self.startedAtMs = startedAtMs
    }
}

public struct OrbitComposerLiveTaskRowModel: Identifiable, Equatable, Sendable {
    public var id: String { task.id }
    public let task: FfiSessionBackgroundTask
    public let displayTitle: String
    public let activityText: String?
    public let startedAtMs: Int64?

    public init(
        task: FfiSessionBackgroundTask,
        displayTitle: String,
        activityText: String?,
        startedAtMs: Int64?
    ) {
        self.task = task
        self.displayTitle = displayTitle
        self.activityText = activityText
        self.startedAtMs = startedAtMs
    }
}

public struct OrbitComposerLiveWorkModel: Equatable, Sendable {
    public let subagents: [OrbitComposerLiveSubagentRowModel]
    public let tasks: [OrbitComposerLiveTaskRowModel]
    public let awaitingCount: Int
    public let runningSubagentCount: Int
    public let runningTaskCount: Int
    public let headline: String
    public let detailHint: String?
    public let detailIsMonospaced: Bool
    public let earliestStartedAtMs: Int64?
    public let primaryAction: OrbitComposerLiveWorkPrimaryAction

    public var hasApprovalAlert: Bool { awaitingCount > 0 }
    public var totalActiveCount: Int { subagents.count + tasks.count }
    public var isSingleSubagent: Bool { subagents.count == 1 && tasks.isEmpty }
    public var isSingleTask: Bool { tasks.count == 1 && subagents.isEmpty }
}

public enum OrbitComposerLiveWorkLogic {
    /// Extracts the latest meaningful single line from background task `outputPreview`
    /// (stripping ANSI escape sequences and blank trailing lines).
    public static func latestOutputPreviewLine(_ raw: String?, maxLength: Int = 72) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let stripped = stripAnsiCodes(raw)
        for line in stripped.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return clipped(trimmed, maxLength: maxLength)
            }
        }
        return nil
    }

    /// Resolves live, actionable background work for the Composer bar:
    /// - Subagents in `.awaitingPermission` (sorted first) or `.running`
    /// - Running non-timer background tasks (shell / async processes; quiet armed timers stay in Overview)
    /// Returns `nil` when nothing is actively running or awaiting approval so the bar collapses to 0pt.
    public static func resolve(
        hostId: String,
        allSubagents: [OrbitOverviewSubagentItem],
        hostDetailsById: [String: FfiHostDetail],
        backgroundTasks: [FfiSessionBackgroundTask],
        supportsStageOverview: Bool = true
    ) -> OrbitComposerLiveWorkModel? {
        let awaiting = allSubagents.filter { $0.status == .awaitingPermission }
        let running = allSubagents.filter { $0.status == .running }
        let orderedSubagents = awaiting + running
        let activeTasks = backgroundTasks.filter {
            $0.status == .running && !OrbitMacStageOverviewLogic.isTimerBackgroundTask($0)
        }

        guard !orderedSubagents.isEmpty || !activeTasks.isEmpty else {
            return nil
        }

        // Preserve exact avatar parity with Stage Overview & Step Rows by assigning against the full roster.
        let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(allSubagents)

        let subagentRows: [OrbitComposerLiveSubagentRowModel] = orderedSubagents.map { item in
            let childCard = liveChildCard(for: item, hostDetailsById: hostDetailsById)
            let activity = resolveSubagentActivityText(item: item, childCard: childCard)
            let startedMs: Int64? = {
                if let fgStart = childCard?.foregroundStartedAtMs, fgStart >= 1_000_000_000_000 {
                    return fgStart
                }
                return item.updatedAtMs >= 1_000_000_000_000 ? item.updatedAtMs : nil
            }()
            return OrbitComposerLiveSubagentRowModel(
                item: item,
                avatarAsset: avatarsById[item.id],
                activityText: activity,
                startedAtMs: startedMs
            )
        }

        let taskRows: [OrbitComposerLiveTaskRowModel] = activeTasks.map { task in
            let title = resolveTaskTitle(task)
            let activity = resolveTaskActivityText(task, title: title)
            return OrbitComposerLiveTaskRowModel(
                task: task,
                displayTitle: title,
                activityText: activity,
                startedAtMs: task.startedAtMs.flatMap { $0 > 0 ? $0 : nil }
            )
        }

        let canDirectOpenSubagent: (OrbitOverviewSubagentItem) -> Bool = { item in
            (item.childAgentId?.isEmpty == false) || (item.providerSubagentId?.isEmpty == false)
        }

        let primaryAction: OrbitComposerLiveWorkPrimaryAction = {
            if let soleAwaiting = awaiting.first, awaiting.count == 1, canDirectOpenSubagent(soleAwaiting) {
                return .openSubagent(soleAwaiting)
            }
            if !awaiting.isEmpty {
                return supportsStageOverview ? .openOverview(.subagents) : .toggleExpand
            }
            if subagentRows.count == 1 && taskRows.isEmpty, canDirectOpenSubagent(subagentRows[0].item) {
                return .openSubagent(subagentRows[0].item)
            }
            if taskRows.count == 1 && subagentRows.isEmpty,
               let logPath = taskRows[0].task.logPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !logPath.isEmpty {
                return .openTaskLog(path: logPath, hostId: hostId)
            }
            if !subagentRows.isEmpty {
                return supportsStageOverview ? .openOverview(.subagents) : .toggleExpand
            }
            return supportsStageOverview ? .openOverview(.tasks) : .toggleExpand
        }()

        let headline: String
        let detailHint: String?
        let detailIsMonospaced: Bool

        if !awaiting.isEmpty {
            headline = awaiting.count == 1
                ? OrbitL10n.tr("1 subagent needs approval")
                : OrbitL10n.fmt("%d subagents need approval", awaiting.count)
            detailHint = clipped(awaiting[0].title, maxLength: 60)
            detailIsMonospaced = false
        } else if subagentRows.count == 1 && taskRows.isEmpty {
            headline = clipped(subagentRows[0].item.title, maxLength: 42) ?? subagentRows[0].item.title
            detailHint = subagentRows[0].activityText ?? OrbitL10n.tr("Running")
            detailIsMonospaced = false
        } else if taskRows.count == 1 && subagentRows.isEmpty {
            headline = clipped(taskRows[0].displayTitle, maxLength: 42) ?? taskRows[0].displayTitle
            detailHint = taskRows[0].activityText
            detailIsMonospaced = true
        } else {
            var parts: [String] = []
            if !running.isEmpty {
                parts.append(
                    running.count == 1
                        ? OrbitL10n.tr("1 subagent working")
                        : OrbitL10n.fmt("%d subagents working", running.count)
                )
            }
            if !taskRows.isEmpty {
                parts.append(
                    taskRows.count == 1
                        ? OrbitL10n.tr("1 background task running")
                        : OrbitL10n.fmt("%d background tasks running", taskRows.count)
                )
            }
            headline = parts.joined(separator: " · ")
            if let firstSub = subagentRows.first {
                if let act = firstSub.activityText, !act.isEmpty {
                    detailHint = clipped("\(firstSub.item.title) — \(act)", maxLength: 64)
                } else {
                    detailHint = clipped(firstSub.item.title, maxLength: 64)
                }
                detailIsMonospaced = false
            } else if let firstTask = taskRows.first {
                detailHint = firstTask.activityText ?? clipped(firstTask.displayTitle, maxLength: 64)
                detailIsMonospaced = true
            } else {
                detailHint = nil
                detailIsMonospaced = false
            }
        }

        let earliestStartedAtMs: Int64? = {
            let candidates = subagentRows.compactMap(\.startedAtMs) + taskRows.compactMap(\.startedAtMs)
            return candidates.filter { $0 > 0 }.min()
        }()

        return OrbitComposerLiveWorkModel(
            subagents: subagentRows,
            tasks: taskRows,
            awaitingCount: awaiting.count,
            runningSubagentCount: running.count,
            runningTaskCount: taskRows.count,
            headline: headline,
            detailHint: detailHint,
            detailIsMonospaced: detailIsMonospaced,
            earliestStartedAtMs: earliestStartedAtMs,
            primaryAction: primaryAction
        )
    }

    private static func liveChildCard(
        for item: OrbitOverviewSubagentItem,
        hostDetailsById: [String: FfiHostDetail]
    ) -> FfiAgentCard? {
        guard let childId = item.childAgentId, !childId.isEmpty else { return nil }
        return hostDetailsById[item.hostId]?.agents.first(where: { $0.agentId == childId })
    }

    private static func resolveSubagentActivityText(
        item: OrbitOverviewSubagentItem,
        childCard: FfiAgentCard?
    ) -> String? {
        if item.status == .awaitingPermission {
            return OrbitL10n.tr("Approval Required")
        }
        if childCard?.foregroundPhase == .compacting {
            return OrbitL10n.tr("Compacting context…")
        }
        if let summary = childCard?.taskSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty,
           summary.caseInsensitiveCompare(item.title) != .orderedSame {
            return clipped(summary, maxLength: 64)
        }
        let cleanRole = item.role.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanRole.isEmpty, cleanRole.caseInsensitiveCompare(item.title) != .orderedSame {
            return clipped(cleanRole, maxLength: 64)
        }
        if let waiting = childCard?.waitingOn {
            if waiting.subagents > 0 {
                return waiting.subagents == 1
                    ? OrbitL10n.tr("1 subagent working")
                    : OrbitL10n.fmt("%d subagents working", Int(waiting.subagents))
            }
            if waiting.backgroundTasks > 0 {
                return waiting.backgroundTasks == 1
                    ? OrbitL10n.tr("1 background task running")
                    : OrbitL10n.fmt("%d background tasks running", Int(waiting.backgroundTasks))
            }
        }
        return nil
    }

    private static func resolveTaskTitle(_ task: FfiSessionBackgroundTask) -> String {
        let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let cmd = task.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cmd.isEmpty { return cmd }
        let sub = task.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sub.isEmpty { return sub }
        return task.id
    }

    private static func resolveTaskActivityText(
        _ task: FfiSessionBackgroundTask,
        title: String
    ) -> String? {
        if let liveLine = latestOutputPreviewLine(task.outputPreview, maxLength: 68) {
            return liveLine
        }
        let sub = task.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sub.isEmpty, sub.caseInsensitiveCompare(title) != .orderedSame {
            return clipped(sub, maxLength: 68)
        }
        if let cmd = task.command?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cmd.isEmpty,
           cmd.caseInsensitiveCompare(title) != .orderedSame {
            return clipped(cmd, maxLength: 68)
        }
        return nil
    }

    private static func clipped(_ raw: String, maxLength: Int) -> String? {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))) + "…"
    }

    private static func stripAnsiCodes(_ input: String) -> String {
        guard input.contains("\u{1B}") else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            if input[i] == "\u{1B}" {
                let next = input.index(after: i)
                if next < input.endIndex && input[next] == "[" {
                    var j = input.index(after: next)
                    while j < input.endIndex {
                        let scalar = input[j].unicodeScalars.first?.value ?? 0
                        j = input.index(after: j)
                        if scalar >= 0x40 && scalar <= 0x7E {
                            break
                        }
                    }
                    i = j
                    continue
                }
            }
            out.append(input[i])
            i = input.index(after: i)
        }
        return out
    }
}

// MARK: - Native macOS Docked Live Work Strip Above Composer (Always Visible While Active)

public struct OrbitMacComposerLiveWorkBarView: View {
    public static let compactHeaderHeight: CGFloat = 32
    public static let expandedRowHeight: CGFloat = 29

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var stageStore: OrbitStageStore
    public let hostId: String
    public let agentId: String
    public var bottomSpacing: CGFloat
    public var supportsStageOverview: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool
    @State private var isHeaderHovered: Bool = false
    @State private var isActionHovered: Bool = false
    @State private var isStoppingTasks: Bool = false

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        stageStore: OrbitStageStore,
        hostId: String,
        agentId: String,
        bottomSpacing: CGFloat = 0,
        supportsStageOverview: Bool = true,
        initialExpanded: Bool = false
    ) {
        self.store = store
        self.preferences = preferences
        self.stageStore = stageStore
        self.hostId = hostId
        self.agentId = agentId
        self.bottomSpacing = bottomSpacing
        self.supportsStageOverview = supportsStageOverview
        _isExpanded = State(initialValue: initialExpanded)
    }

    private var scopeKey: String {
        "\(hostId)::\(agentId)"
    }

    public var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        // Observe ONLY granular aux/insights + fleet structural version (NEVER `stageStore.turns`
        // or `stageStore.revision`) so 30Hz streaming prose tokens fire ZERO re-evaluations.
        let insights = stageStore.insights
        let rawBackgroundTasks = insights?.backgroundTasks ?? []
        let insightsSubagents = insights?.subagents ?? []
        let activeAgent = stageStore.agentCard
        let isForegroundRunning = activeAgent?.isForegroundRunning ?? false
        let hasPendingDecisions = !stageStore.pendingPermissions.isEmpty
            || !stageStore.pendingQuestions.isEmpty
            || stageStore.pendingPlanApproval != nil

        let allSubagents = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: hostId,
            parentAgentId: agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: store.fleet.hostsById,
            insightsSubagents: insightsSubagents,
            archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
            backgroundTasks: rawBackgroundTasks,
            fleetSnapshotToken: store.fleet.snapshotToken
        )

        let effectiveSupportsOverview = supportsStageOverview
            && store.activeScope?.hostId == hostId
            && store.activeScope?.agentId == agentId

        let model = OrbitComposerLiveWorkLogic.resolve(
            hostId: hostId,
            allSubagents: allSubagents,
            hostDetailsById: store.fleet.hostDetailsById,
            backgroundTasks: rawBackgroundTasks,
            supportsStageOverview: effectiveSupportsOverview
        )

        Group {
            if let model {
                let effectiveExpanded = isExpanded && !hasPendingDecisions
                let canStopTasks = !isForegroundRunning && !model.tasks.isEmpty

                VStack(alignment: .leading, spacing: 0) {
                    headerRow(
                        model: model,
                        isOpen: effectiveExpanded,
                        hasPendingDecisions: hasPendingDecisions,
                        supportsOverview: effectiveSupportsOverview,
                        palette: palette
                    )

                    OrbitMacCollapsibleRegion(
                        isExpanded: effectiveExpanded,
                        anchor: .bottom,
                        resetIdentity: scopeKey,
                        showTopHairline: true
                    ) {
                        expandedBody(
                            model: model,
                            canStopTasks: canStopTasks,
                            supportsOverview: effectiveSupportsOverview,
                            palette: palette
                        )
                    }
                }
                .opacity(hasPendingDecisions ? 0.72 : 1.0)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .orbitLiquidGlassSurface(cornerRadius: 16)
                .overlay {
                    if model.hasApprovalAlert {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(palette.warning.opacity(0.45), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.bottom, bottomSpacing)
                .environment(\.orbitPalette, palette)
            }
        }
        .onChange(of: scopeKey) { _, _ in
            if isExpanded { isExpanded = false }
            if isHeaderHovered { isHeaderHovered = false }
            if isActionHovered { isActionHovered = false }
        }
    }

    private func headerRow(
        model: OrbitComposerLiveWorkModel,
        isOpen: Bool,
        hasPendingDecisions: Bool,
        supportsOverview: Bool,
        palette: OrbitPalette
    ) -> some View {
        let isAlert = model.hasApprovalAlert

        return HStack(spacing: 0) {
            Button {
                guard !hasPendingDecisions else { return }
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHeaderHovered || isOpen ? palette.fgSecondary : palette.fgMuted)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isOpen)
                        .frame(width: 11, alignment: .center)

                    leadingGlyph(model: model, palette: palette)

                    Text(model.headline)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isAlert ? palette.warning : palette.fgPrimary)
                        .lineLimit(1)
                        .layoutPriority(1)

                    if !isOpen, let detail = model.detailHint, !detail.isEmpty {
                        Text("·")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgFaint)

                        Text(detail)
                            .font(
                                model.detailIsMonospaced
                                    ? .system(size: 11.5, design: .monospaced)
                                    : .system(size: 12)
                            )
                            .foregroundStyle(isAlert ? palette.warning.opacity(0.88) : palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)

                    if let startedAtMs = model.earliestStartedAtMs, !isAlert {
                        OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
                    }
                }
                .padding(.leading, 11)
                .padding(.trailing, 8)
                .frame(maxWidth: .infinity, minHeight: Self.compactHeaderHeight, maxHeight: Self.compactHeaderHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(hasPendingDecisions)
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
                if isHeaderHovered != hovering { isHeaderHovered = hovering }
            }

            Rectangle()
                .fill(palette.hairline.opacity(palette.isDark ? 0.85 : 0.8))
                .frame(width: 0.5, height: 14)

            Button {
                performAction(
                    model.primaryAction,
                    hasPendingDecisions: hasPendingDecisions,
                    supportsOverview: supportsOverview
                )
            } label: {
                HStack(spacing: 3) {
                    Text(primaryActionLabel(for: model, isOpen: isOpen))
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: model.primaryAction == .toggleExpand ? (isOpen ? "chevron.up" : "chevron.down") : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(
                    isAlert
                        ? palette.warning
                        : (isActionHovered ? palette.fgPrimary : palette.fgMuted)
                )
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    isActionHovered
                        ? (isAlert ? palette.warning.opacity(0.14) : palette.subtleFill)
                        : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .fixedSize()
            .padding(.horizontal, 5)
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
                if isActionHovered != hovering { isActionHovered = hovering }
            }
        }
        .frame(height: Self.compactHeaderHeight)
        .background(
            isHeaderHovered && !isOpen && !hasPendingDecisions
                ? palette.subtleFill.opacity(0.45)
                : Color.clear
        )
    }

    @ViewBuilder
    private func leadingGlyph(model: OrbitComposerLiveWorkModel, palette: OrbitPalette) -> some View {
        if model.hasApprovalAlert {
            OrbitLucideIcon(.shieldAlert, size: 13)
                .foregroundStyle(palette.warning)
        } else if !model.subagents.isEmpty {
            let previewSubagents = Array(model.subagents.prefix(3))
            HStack(spacing: -5) {
                ForEach(previewSubagents) { row in
                    OrbitSubagentAvatarView(
                        seed: row.item.avatarSeed,
                        size: 18,
                        assetOverride: row.avatarAsset,
                        status: row.item.avatarStatus,
                        showStatusBadge: false
                    )
                }
            }
            .fixedSize()
        } else {
            OrbitMacActivitySpinner(.inline)
        }
    }

    private func primaryActionLabel(for model: OrbitComposerLiveWorkModel, isOpen: Bool) -> String {
        switch model.primaryAction {
        case .openSubagent:
            return model.hasApprovalAlert
                ? OrbitL10n.tr("overview.review", defaultValue: "Review")
                : OrbitL10n.tr("Open")
        case .openTaskLog:
            return OrbitL10n.tr("Log")
        case .openOverview:
            return OrbitL10n.tr("Overview")
        case .toggleExpand:
            return isOpen ? OrbitL10n.tr("Hide") : OrbitL10n.tr("Details")
        }
    }

    private func expandedBody(
        model: OrbitComposerLiveWorkModel,
        canStopTasks: Bool,
        supportsOverview: Bool,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            OrbitMacBoundedScrollBox(maxHeight: 168) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.subagents) { row in
                        OrbitComposerLiveSubagentRowView(
                            row: row,
                            palette: palette,
                            onSelect: { openSubagent(row.item, supportsOverview: supportsOverview) },
                            onOpenLog: row.item.logPath.map { logPath in
                                { openLog(path: logPath, targetHostId: row.item.hostId) }
                            }
                        )
                    }

                    ForEach(model.tasks) { row in
                        OrbitComposerLiveTaskRowView(
                            row: row,
                            palette: palette,
                            onSelect: {
                                if let logPath = row.task.logPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   !logPath.isEmpty {
                                    openLog(path: logPath, targetHostId: hostId)
                                } else if supportsOverview {
                                    openOverview(section: .tasks)
                                }
                            }
                        )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }

            if canStopTasks {
                Rectangle()
                    .fill(palette.hairline.opacity(0.65))
                    .frame(height: 0.5)

                HStack {
                    Spacer(minLength: 0)
                    Button {
                        stopBackgroundTasks()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8))
                            Text(OrbitL10n.tr("Stop Tasks"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(palette.danger)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(palette.danger.opacity(0.11), in: Capsule())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .disabled(isStoppingTasks)
                    .opacity(isStoppingTasks ? 0.5 : 1.0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
            }
        }
    }

    private func performAction(
        _ action: OrbitComposerLiveWorkPrimaryAction,
        hasPendingDecisions: Bool,
        supportsOverview: Bool
    ) {
        switch action {
        case let .openSubagent(item):
            openSubagent(item, supportsOverview: supportsOverview)
        case let .openTaskLog(path, targetHostId):
            openLog(path: path, targetHostId: targetHostId)
        case let .openOverview(section):
            if supportsOverview {
                openOverview(section: section)
            } else if !hasPendingDecisions {
                toggleExpansion()
            }
        case .toggleExpand:
            guard !hasPendingDecisions else { return }
            toggleExpansion()
        }
    }

    private func toggleExpansion() {
        if reduceMotion {
            isExpanded.toggle()
        } else {
            withAnimation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion)) {
                isExpanded.toggle()
            }
        }
    }

    private func openSubagent(_ item: OrbitOverviewSubagentItem, supportsOverview: Bool) {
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
        } else if supportsOverview {
            openOverview(section: .subagents)
        } else {
            toggleExpansion()
        }
    }

    private func openLog(path: String, targetHostId: String) {
        let sameHost = targetHostId.isEmpty || targetHostId == hostId
        let resolvedCwd: String? = sameHost
            ? (stageStore.agentCard?.cwd ?? store.resolvedConversationCwd(hostId: hostId, agentId: agentId))
            : nil
        store.openInspectorTab(
            .fileViewer,
            title: OrbitPathLogic.basename(path),
            targetId: path,
            explicitHostId: targetHostId.isEmpty ? (hostId.isEmpty ? nil : hostId) : targetHostId,
            explicitCwd: (resolvedCwd?.isEmpty == false) ? resolvedCwd : nil
        )
    }

    private func openOverview(section: OrbitOverviewSectionID) {
        store.ui.openOverviewSectionRequest = section
        store.toggleOverviewPanel(preferences: preferences, openOverride: true)
    }

    private func stopBackgroundTasks() {
        guard !isStoppingTasks, let core = store.session?.core else { return }
        isStoppingTasks = true
        let targetHost = hostId
        let targetAgent = agentId
        Task { @MainActor in
            defer { isStoppingTasks = false }
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: targetHost, agentId: targetAgent)
            }
        }
    }
}

private struct OrbitComposerLiveSubagentRowView: View {
    let row: OrbitComposerLiveSubagentRowModel
    let palette: OrbitPalette
    let onSelect: () -> Void
    let onOpenLog: (() -> Void)?

    @State private var isHovered: Bool = false

    private var isAwaiting: Bool {
        row.item.status == .awaitingPermission
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onSelect) {
                HStack(spacing: 7) {
                    OrbitSubagentAvatarView(
                        seed: row.item.avatarSeed,
                        size: 20,
                        assetOverride: row.avatarAsset,
                        status: row.item.avatarStatus,
                        showStatusBadge: false
                    )

                    Text(row.item.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isAwaiting ? palette.warning : palette.fgPrimary)
                        .lineLimit(1)
                        .layoutPriority(1)

                    if let activity = row.activityText, !activity.isEmpty {
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)

                        Text(activity)
                            .font(.system(size: 11.5))
                            .foregroundStyle(isAwaiting ? palette.warning.opacity(0.9) : palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if let model = row.item.model, !model.isEmpty {
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)

                        Text(model)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    if isAwaiting {
                        OrbitLucideIcon(.shieldAlert, size: 12)
                            .foregroundStyle(palette.warning)
                    } else if let startedAtMs = row.startedAtMs {
                        OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHovered ? palette.fgSecondary : palette.fgFaint.opacity(0.65))
                }
                .padding(.horizontal, 8)
                .frame(height: OrbitMacComposerLiveWorkBarView.expandedRowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered, let onOpenLog {
                Button(action: onOpenLog) {
                    Image(systemName: "doc.plaintext")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 22, height: 22)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .padding(.trailing, 4)
                .help(OrbitL10n.tr("Open Log"))
            }
        }
        .background(
            isHovered ? palette.subtleFill.opacity(palette.isDark ? 0.85 : 0.95) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
            if isHovered != hovering { isHovered = hovering }
        }
        .help(row.activityText.map { "\(row.item.title) — \($0)" } ?? row.item.title)
    }
}

private struct OrbitComposerLiveTaskRowView: View {
    let row: OrbitComposerLiveTaskRowModel
    let palette: OrbitPalette
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                OrbitMacActivitySpinner(.inline)
                    .frame(width: 18, alignment: .center)

                Text(row.displayTitle)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)

                if let activity = row.activityText, !activity.isEmpty {
                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgFaint)

                    Text(activity)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 6)

                if let startedAtMs = row.startedAtMs {
                    OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHovered ? palette.fgSecondary : palette.fgFaint.opacity(0.65))
            }
            .padding(.horizontal, 8)
            .frame(height: OrbitMacComposerLiveWorkBarView.expandedRowHeight)
            .background(
                isHovered ? palette.subtleFill.opacity(palette.isDark ? 0.85 : 0.95) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling { return }
            if isHovered != hovering { isHovered = hovering }
        }
        .help(row.task.command ?? row.displayTitle)
    }
}
