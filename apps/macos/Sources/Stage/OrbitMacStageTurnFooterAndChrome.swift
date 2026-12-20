import AppKit
import Observation
import SwiftUI

// MARK: - Native Turn Changes Bar (Links Directly to Diff Review)

struct OrbitMacTurnChangesBar: View {
    let diffs: [FfiTurnFileDiffSummary]
    let cwd: String
    let router: OrbitMacStageActionRouter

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
                    .foregroundStyle(palette.fgPrimary)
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
                    Text(OrbitL10n.tr("Review"))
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
            isHovered = hovering
        }
    }
}

// MARK: - Completed Turn Footer (Copy · Fork · Relative Timestamp)

struct OrbitMacTurnFooterView: View {
    let footer: OrbitStageTurnFooterModel
    let isLastTurn: Bool
    @Bindable var hoverState: OrbitTurnHoverState
    let canForkWorktree: Bool
    let router: OrbitMacStageActionRouter

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isForkHovered: Bool = false

    private var visible: Bool {
        isLastTurn || hoverState.isHovered
    }

    var body: some View {
        HStack(spacing: 4) {
            if let replyText = footer.replyText {
                OrbitMacStageCopyButton(text: replyText)
            }

            if footer.showFork,
               let onRequestFork = router.onRequestFork,
               (isLastTurn || footer.forkUpToSeq != nil) {
                let targetSeq: UInt64? = isLastTurn ? nil : footer.forkUpToSeq
                if canForkWorktree {
                    Menu {
                        Button {
                            onRequestFork(targetSeq, false)
                        } label: {
                            Label(OrbitL10n.tr("Fork here"), systemImage: "arrow.triangle.branch")
                        }
                        Button {
                            onRequestFork(targetSeq, true)
                        } label: {
                            Label(OrbitL10n.tr("Fork in new worktree"), systemImage: "point.3.connected.trianglepath.dotted")
                        }
                    } label: {
                        OrbitLucideIcon(.gitBranch, size: 12)
                            .foregroundStyle(
                                isForkHovered ? palette.fgPrimary : palette.fgMuted
                            )
                            .frame(width: 22, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isForkHovered ? palette.subtleFill : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isForkHovered)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .orbitPointingHandCursor()
                    .onHover { hovering in
                        isForkHovered = hovering
                    }
                    .help(OrbitL10n.tr("Fork conversation from here"))
                } else {
                    OrbitMacGhostActionButton(horizontalPadding: 4) {
                        onRequestFork(targetSeq, false)
                    } label: { isHovered in
                        OrbitLucideIcon(.gitBranch, size: 12)
                            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                    }
                    .help(OrbitL10n.tr("Fork conversation from here"))
                }
            }

            if let completedAtMs = footer.completedAtMs, completedAtMs > 0 {
                OrbitMacRelativeTimestampLabel(timestampMs: completedAtMs, isVisible: visible)
                    .padding(.leading, 2)
            }
        }
        .frame(height: 22)
        .opacity(visible ? 1 : 0)
        .animation(.easeOut(duration: 0.14), value: visible)
    }
}

struct OrbitMacRelativeTimestampLabel: View {
    let timestampMs: Int64
    var isVisible: Bool = true

    @Environment(\.orbitPalette) private var palette
    @State private var fullTooltip: String = ""
    @State private var subscribed: Bool = false

    private static let maxLiveAgeMs: Int64 = 14 * 86_400_000

    init(timestampMs: Int64, isVisible: Bool = true) {
        self.timestampMs = timestampMs
        self.isVisible = isVisible
    }

    var body: some View {
        let wallNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let shouldTrackLiveClock = isVisible && abs(wallNow - timestampMs) < Self.maxLiveAgeMs
        // Always read `shared.nowMs` while tracking (registering @Observable dependency) while taking
        // `max(shared.nowMs, wallNow)` so the first frame after idle never flashes stale `"just now"`.
        let nowMs = shouldTrackLiveClock
            ? max(OrbitStageRelativeClock.shared.nowMs, wallNow)
            : wallNow

        Text(OrbitMacStageLogic.formatRelativeTime(timestampMs: timestampMs, nowMs: nowMs))
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(palette.fgMuted)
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
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.72)
                        .frame(width: 11, height: 11)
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
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 12, height: 12)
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
            isHovered = hovering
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
