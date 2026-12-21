import AppKit
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Reusable Native macOS Liquid Glass Overview Primitives

struct OrbitOverviewIconButton: View {
    let symbol: String
    let tooltip: String
    var tint: Color? = nil
    var isCircular: Bool = false
    var isDisabled: Bool = false
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        let size: CGFloat = isCircular ? 24 : 22
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHovered ? OrbitMacGlassVibrancy.primaryLabel : (tint ?? OrbitMacGlassVibrancy.secondaryLabel))
                .frame(width: size, height: size)
                .background {
                    if isCircular {
                        Circle()
                            .fill(isHovered ? OrbitMacGlassVibrancy.hoverFill : Color.clear)
                    } else {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isHovered ? OrbitMacGlassVibrancy.hoverFill : Color.clear)
                    }
                }
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor(!isDisabled)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .help(tooltip)
    }
}

/// Floating native Liquid Glass capsule tray for row-level hover actions (Subagent / Goal / Timer).
struct OrbitOverviewFloatingActionTray<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 1) {
            content()
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 2)
        .orbitLiquidGlassCapsule(interactive: false)
    }
}

struct OrbitOverviewQuickBarRow<Trailing: View>: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(
                        isSelected
                            ? OrbitMacGlassVibrancy.primaryLabel
                            : OrbitMacGlassVibrancy.secondaryLabel
                    )
                    .frame(width: 16, height: 16)

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                    .lineLimit(1)

                Spacer(minLength: 6)

                trailing()
            }
            .padding(.horizontal, 9)
            .frame(height: 29)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacGlassRowButtonStyle(isSelected: isSelected, cornerRadius: 10))
    }
}

struct OrbitOverviewCountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
            .padding(.horizontal, 6.5)
            .frame(height: 18)
            .background(OrbitMacGlassVibrancy.subtlePillFill, in: Capsule())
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
    case info
    case timer
}

enum OrbitOverviewSectionTone {
    case `default`
    case warning
}

enum OrbitOverviewHeaderActionVisibility {
    case hover
    case always
}

/// Canonical collapsible section primitive shared by `OrbitMacStageOverviewPanel` and
/// `OrbitMacPersonalAgentBriefingRail`: aligns 1:1 with Tauri's `StageRailSection`
/// (`[EYEBROW] [count] ... [hover-action ⇄ trailingMeta + status] [trailing chevron]`)
/// while rendering with native macOS Liquid Glass vibrancy, tactile motion, and
/// top-anchored `OrbitMacCollapsibleRegion` disclosure.
struct OrbitOverviewSection<TrailingMeta: View, HeaderAction: View, Content: View>: View {
    let title: String
    let count: Int?
    let isCollapsed: Bool
    var tone: OrbitOverviewSectionTone = .default
    var isRunning: Bool = false
    var hasAlert: Bool = false
    var runningTone: OrbitOverviewSectionRunningTone = .spinner
    var showTopDivider: Bool = false
    let onToggle: () -> Void
    var headerActionVisibility: OrbitOverviewHeaderActionVisibility = .hover
    var hasHoverRevealedAction: Bool = false
    @ViewBuilder var trailingMeta: () -> TrailingMeta
    @ViewBuilder var headerAction: () -> HeaderAction
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeaderHovered: Bool = false

    init(
        title: String,
        count: Int? = nil,
        isCollapsed: Bool,
        tone: OrbitOverviewSectionTone = .default,
        isRunning: Bool = false,
        hasAlert: Bool = false,
        runningTone: OrbitOverviewSectionRunningTone = .spinner,
        showTopDivider: Bool = false,
        onToggle: @escaping () -> Void,
        headerActionVisibility: OrbitOverviewHeaderActionVisibility = .hover,
        hasHoverRevealedAction: Bool = false,
        @ViewBuilder trailingMeta: @escaping () -> TrailingMeta = { EmptyView() },
        @ViewBuilder headerAction: @escaping () -> HeaderAction = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.count = count
        self.isCollapsed = isCollapsed
        self.tone = tone
        self.isRunning = isRunning
        self.hasAlert = hasAlert
        self.runningTone = runningTone
        self.showTopDivider = showTopDivider
        self.onToggle = onToggle
        self.headerActionVisibility = headerActionVisibility
        self.hasHoverRevealedAction = hasHoverRevealedAction
        self.trailingMeta = trailingMeta
        self.headerAction = headerAction
        self.content = content
    }

    var body: some View {
        let hoverReplacesMeta = headerActionVisibility == .hover && hasHoverRevealedAction
        let showCollapsedIndicator = isCollapsed && (hasAlert || isRunning)

        VStack(alignment: .leading, spacing: 0) {
            if showTopDivider {
                OrbitMacGlassSeparator(horizontalInset: 6)
                    .padding(.vertical, 4)
            }

            HStack(spacing: 4) {
                Button(action: onToggle) {
                    HStack(spacing: 6) {
                        Text(title.uppercased())
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.45)
                            .foregroundStyle(titleColor)
                            .lineLimit(1)

                        if let count {
                            Text("\(count)")
                                .font(
                                    .system(
                                        size: 11,
                                        weight: tone == .warning ? .semibold : .regular,
                                        design: .monospaced
                                    )
                                )
                                .monospacedDigit()
                                .foregroundStyle(countColor)
                        }

                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .orbitPointingHandCursor()

                HStack(spacing: 4) {
                    if hoverReplacesMeta {
                        ZStack(alignment: .trailing) {
                            Button(action: onToggle) {
                                HStack(spacing: 5) {
                                    trailingMeta()
                                    if showCollapsedIndicator {
                                        collapsedStatusIndicator
                                    }
                                }
                                .frame(maxHeight: .infinity)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .orbitPointingHandCursor()
                            .opacity(isHeaderHovered ? 0 : 1)
                            .allowsHitTesting(!isHeaderHovered)

                            headerAction()
                                .opacity(isHeaderHovered ? 1 : 0)
                                .allowsHitTesting(isHeaderHovered)
                        }
                        .animation(
                            OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                            value: isHeaderHovered
                        )

                        chevronToggleButton
                    } else {
                        if headerActionVisibility == .always {
                            headerAction()
                        }

                        Button(action: onToggle) {
                            HStack(spacing: 5) {
                                trailingMeta()
                                if showCollapsedIndicator {
                                    collapsedStatusIndicator
                                }
                            }
                            .frame(maxHeight: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .orbitPointingHandCursor()

                        chevronToggleButton
                    }
                }
            }
            .padding(.leading, 9)
            .padding(.trailing, 3)
            .frame(height: 28)
            .background(
                isHeaderHovered ? OrbitMacGlassVibrancy.hoverFill.opacity(0.65) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHeaderHovered)
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                if isHeaderHovered != hovering {
                    isHeaderHovered = hovering
                }
            }

            OrbitMacCollapsibleRegion(isExpanded: !isCollapsed) {
                content()
                    .padding(.top, 3)
            }
        }
    }

    private var chevronToggleButton: some View {
        Button(action: onToggle) {
            chevronGlyph
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .accessibilityIdentifier("orbit.overview.section.chevron")
        .accessibilityLabel(OrbitL10n.fmtKey("overview.toggleSection", defaultValue: "Toggle %@", title))
    }

    private var chevronGlyph: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(
                isHeaderHovered
                    ? OrbitMacGlassVibrancy.primaryLabel
                    : OrbitMacGlassVibrancy.tertiaryLabel
            )
            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
            .animation(
                OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion),
                value: isCollapsed
            )
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
    }

    private var titleColor: Color {
        switch tone {
        case .warning:
            return palette.warning
        case .default:
            return isHeaderHovered ? OrbitMacGlassVibrancy.primaryLabel : OrbitMacGlassVibrancy.secondaryLabel
        }
    }

    private var countColor: Color {
        switch tone {
        case .warning:
            return palette.warning.opacity(0.85)
        case .default:
            return OrbitMacGlassVibrancy.tertiaryLabel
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
            case .info:
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 6, height: 6)
            case .timer:
                Image(systemName: "alarm")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
            case .spinner:
                OrbitMacSidebarSpinner(size: 11)
            }
        }
    }
}

struct OrbitOverviewExpandFooter: View {
    let hiddenCount: Int
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack {
                Text(
                    isExpanded
                        ? OrbitL10n.tr("Show less")
                        : OrbitL10n.fmtKey("overview.showMore", defaultValue: "Show %d more", hiddenCount)
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(height: 25)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacGlassRowButtonStyle(cornerRadius: 8))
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
                        .fill(OrbitMacGlassVibrancy.separator)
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
                            .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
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
                        .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(
                OrbitMacGlassRowButtonStyle(
                    isSelected: isSelected,
                    isEnabled: isClickable,
                    cornerRadius: 9,
                    externalHovered: isHovered
                )
            )
            .disabled(!isClickable)
        }
        .overlay(alignment: .trailing) {
            if isHovered, let onOpenLog {
                OrbitOverviewFloatingActionTray {
                    OrbitOverviewIconButton(
                        symbol: "doc.plaintext",
                        tooltip: OrbitL10n.tr("Open Log"),
                        isCircular: true,
                        action: onOpenLog
                    )
                }
                .padding(.trailing, 4)
            }
        }
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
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
        default: return OrbitMacGlassVibrancy.secondaryLabel
        }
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
                        .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(goal.objective)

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
                    .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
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
                        .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(3)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.5)
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .orbitGlassRowSurface(isSelected: false, isHovered: isHovered, cornerRadius: 9)
        .overlay(alignment: .topTrailing) {
            if isHovered {
                OrbitOverviewFloatingActionTray {
                    OrbitOverviewIconButton(
                        symbol: "pencil",
                        tooltip: OrbitL10n.tr("Edit Goal"),
                        isCircular: true,
                        action: onEdit
                    )
                    if let verifyCmd = goal.verifyCommand, !verifyCmd.isEmpty {
                        OrbitOverviewIconButton(
                            symbol: "checkmark.circle",
                            tooltip: "\(OrbitL10n.tr("Verify")): \(verifyCmd)",
                            isCircular: true
                        ) {
                            onControl(.verifyNow)
                        }
                    }
                    OrbitOverviewIconButton(
                        symbol: isPaused ? "play.fill" : "pause.fill",
                        tooltip: isPaused ? OrbitL10n.tr("Resume") : OrbitL10n.tr("Pause"),
                        isCircular: true
                    ) {
                        onControl(isPaused ? .resume : .pause)
                    }
                    OrbitOverviewIconButton(
                        symbol: "stop.fill",
                        tooltip: OrbitL10n.tr("Stop"),
                        tint: palette.danger,
                        isCircular: true
                    ) {
                        onControl(.cancel)
                    }
                }
                .padding(.top, 3)
                .padding(.trailing, 4)
            }
        }
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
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
                .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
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
                                .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        }
                    } else {
                        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                        let countdown = OrbitMacStageOverviewLogic.formatTimerCountdown(fireAtMs: timer.fireAtMs, nowMs: nowMs)
                        Text(countdown)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                    }
                    if !timer.conditionLabel.isEmpty {
                        Text(timer.conditionLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                            .lineLimit(1)
                    }
                }

                if !timer.prompt.isEmpty {
                    Text(timer.prompt)
                        .font(.system(size: 11))
                        .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .orbitGlassRowSurface(isSelected: false, isHovered: isHovered, cornerRadius: 9)
        .overlay(alignment: .trailing) {
            if isHovered {
                OrbitOverviewFloatingActionTray {
                    OrbitOverviewIconButton(
                        symbol: "play.fill",
                        tooltip: OrbitL10n.tr("overview.runTimerNow", defaultValue: "Run now"),
                        isCircular: true,
                        action: onFireNow
                    )
                    OrbitOverviewIconButton(
                        symbol: "xmark",
                        tooltip: OrbitL10n.tr("Cancel Timer"),
                        tint: palette.danger,
                        isCircular: true,
                        action: onCancel
                    )
                }
                .padding(.trailing, 4)
            }
        }
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }
}

struct OrbitOverviewBackgroundTaskRow: View {
    let task: FfiSessionBackgroundTask
    let isExpanded: Bool
    let palette: OrbitPalette
    let onToggleExpand: () -> Void
    let onOpenLog: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        let isRunning = task.status == .running
        let isTimerTask = OrbitMacStageOverviewLogic.isTimerBackgroundTask(task)
        let cleanedPreview = OrbitMacStageOverviewLogic.cleanBackgroundOutputPreview(task.outputPreview)
        let logPath = task.logPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasLogPath = logPath.map { !$0.isEmpty } ?? false
        let timerSubtitle: String? = {
            guard isTimerTask,
                  !task.subtitle.isEmpty,
                  task.subtitle != "Timer",
                  task.subtitle != "Background task",
                  task.subtitle != task.title else {
                return nil
            }
            return task.subtitle
        }()
        let hasDetails = (task.command?.isEmpty == false) || cleanedPreview != nil || hasLogPath || timerSubtitle != nil
        let showLogOverlay = hasLogPath && (isHovered || isExpanded)

        VStack(alignment: .leading, spacing: 0) {
            Button {
                if hasDetails { onToggleExpand() }
            } label: {
                HStack(spacing: 7) {
                    if isTimerTask {
                        Image(systemName: "timer")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isRunning ? palette.accentSky : OrbitMacGlassVibrancy.secondaryLabel)
                            .frame(width: 14, height: 14)
                    } else if isRunning {
                        Circle()
                            .fill(palette.direct)
                            .frame(width: 6, height: 6)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "clock")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                            .frame(width: 14, height: 14)
                    }

                    Text(task.title.isEmpty ? task.subtitle : task.title)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(OrbitMacGlassVibrancy.primaryLabel)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if isRunning, let startedAtMs = task.startedAtMs {
                        Group {
                            if OrbitMacAppVisibilityState.shared.isVisible {
                                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                                    let elapsed = max(0, nowMs - startedAtMs)
                                    if elapsed >= 1_000 {
                                        Text(OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: elapsed))
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                                    }
                                }
                            } else {
                                let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                                let elapsed = max(0, nowMs - startedAtMs)
                                if elapsed >= 1_000 {
                                    Text(OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: elapsed))
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                                }
                            }
                        }
                        .opacity(showLogOverlay ? 0 : 1)
                        .animation(
                            OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                            value: showLogOverlay
                        )
                    }
                }
                .padding(.horizontal, 8)
                .frame(minHeight: 29)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor(hasDetails)
            .overlay(alignment: .trailing) {
                if let logPath, !logPath.isEmpty, showLogOverlay {
                    OrbitOverviewFloatingActionTray {
                        OrbitOverviewIconButton(
                            symbol: "arrow.up.right",
                            tooltip: OrbitL10n.tr("Open Log"),
                            isCircular: true
                        ) {
                            onOpenLog(logPath)
                        }
                    }
                    .padding(.trailing, 4)
                }
            }

            OrbitMacCollapsibleRegion(isExpanded: isExpanded && hasDetails) {
                VStack(alignment: .leading, spacing: 5) {
                    if let timerSubtitle {
                        Text(timerSubtitle)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                            .lineLimit(2)
                    }
                    if let command = task.command, !command.isEmpty {
                        Text("$ \(command)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(OrbitMacGlassVibrancy.secondaryLabel)
                            .lineLimit(3)
                    }
                    if let preview = cleanedPreview {
                        Text(preview)
                            .font(
                                isTimerTask
                                    ? .system(size: 12)
                                    : .system(size: 11, design: .monospaced)
                            )
                            .foregroundStyle(OrbitMacGlassVibrancy.tertiaryLabel)
                            .lineLimit(6)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(
            isExpanded
                ? OrbitMacGlassVibrancy.subtlePillFill
                : (isHovered && hasDetails ? OrbitMacGlassVibrancy.hoverFill : Color.clear),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isExpanded ? OrbitMacGlassVibrancy.subtleBorder : Color.clear,
                    lineWidth: 0.5
                )
        )
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isExpanded)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }
}
