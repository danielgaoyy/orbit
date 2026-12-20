import SwiftUI
import UIKit

// MARK: - Compaction / Wakeup Divider

struct CompactionDividerView: View, Equatable {
    let label: String
    var icon: String = OrbitStageParityLogic.compactionSymbol

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: CompactionDividerView, rhs: CompactionDividerView) -> Bool {
        lhs.label == rhs.label && lhs.icon == rhs.icon
    }

    var body: some View {
        let resolvedLabel = label.isEmpty ? OrbitL10n.tr("Context compacted") : label
        HStack(spacing: 10) {
            OrbitHairline()
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .opacity(0.75)
                    .accessibilityHidden(true)
                Text(resolvedLabel)
                    .font(OrbitTypography.meta(.regular))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .foregroundStyle(palette.fgMuted)
            .layoutPriority(1)
            OrbitHairline()
        }
        .padding(.vertical, OrbitSpacing.sm)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(resolvedLabel)
    }
}

// MARK: - Single-Thought Direct Body (1-Tap Expand Parity, H-17)

struct SingleThoughtDirectBodyView: View, Equatable {
    let text: String

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: SingleThoughtDirectBodyView, rhs: SingleThoughtDirectBodyView) -> Bool {
        lhs.text == rhs.text
    }

    var body: some View {
        let cleanBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanBody.isEmpty {
            let bodyKey = ThinkingRenderCache.cacheKey(
                for: cleanBody,
                isDark: palette.isDark,
                dynamicTypeSize: dynamicTypeSize
            )
            let bodyAttr = ThinkingRenderCache.attributedString(
                for: cleanBody,
                isDark: palette.isDark,
                dynamicTypeSize: dynamicTypeSize,
                foregroundColor: UIColor(palette.fgSecondary)
            )
            OrbitSelectableTextView(
                attributedText: bodyAttr,
                stretchesToProposedWidth: true,
                isDarkAppearance: palette.isDark,
                linkColor: UIColor(palette.primary),
                cacheKey: bodyKey
            )
            .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                OrbitHairline(axis: .vertical)
                    .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                    .padding(.vertical, 4)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Quiet Turn Footer (Settled Icon Actions + Timestamp — Hidden While Active to Match Desktop)

struct TurnFooterView: View {
    let isTurnActive: Bool
    let startedAtMs: Int64?
    let completedAtMs: Int64?
    var turnDurationMs: Int64? = nil
    var workDurationMs: Int64? = nil
    var thoughtDurationMs: Int64? = nil
    let replyText: String?
    var isGitRepo: Bool = false
    var isForkFromEarlierTurn: Bool = false
    let onCopy: (String) -> Void
    var onQuote: ((String) -> Void)? = nil
    var onFork: ((_ worktree: Bool) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    private var hasSettledContent: Bool {
        replyText != nil || completedAtMs != nil
    }

    private var hasLeadingActionButtons: Bool {
        replyText != nil || onFork != nil
    }

    private var compactDurationBadge: String? {
        if let total = turnDurationMs, total > 0 {
            return total >= 1_000
                ? OrbitFormatters.formatStageDuration(total)
                : OrbitFormatters.formatDurationCompact(UInt64(total))
        }
        let work = max(0, workDurationMs ?? 0)
        let thought = max(0, thoughtDurationMs ?? 0)
        let sum = work + thought
        if sum > 0 {
            return sum >= 1_000
                ? OrbitFormatters.formatStageDuration(sum)
                : OrbitFormatters.formatDurationCompact(UInt64(sum))
        }
        return nil
    }

    private func triggerCopy(_ reply: String) {
        onCopy(reply)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
        }
    }

    var body: some View {
        // Desktop parity (`TurnFooter` in `stream-stage.tsx`):
        // Never render a bottom `• MM:SS` pending footer while a turn is active;
        // live elapsed duration is shown inline inside the active step disclosure instead.
        if !isTurnActive && hasSettledContent {
            HStack(spacing: 0) {
                if let reply = replyText {
                    Button {
                        triggerCopy(reply)
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgSecondary.opacity(0.78))
                            .orbitSymbolReplaceTransition()
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Reply") : OrbitL10n.tr("Copy Assistant Reply"))

                    if let onQuote {
                        Button {
                            onQuote(reply)
                        } label: {
                            Image(systemName: "text.quote")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Quote Reply into Composer"))
                    }
                }

                if let onFork {
                    let forkTitle = isForkFromEarlierTurn
                        ? OrbitL10n.tr("Fork from Here")
                        : OrbitL10n.tr("Fork")
                    if isGitRepo {
                        Menu {
                            Section(forkTitle) {
                                Button {
                                    onFork(false)
                                } label: {
                                    Label(OrbitL10n.tr("Fork"), systemImage: "arrow.triangle.branch")
                                }
                                Button {
                                    onFork(true)
                                } label: {
                                    Label(OrbitL10n.tr("Fork in Worktree"), systemImage: "folder.badge.plus")
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.triangle.branch")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(forkTitle)
                    } else {
                        Button {
                            onFork(false)
                        } label: {
                            Image(systemName: "arrow.triangle.branch")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(forkTitle)
                    }
                }

                if let completedMs = completedAtMs {
                    RelativeTimestampText(timestampMs: completedMs)
                        .padding(.leading, hasLeadingActionButtons ? 2 : 0)
                }

                if let dur = compactDurationBadge {
                    Text(completedAtMs != nil ? "· \(dur)" : dur)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.leading, completedAtMs != nil ? 4 : (hasLeadingActionButtons ? 2 : 0))
                }

                Spacer(minLength: 0)
            }
            .padding(.leading, hasLeadingActionButtons ? -14 : 0)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .onDisappear {
                copyResetTask?.cancel()
                copyResetTask = nil
            }
        }
    }
}

struct InlineLiveElapsedText: View {
    let startedAtMs: Int64?
    var latestActivityMs: Int64? = nil
    var isHostOnline: Bool = true
    var showIdleHint: Bool = false

    @Environment(\.orbitPalette) private var palette
    @State private var fallbackStartDate = Date()

    var body: some View {
        let startDate = startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? fallbackStartDate

        TimelineView(.periodic(from: .now, by: 1)) { context in
            let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince1970)
            let elapsedMs = max(0, OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince(startDate)))
            let compact = elapsedMs >= 1000
                ? OrbitFormatters.formatStageDuration(elapsedMs)
                : nil
            let idleMs = latestActivityMs.map { max(0, nowMs - $0) } ?? 0

            HStack(spacing: 6) {
                if let compact {
                    Text(compact)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if !isHostOnline {
                    Text("· \(OrbitL10n.tr("Offline"))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.warning)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else if showIdleHint && idleMs >= 25_000 {
                    Text("· \(OrbitL10n.tr("waiting for response"))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted.opacity(0.85))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }
}

struct InlineCompactingActivityView: View {
    let startedAtMs: Int64?
    var isHostOnline: Bool = true

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            OrbitPulsingSymbolView(
                systemName: OrbitStageParityLogic.compactionSymbol,
                isActive: true,
                color: palette.fgSecondary
            )
            .frame(width: 16, alignment: .center)
            Text(OrbitL10n.tr("Compacting context…"))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            InlineLiveElapsedText(
                startedAtMs: startedAtMs,
                latestActivityMs: nil,
                isHostOnline: isHostOnline
            )
            .layoutPriority(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct InlineTrailingActivityView: View {
    let label: String
    let startedAtMs: Int64?
    var isHostOnline: Bool = true

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            OrbitPulsingSymbolView(
                systemName: OrbitStageParityLogic.thinkingSymbol,
                isActive: true,
                color: palette.fgSecondary
            )
            .frame(width: 16, alignment: .center)
            Text(label)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            InlineLiveElapsedText(
                startedAtMs: startedAtMs,
                latestActivityMs: nil,
                isHostOnline: isHostOnline
            )
            .layoutPriority(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct RelativeTimestampText: View {
    let timestampMs: Int64

    @Environment(\.orbitPalette) private var palette
    @State private var expiredPastOneHour = false

    /// Shared epoch origin so every visible timestamp ticks in a single coalesced 30s frame.
    private static let alignedEpoch = Date(timeIntervalSince1970: 0)

    private var needsLiveRefresh: Bool {
        guard !expiredPastOneHour else { return false }
        let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: Date().timeIntervalSince1970)
        return (nowMs - timestampMs) < 3_600_000
    }

    var body: some View {
        if needsLiveRefresh {
            TimelineView(.periodic(from: Self.alignedEpoch, by: 30)) { context in
                let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince1970)
                Text(OrbitFormatters.relativeTimeLabel(timestampMs: timestampMs, nowMs: nowMs))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary.opacity(0.78))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .onChange(of: nowMs - timestampMs >= 3_600_000) { _, passed in
                        if passed && !expiredPastOneHour {
                            expiredPastOneHour = true
                        }
                    }
            }
        } else {
            Text(OrbitFormatters.relativeTimeLabel(timestampMs: timestampMs))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - Turn-End Aggregated Diff Pill (`Edited foo.rs +12 -4 Review ›` / `N files changed`)

struct TurnChangesBarView: View, Equatable {
    let diffs: [FfiTurnFileDiffSummary]
    let cwd: String
    let onOpenDiff: (String?) -> Void

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: TurnChangesBarView, rhs: TurnChangesBarView) -> Bool {
        lhs.cwd == rhs.cwd && lhs.diffs == rhs.diffs
    }

    var body: some View {
        let primaryPath = diffs.first?.path
        let totalAdd = diffs.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.additions) }
        let totalDel = diffs.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.deletions) }

        let iconName: String = {
            if diffs.count == 1, let p = primaryPath {
                return OrbitFormatters.semanticFileIcon(for: OrbitFormatters.shortPath(p))
            }
            return "chevron.left.forwardslash.chevron.right"
        }()

        let titleLabel: String = {
            if diffs.count == 1, let p = primaryPath {
                return OrbitL10n.fmt("Edited %@", OrbitFormatters.stripWorkspacePrefix(p, cwd: cwd))
            }
            return OrbitL10n.fmt("%d files changed", diffs.count)
        }()

        let a11ySummary: String = {
            var parts = [titleLabel]
            if totalAdd > 0 { parts.append("+\(totalAdd)") }
            if totalDel > 0 { parts.append("-\(totalDel)") }
            parts.append(OrbitL10n.tr("overview.review", defaultValue: "Review"))
            return parts.joined(separator: ", ")
        }()

        Button {
            onOpenDiff(primaryPath)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)

                Text(titleLabel)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .monospacedDigit()

                if totalAdd > 0 || totalDel > 0 {
                    HStack(spacing: 4) {
                        if totalAdd > 0 {
                            Text("+\(totalAdd)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.added)
                                .monospacedDigit()
                        }
                        if totalDel > 0 {
                            Text("-\(totalDel)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.removed)
                                .monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }

                HStack(spacing: 3) {
                    Text(OrbitL10n.tr("overview.review", defaultValue: "Review"))
                        .font(OrbitTypography.meta(.regular))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(palette.isDark ? palette.elevated : palette.canvas)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(a11ySummary)
    }
}
