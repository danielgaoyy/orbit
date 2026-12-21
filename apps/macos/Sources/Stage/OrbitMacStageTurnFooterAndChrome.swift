import AppKit
import Observation
import SwiftUI

// MARK: - Native Turn Changes Bar (Links Directly to Diff Review)

struct OrbitMacTurnChangesBar: View, Equatable {
    let diffs: [FfiTurnFileDiffSummary]
    let cwd: String
    let router: OrbitMacStageActionRouter

    static func == (lhs: OrbitMacTurnChangesBar, rhs: OrbitMacTurnChangesBar) -> Bool {
        lhs.router === rhs.router
            && lhs.cwd == rhs.cwd
            && lhs.diffs == rhs.diffs
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        let totalAdd = diffs.reduce(UInt32(0)) { $0 + $1.additions }
        let totalDel = diffs.reduce(UInt32(0)) { $0 + $1.deletions }
        let primaryPath = diffs.first?.path ?? ""
        let titleText: String = {
            if diffs.count == 1, !primaryPath.isEmpty {
                let rel = OrbitMacStageLogic.stripWorkspacePrefix(primaryPath, cwd: cwd)
                return OrbitL10n.fmt("Edited %@", rel)
            }
            return diffs.count == 1
                ? OrbitL10n.tr("1 file changed")
                : OrbitL10n.fmt("%d files changed", diffs.count)
        }()

        Button {
            router.onOpenDiff(primaryPath)
        } label: {
            HStack(spacing: 8) {
                OrbitLucideIcon(.fileDiff, size: 13)
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)

                Text(titleText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if totalAdd > 0 || totalDel > 0 {
                    HStack(spacing: 4) {
                        if totalAdd > 0 {
                            Text("+\(totalAdd)")
                                .foregroundStyle(palette.added)
                        }
                        if totalDel > 0 {
                            Text("-\(totalDel)")
                                .foregroundStyle(palette.removed)
                        }
                    }
                    .font(.system(size: 12, weight: .medium, design: .monospaced).monospacedDigit())
                }

                HStack(spacing: 2) {
                    Text(OrbitL10n.tr("overview.review", defaultValue: "Review"))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .font(.system(size: 12))
                .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isHovered ? palette.activeRowFill : palette.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isHovered ? palette.borderDefault : palette.hairline, lineWidth: 0.5)
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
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

// MARK: - Shared Stage Footer Chrome Tokens (Unified Color & Geometry for Copy · Fork · Undo · Timestamp)

enum OrbitStageFooterStyle {
    static let iconSize: CGFloat = 13
    static let iconStrokeWidth: CGFloat = 1.8
    static let buttonSize: CGFloat = 22
    static let buttonCornerRadius: CGFloat = 6

    static func restingForeground(in palette: OrbitPalette) -> Color {
        palette.fgMuted
    }

    static func hoveredActionForeground(in palette: OrbitPalette) -> Color {
        palette.fgPrimary
    }

    static func hoveredTimestampForeground(in palette: OrbitPalette) -> Color {
        palette.fgSecondary
    }
}

// MARK: - Completed Turn Footer (Copy · Fork · Relative Timestamp)

@MainActor
private final class OrbitTurnForkMenuActionProxy: NSObject {
    private let onSelect: () -> Void

    init(onSelect: @escaping () -> Void) {
        self.onSelect = onSelect
    }

    @objc func invoke(_ sender: Any?) {
        onSelect()
    }
}

@MainActor
private final class OrbitTurnFooterAnchorBox {
    weak var view: NSView?
}

private struct OrbitTurnFooterAnchorProbe: NSViewRepresentable {
    let box: OrbitTurnFooterAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if box.view !== nsView {
            box.view = nsView
        }
    }
}

struct OrbitMacTurnFooterView: View, Equatable {
    let footer: OrbitStageTurnFooterModel
    let isLastTurn: Bool
    @Bindable var hoverState: OrbitTurnHoverState
    let canForkWorktree: Bool
    let router: OrbitMacStageActionRouter

    static func == (lhs: OrbitMacTurnFooterView, rhs: OrbitMacTurnFooterView) -> Bool {
        lhs.router === rhs.router
            && lhs.hoverState === rhs.hoverState
            && lhs.isLastTurn == rhs.isLastTurn
            && lhs.canForkWorktree == rhs.canForkWorktree
            && lhs.footer == rhs.footer
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isForkMenuOpen: Bool = false
    @State private var forkAnchorBox = OrbitTurnFooterAnchorBox()

    private var visible: Bool {
        (!footer.isAwaitingAsyncWork && isLastTurn) || hoverState.isHovered || isForkMenuOpen
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let isVisible = visible
        // Keep exact fixed height (`0pt` layout shift) while lazily mounting action buttons and
        // the AppKit `OrbitTurnFooterAnchorProbe` only when visible (last turn or hovered/open menu).
        ZStack(alignment: .leading) {
            Color.clear
                .frame(height: OrbitStageFooterStyle.buttonSize)
            if isVisible {
                HStack(spacing: 4) {
                    if let replyText = footer.replyText {
                        OrbitMacStageCopyButton(text: replyText)
                    }

                    if footer.showFork,
                       let onRequestFork = router.onRequestFork,
                       (isLastTurn || footer.forkUpToSeq != nil) {
                        let targetSeq: UInt64? = isLastTurn ? nil : footer.forkUpToSeq
                        OrbitMacGhostActionButton(
                            isActive: isForkMenuOpen,
                            activeTint: palette.fgPrimary,
                            cornerRadius: OrbitStageFooterStyle.buttonCornerRadius,
                            horizontalPadding: 0,
                            minSize: CGSize(
                                width: OrbitStageFooterStyle.buttonSize,
                                height: OrbitStageFooterStyle.buttonSize
                            )
                        ) {
                            if canForkWorktree {
                                presentForkMenu(targetSeq: targetSeq, onRequestFork: onRequestFork)
                            } else {
                                onRequestFork(targetSeq, false)
                            }
                        } label: { isHovered in
                            OrbitLucideIcon(
                                .gitBranch,
                                size: OrbitStageFooterStyle.iconSize,
                                strokeWidth: OrbitStageFooterStyle.iconStrokeWidth
                            )
                            .foregroundStyle(
                                (isHovered || isForkMenuOpen)
                                    ? OrbitStageFooterStyle.hoveredActionForeground(in: palette)
                                    : OrbitStageFooterStyle.restingForeground(in: palette)
                            )
                        }
                        .background(
                            OrbitTurnFooterAnchorProbe(box: forkAnchorBox)
                                .allowsHitTesting(false)
                        )
                        .help(OrbitL10n.tr("Fork conversation from here"))
                    }

                    if let completedAtMs = footer.completedAtMs, completedAtMs > 0 {
                        OrbitMacRelativeTimestampLabel(timestampMs: completedAtMs, isVisible: true)
                            .padding(.leading, 2)
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(height: OrbitStageFooterStyle.buttonSize)
        .animation(.easeOut(duration: 0.14), value: isVisible)
    }

    private func presentForkMenu(
        targetSeq: UInt64?,
        onRequestFork: @escaping (UInt64?, Bool) -> Void
    ) {
        let menu = NSMenu(title: OrbitL10n.tr("Fork"))
        var proxies: [OrbitTurnForkMenuActionProxy] = []

        let forkHereProxy = OrbitTurnForkMenuActionProxy {
            onRequestFork(targetSeq, false)
        }
        proxies.append(forkHereProxy)
        let forkHereItem = NSMenuItem(
            title: OrbitL10n.tr("Fork here"),
            action: #selector(OrbitTurnForkMenuActionProxy.invoke(_:)),
            keyEquivalent: ""
        )
        forkHereItem.target = forkHereProxy
        if let img = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil) {
            img.isTemplate = true
            forkHereItem.image = img
        }
        menu.addItem(forkHereItem)

        let forkWorktreeProxy = OrbitTurnForkMenuActionProxy {
            onRequestFork(targetSeq, true)
        }
        proxies.append(forkWorktreeProxy)
        let forkWorktreeItem = NSMenuItem(
            title: OrbitL10n.tr("Fork in new worktree"),
            action: #selector(OrbitTurnForkMenuActionProxy.invoke(_:)),
            keyEquivalent: ""
        )
        forkWorktreeItem.target = forkWorktreeProxy
        if let img = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: nil) {
            img.isTemplate = true
            forkWorktreeItem.image = img
        }
        menu.addItem(forkWorktreeItem)

        isForkMenuOpen = true
        defer {
            withExtendedLifetime(proxies) {}
            isForkMenuOpen = false
        }

        if let anchorView = forkAnchorBox.view, anchorView.window != nil {
            let y: CGFloat = anchorView.isFlipped ? (anchorView.bounds.maxY + 4) : -4
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: anchorView)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

struct OrbitMacRelativeTimestampLabel: View {
    let timestampMs: Int64
    var isVisible: Bool = true

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fullTooltip: String = ""
    @State private var subscribed: Bool = false
    @State private var isHovered: Bool = false

    private static let maxLiveAgeMs: Int64 = 14 * 86_400_000

    init(timestampMs: Int64, isVisible: Bool = true) {
        self.timestampMs = timestampMs
        self.isVisible = isVisible
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let wallNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let shouldTrackLiveClock = isVisible && abs(wallNow - timestampMs) < Self.maxLiveAgeMs
        // Always read `shared.nowMs` while tracking (registering @Observable dependency) while taking
        // `max(shared.nowMs, wallNow)` so the first frame after idle never flashes stale `"just now"`.
        let nowMs = shouldTrackLiveClock
            ? max(OrbitStageRelativeClock.shared.nowMs, wallNow)
            : wallNow

        Text(OrbitMacStageLogic.formatRelativeTime(timestampMs: timestampMs, nowMs: nowMs))
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(
                isHovered
                    ? OrbitStageFooterStyle.hoveredTimestampForeground(in: palette)
                    : OrbitStageFooterStyle.restingForeground(in: palette)
            )
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                if isHovered != hovering {
                    isHovered = hovering
                }
            }
            .help(fullTooltip)
            .onAppear {
                refreshTooltipIfVisible()
                updateSubscription(shouldSubscribe: shouldTrackLiveClock)
            }
            .onChange(of: isVisible) { _, _ in
                refreshTooltipIfVisible()
            }
            .onChange(of: shouldTrackLiveClock) { _, next in
                updateSubscription(shouldSubscribe: next)
            }
            .onChange(of: timestampMs) { _, nextTs in
                if isVisible {
                    fullTooltip = OrbitMacStageLogic.formatFullTimestamp(timestampMs: nextTs)
                } else {
                    fullTooltip = ""
                }
            }
            .onDisappear {
                updateSubscription(shouldSubscribe: false)
            }
    }

    private func refreshTooltipIfVisible() {
        guard isVisible, fullTooltip.isEmpty else { return }
        fullTooltip = OrbitMacStageLogic.formatFullTimestamp(timestampMs: timestampMs)
    }

    private func updateSubscription(shouldSubscribe: Bool) {
        guard subscribed != shouldSubscribe else { return }
        subscribed = shouldSubscribe
        if shouldSubscribe {
            OrbitStageRelativeClock.shared.retainSubscriber()
        } else {
            OrbitStageRelativeClock.shared.releaseSubscriber()
        }
    }
}

// MARK: - 10s Streaming Silence Indicator (Active Assistant Stream)

/// Reference timestamp tracker avoiding 30Hz `@State` mutations & `Task` cancel/recreate storms.
@MainActor
private final class OrbitStreamingGrowthTracker {
    var lastTextLength: Int = -1
    var lastGrowthAt: Date = Date()

    func record(length: Int) -> Bool {
        guard length != lastTextLength else { return false }
        lastTextLength = length
        lastGrowthAt = Date()
        return true
    }
}

/// Shows a calm hairline indicator when an actively streaming assistant message produces no new
/// characters for >= 10 seconds, without interrupting markdown rendering, scroll position, or
/// cancelling/spawning Tasks at 30Hz.
struct OrbitMacStreamingSilenceRow: View {
    let textLength: Int

    @Environment(\.orbitPalette) private var palette
    @State private var tracker = OrbitStreamingGrowthTracker()
    @State private var isSilent: Bool = false
    @State private var silentSinceMs: Int64 = 0

    var body: some View {
        let grew = tracker.record(length: textLength)
        let isVisible = OrbitMacAppVisibilityState.shared.isVisible

        Group {
            if isSilent && !grew {
                HStack(spacing: 6) {
                    OrbitMacActivitySpinner(.inline)
                    Text(OrbitL10n.tr("Waiting for response…"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    OrbitMacLiveElapsedLabel(startedAtMs: silentSinceMs)
                }
                .padding(.top, 2)
                .transition(.opacity)
            }
        }
        .onChange(of: textLength) { _, _ in
            if isSilent {
                isSilent = false
            }
        }
        .task(id: isVisible) {
            guard isVisible else { return }
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(tracker.lastGrowthAt)
                if elapsed >= 10.0 {
                    let ts = Int64(tracker.lastGrowthAt.timeIntervalSince1970 * 1_000)
                    if !isSilent || silentSinceMs != ts {
                        silentSinceMs = ts
                        isSilent = true
                    }
                    do {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    } catch {
                        return
                    }
                } else {
                    if isSilent {
                        isSilent = false
                    }
                    let waitSec = max(1.0, 10.0 - elapsed)
                    let nanos = UInt64(waitSec * 1_000_000_000)
                    do {
                        try await Task.sleep(nanoseconds: nanos)
                    } catch {
                        return
                    }
                }
            }
        }
    }
}

// MARK: - Stage Activity Wave & Forked-From Provenance Banner

/// Overview-aware Stage Activity Wave supporting warning amber subagent approval alerts and
/// deep-linking straight to `model.primarySection` inside the Stage Overview panel.
struct OrbitMacStageOverviewActivityWaveView: View {
    let model: OrbitStageOverviewActivityWave
    let onOpenOverview: (OrbitOverviewSectionID) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        let isAlert = model.hasApprovalAlert
        let borderColor: Color = isAlert
            ? palette.warning.opacity(isHovered ? 0.65 : 0.45)
            : (isHovered ? palette.borderDefault : palette.hairline)
        let fillColor: Color = isAlert
            ? palette.warning.opacity(isHovered ? 0.14 : 0.09)
            : (isHovered ? palette.activeRowFill : palette.elevated)

        Button {
            onOpenOverview(model.primarySection)
        } label: {
            HStack(spacing: 8) {
                if isAlert {
                    OrbitLucideIcon(.shieldAlert, size: 13)
                        .foregroundStyle(palette.warning)
                } else if model.hasRunningWork {
                    OrbitMacActivitySpinner(.inline)
                } else {
                    OrbitLucideIcon(.timer, size: 13)
                        .foregroundStyle(palette.fgMuted)
                }

                Text(model.headline)
                    .font(.system(size: 12, weight: isAlert ? .semibold : .medium))
                    .foregroundStyle(
                        isAlert
                            ? palette.fgPrimary
                            : (isHovered ? palette.fgPrimary : palette.fgSecondary)
                    )
                    .lineLimit(1)

                if let detail = model.detail, !detail.isEmpty {
                    Text("· \(detail)")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        isAlert ? palette.warning : palette.fgMuted
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fillColor))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(borderColor, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .padding(.horizontal, 4)
    }
}

struct OrbitMacForkedFromBanner: View {
    let parentTitle: String
    let canJump: Bool
    let onJump: () -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            OrbitLucideIcon(.gitBranch, size: 12)
                .foregroundStyle(palette.fgMuted)
            if canJump {
                Button {
                    onJump()
                } label: {
                    Text(OrbitL10n.fmt("Forked from %@", parentTitle))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
                .buttonStyle(.link)
            } else {
                Text(OrbitL10n.fmt("Forked from %@", parentTitle))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 4)
    }
}
