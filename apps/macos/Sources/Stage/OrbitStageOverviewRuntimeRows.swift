import AppKit
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Reusable Native macOS Overview Primitives

struct OrbitOverviewIconButton: View {
    let symbol: String
    let tooltip: String
    var tint: Color? = nil
    var isDisabled: Bool = false
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHovered ? palette.fgPrimary : (tint ?? palette.fgSecondary))
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? palette.subtleFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

struct OrbitOverviewQuickBarRow<Trailing: View>: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                    .frame(width: 16, height: 16)

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                trailing()
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var rowBackground: Color {
        if isSelected {
            return palette.activeRowFill
        }
        if isHovered {
            return palette.subtleFill
        }
        return Color.clear
    }
}

struct OrbitOverviewCountBadge: View {
    let count: Int

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        Text("\(count)")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(palette.fgSecondary)
            .padding(.horizontal, 6)
            .frame(height: 17)
            .background(palette.subtleFill, in: Capsule())
    }
}

struct OrbitOverviewDiffStat: View {
    let additions: Int
    let deletions: Int
    let palette: OrbitPalette

    var body: some View {
        HStack(spacing: 4) {
            if additions > 0 {
                Text("+\(additions)")
                    .foregroundStyle(palette.added)
            }
            if deletions > 0 {
                Text("-\(deletions)")
                    .foregroundStyle(palette.removed)
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .monospacedDigit()
    }
}

enum OrbitOverviewSectionRunningTone {
    case spinner
    case emerald
    case timer
}

struct OrbitOverviewSection<HeaderAction: View, Content: View>: View {
    let title: String
    let count: Int
    let isCollapsed: Bool
    var isRunning: Bool = false
    var hasAlert: Bool = false
    var runningTone: OrbitOverviewSectionRunningTone = .spinner
    let onToggle: () -> Void
    var headerActionAlwaysVisible: Bool = false
    var hasHoverRevealedAction: Bool = false
    @ViewBuilder var headerAction: () -> HeaderAction
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeaderHovered: Bool = false

    init(
        title: String,
        count: Int,
        isCollapsed: Bool,
        isRunning: Bool = false,
        hasAlert: Bool = false,
        runningTone: OrbitOverviewSectionRunningTone = .spinner,
        onToggle: @escaping () -> Void,
        headerActionAlwaysVisible: Bool = false,
        hasHoverRevealedAction: Bool = false,
        @ViewBuilder headerAction: @escaping () -> HeaderAction = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.count = count
        self.isCollapsed = isCollapsed
        self.isRunning = isRunning
        self.hasAlert = hasAlert
        self.runningTone = runningTone
        self.onToggle = onToggle
        self.headerActionAlwaysVisible = headerActionAlwaysVisible
        self.hasHoverRevealedAction = hasHoverRevealedAction
        self.headerAction = headerAction
        self.content = content
    }

    var body: some View {
        let showHoverAction = !headerActionAlwaysVisible && hasHoverRevealedAction && isHeaderHovered
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button(action: onToggle) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isCollapsed)
                            .frame(width: 12, height: 12)

                        Text(title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)

                        if isCollapsed && (hasAlert || isRunning) {
                            collapsedStatusIndicator
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if headerActionAlwaysVisible || showHoverAction {
                    headerAction()
                }

                if !showHoverAction {
                    Text("\(count)")
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .padding(.trailing, 2)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 24)
            .background(
                isHeaderHovered ? palette.subtleFill.opacity(0.6) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .onHover { isHeaderHovered = $0 }

            OrbitMacCollapsibleRegion(isExpanded: !isCollapsed) {
                content()
                    .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private var collapsedStatusIndicator: some View {
        if hasAlert {
            Circle()
                .fill(palette.warning)
                .frame(width: 6, height: 6)
        } else {
            switch runningTone {
            case .emerald:
                Circle()
                    .fill(palette.direct)
                    .frame(width: 6, height: 6)
            case .timer:
                Image(systemName: "alarm")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
            case .spinner:
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.65)
                    .frame(width: 11, height: 11)
            }
        }
    }
}

struct OrbitOverviewExpandFooter: View {
    let hiddenCount: Int
    let isExpanded: Bool
    let onToggle: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onToggle) {
            HStack {
                Text(
                    isExpanded
                        ? OrbitL10n.tr("Show less")
                        : OrbitL10n.fmt("Show %d more", hiddenCount)
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                isHovered ? palette.subtleFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Tier 1 Rows (Subagents, Goals, Timers, Background Tasks)

struct OrbitOverviewSubagentRow: View {
    let item: OrbitOverviewSubagentItem
    let avatarAsset: OrbitSubagentAvatarAsset?
    let isSelected: Bool
    let palette: OrbitPalette
    let onSelect: () -> Void
    var onOpenLog: (() -> Void)? = nil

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

    private var indentLevel: Int {
        min(max(0, item.depth - 1), 5)
    }

    private var lineageTooltip: String {
        if item.lineage.count > 1 {
            return item.lineage.map(\.title).joined(separator: " → ")
        }
        return item.role.isEmpty ? item.title : "\(item.title) — \(item.role)"
    }

    var body: some View {
        HStack(spacing: 0) {
            if indentLevel > 0 {
                HStack(spacing: 0) {
                    Spacer(minLength: CGFloat(indentLevel - 1) * 12 + 5)
                    Rectangle()
                        .fill(palette.hairline)
                        .frame(width: 1)
                        .padding(.vertical, 3)
                    Spacer(minLength: 6)
                }
                .frame(width: CGFloat(indentLevel) * 12)
            }

            Button(action: onSelect) {
                HStack(alignment: .center, spacing: 8) {
                    let avatarSize: CGFloat = indentLevel > 0 ? 20 : 24
                    OrbitSubagentAvatarView(
                        seed: item.avatarSeed,
                        size: avatarSize,
                        assetOverride: avatarAsset,
                        status: item.avatarStatus,
                        showStatusBadge: !item.isActive
                    )

                    VStack(alignment: .leading, spacing: 2) {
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
                            if let hostName = item.hostName, !hostName.isEmpty {
                                Text("· \(hostName)")
                                    .lineLimit(1)
                            }
                            Text("· \(statusLabel)")
                                .foregroundStyle(statusTextColor)
                                .lineLimit(1)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(rowFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isClickable)
        }
        .overlay(alignment: .trailing) {
            if isHovered, let onOpenLog {
                OrbitOverviewIconButton(
                    symbol: "doc.plaintext",
                    tooltip: OrbitL10n.tr("Open Log"),
                    action: onOpenLog
                )
                .padding(2)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.trailing, 4)
            }
        }
        .onHover { isHovered = $0 }
        .help(lineageTooltip)
    }

    private var statusLabel: String {
        switch item.status {
        case .running: return OrbitL10n.tr("Running")
        case .awaitingPermission: return OrbitL10n.tr("Approval Required")
        case .failed: return OrbitL10n.tr("Failed")
        case .denied: return OrbitL10n.tr("Denied")
        case .completed, .idle: return OrbitL10n.tr("Done")
        }
    }

    private var statusTextColor: Color {
        switch item.status {
        case .awaitingPermission: return palette.warning
        case .failed, .denied: return palette.danger
        default: return palette.fgSecondary
        }
    }

    private var rowFill: Color {
        if isSelected { return palette.activeRowFill }
        if isHovered && isClickable { return palette.subtleFill }
        return Color.clear
    }
}

struct OrbitOverviewGoalRow: View {
    let goal: FfiGoalRunRecord
    let palette: OrbitPalette
    let onEdit: () -> Void
    let onControl: (FfiGoalControlAction) -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let isPaused = goal.status == .paused
        let isVerifying = goal.status == .verifying
        let isLive = goal.status == .running || isVerifying
        let passedCount = goal.criteria.filter(\.passed).count
        let totalCount = goal.criteria.count
        let pauseReason = goal.pauseReason?.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(isVerifying ? palette.accentSky : (isPaused ? palette.warning : palette.direct))
                    .frame(width: 7, height: 7)
                    .padding(.top, 5)

                VStack(alignment: .leading, spacing: 2) {
                    Text(goal.objective)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)

                    HStack(spacing: 5) {
                        Image(systemName: "target")
                            .font(.system(size: 10))
                        Text(
                            isVerifying
                                ? OrbitL10n.tr("Verifying")
                                : (isPaused ? OrbitL10n.tr("Paused") : OrbitL10n.tr("Running"))
                        )
                        if totalCount > 0 {
                            Text("· \(passedCount)/\(totalCount)")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                        }
                        if goal.maxIterations > 0 {
                            Text("· \(goal.currentIteration)/\(goal.maxIterations)")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                        }
                        if isLive {
                            if OrbitMacAppVisibilityState.shared.isVisible {
                                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                                    let elapsedSecs = OrbitMacStageOverviewLogic.computeGoalElapsedSeconds(goal: goal, nowMs: nowMs)
                                    if elapsedSecs > 0 {
                                        Text("· \(OrbitMacStageOverviewLogic.formatGoalDuration(seconds: elapsedSecs))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                    }
                                }
                            } else {
                                let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                                let elapsedSecs = OrbitMacStageOverviewLogic.computeGoalElapsedSeconds(goal: goal, nowMs: nowMs)
                                if elapsedSecs > 0 {
                                    Text("· \(OrbitMacStageOverviewLogic.formatGoalDuration(seconds: elapsedSecs))")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                }
                            }
                        } else if goal.activeDurationSecs > 0 {
                            Text("· \(OrbitMacStageOverviewLogic.formatGoalDuration(seconds: goal.activeDurationSecs))")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                }

                Spacer(minLength: 4)
            }

            if isPaused, let pauseReason, !pauseReason.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.warning)
                        .padding(.top, 1.5)
                    Text(pauseReason)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgPrimary.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(3)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.5)
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            isHovered ? palette.subtleFill : Color.clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(alignment: .topTrailing) {
            if isHovered {
                HStack(spacing: 2) {
                    OrbitOverviewIconButton(
                        symbol: "pencil",
                        tooltip: OrbitL10n.tr("Edit Goal"),
                        action: onEdit
                    )
                    if let verifyCmd = goal.verifyCommand, !verifyCmd.isEmpty {
                        OrbitOverviewIconButton(
                            symbol: "checkmark.circle",
                            tooltip: "\(OrbitL10n.tr("Verify")): \(verifyCmd)"
                        ) {
                            onControl(.verifyNow)
                        }
                    }
                    OrbitOverviewIconButton(
                        symbol: isPaused ? "play.fill" : "pause.fill",
                        tooltip: isPaused ? OrbitL10n.tr("Resume") : OrbitL10n.tr("Pause")
                    ) {
                        onControl(isPaused ? .resume : .pause)
                    }
                    OrbitOverviewIconButton(
                        symbol: "stop.fill",
                        tooltip: OrbitL10n.tr("Stop"),
                        tint: palette.danger
                    ) {
                        onControl(.cancel)
                    }
                }
                .padding(3)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.top, 3)
                .padding(.trailing, 4)
            }
        }
        .onHover { isHovered = $0 }
    }
}

struct OrbitOverviewTimerRow: View {
    let timer: FfiConditionalTimerRecord
    let palette: OrbitPalette
    let onFireNow: () -> Void
    let onCancel: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "alarm")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 14, height: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if OrbitMacAppVisibilityState.shared.isVisible {
                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                            let countdown = OrbitMacStageOverviewLogic.formatTimerCountdown(fireAtMs: timer.fireAtMs, nowMs: nowMs)
                            Text(countdown)
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgPrimary)
                        }
                    } else {
                        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                        let countdown = OrbitMacStageOverviewLogic.formatTimerCountdown(fireAtMs: timer.fireAtMs, nowMs: nowMs)
                        Text(countdown)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgPrimary)
                    }
                    if !timer.conditionLabel.isEmpty {
                        Text(timer.conditionLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                    }
                }

                if !timer.prompt.isEmpty {
                    Text(timer.prompt)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            isHovered ? palette.subtleFill : Color.clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(alignment: .trailing) {
            if isHovered {
                HStack(spacing: 2) {
                    OrbitOverviewIconButton(
                        symbol: "play.fill",
                        tooltip: OrbitL10n.tr("Fire Now"),
                        action: onFireNow
                    )
                    OrbitOverviewIconButton(
                        symbol: "xmark",
                        tooltip: OrbitL10n.tr("Cancel Timer"),
                        tint: palette.danger,
                        action: onCancel
                    )
                }
                .padding(3)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.trailing, 4)
            }
        }
        .onHover { isHovered = $0 }
    }
}

struct OrbitOverviewBackgroundTaskRow: View {
    let task: FfiSessionBackgroundTask
    let isExpanded: Bool
    let palette: OrbitPalette
    let onToggleExpand: () -> Void
    let onOpenLog: (String) -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let isRunning = task.status == .running
        let isTimerTask = OrbitMacStageOverviewLogic.isTimerBackgroundTask(task)
        let cleanedPreview = OrbitMacStageOverviewLogic.cleanBackgroundOutputPreview(task.outputPreview)
        let logPath = task.logPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasLogPath = logPath.map { !$0.isEmpty } ?? false
        let hasDetails = (task.command?.isEmpty == false) || cleanedPreview != nil || hasLogPath

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Button {
                    if hasDetails { onToggleExpand() }
                } label: {
                    HStack(spacing: 7) {
                        if isTimerTask {
                            Image(systemName: "timer")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isRunning ? palette.accentSky : palette.fgSecondary)
                                .frame(width: 14, height: 14)
                        } else if isRunning {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.7)
                                .frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "terminal")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgSecondary)
                                .frame(width: 14, height: 14)
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(task.title.isEmpty ? task.subtitle : task.title)
                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            if isTimerTask && !task.subtitle.isEmpty && task.subtitle != task.title {
                                Text(task.subtitle)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        if isRunning, let startedAtMs = task.startedAtMs {
                            if OrbitMacAppVisibilityState.shared.isVisible {
                                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                                    let elapsed = max(0, nowMs - startedAtMs)
                                    if elapsed >= 1_000 {
                                        Text(OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: elapsed))
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.fgSecondary)
                                    }
                                }
                            } else {
                                let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                                let elapsed = max(0, nowMs - startedAtMs)
                                if elapsed >= 1_000 {
                                    Text(OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: elapsed))
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgSecondary)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, isTimerTask && !task.subtitle.isEmpty && task.subtitle != task.title ? 4 : 0)
                    .frame(minHeight: 27)
                    .background(
                        isHovered && hasDetails ? palette.subtleFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let logPath, !logPath.isEmpty, isHovered || isExpanded {
                    OrbitOverviewIconButton(
                        symbol: "doc.plaintext",
                        tooltip: OrbitL10n.tr("Open Log")
                    ) {
                        onOpenLog(logPath)
                    }
                }
            }
            .onHover { isHovered = $0 }

            if isExpanded && hasDetails {
                VStack(alignment: .leading, spacing: 5) {
                    if let command = task.command, !command.isEmpty {
                        Text(command)
                            .font(
                                isTimerTask
                                    ? .system(size: 11)
                                    : .system(size: 11, design: .monospaced)
                            )
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(3)
                    }
                    if let preview = cleanedPreview {
                        Text(preview)
                            .font(
                                isTimerTask
                                    ? .system(size: 11)
                                    : .system(size: 11, design: .monospaced)
                            )
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(6)
                    }
                    if let logPath, !logPath.isEmpty {
                        HStack {
                            Spacer()
                            Button {
                                onOpenLog(logPath)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "doc.plaintext")
                                        .font(.system(size: 10))
                                    Text(OrbitL10n.tr("Open Log"))
                                        .font(.system(size: 11, weight: .medium))
                                }
                            }
                            .buttonStyle(.link)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill.opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 6)
            }
        }
    }
}
