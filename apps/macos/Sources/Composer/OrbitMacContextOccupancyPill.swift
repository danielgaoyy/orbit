import OrbitAppleDesign
import OrbitAppleLogic
import OrbitCoreFFI
import SwiftUI

// MARK: - Codex-Style Composer Context Window Occupancy Ring & Breakdown Popover

/// Minimal circular context window meter living inside the Composer footer bar alongside the
/// model/effort trigger (matching Codex desktop & Tauri `context-occupancy-pill.tsx`).
/// Fetches `core.getContextOccupancy(hostId:agentId:)` strictly off the main thread and
/// hides cleanly on draft sessions or providers without reported context window capacity.
struct OrbitMacContextOccupancyRingButton: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let agentId: String
    let model: String?
    let latestSeq: UInt64
    let isForegroundRunning: Bool

    private static let runningRefreshIntervalNs: UInt64 = 10_000_000_000

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breakdown: FfiContextOccupancyBreakdown? = nil
    @State private var isPopoverPresented: Bool = false
    @State private var isHovered: Bool = false
    @State private var hoveredCategory: String? = nil
    @State private var lastFetchedCompactionSeq: UInt64 = 0

    private var latestCompactionSeq: UInt64 {
        store.latestCompactionSeqByScopeKey["\(hostId)::\(agentId)"] ?? 0
    }

    private var refreshKey: String {
        // Skip `latestSeq` during active streaming so bursty streaming tokens never cancel and
        // starve `.task(id:)`; still key on `latestCompactionSeq` so auto-compaction updates immediately.
        let effectiveSeq = isForegroundRunning ? 0 : latestSeq
        return "\(hostId)::\(agentId)::\(model ?? "")::\(effectiveSeq)::\(isForegroundRunning)::\(latestCompactionSeq)"
    }

    var body: some View {
        Group {
            if let breakdown, breakdown.contextWindowTokens > 0, breakdown.agentId == agentId {
                let pct = min(100.0, max(0.0, breakdown.occupancyPercent.isFinite ? breakdown.occupancyPercent : 0.0))
                let roundedPct = OrbitContextOccupancyLogic.clampedPercent(pct)
                let tier = OrbitContextOccupancyLogic.tier(forPercent: pct)
                let tintColor: Color = {
                    switch tier {
                    case .critical: return palette.danger
                    case .warning: return palette.warning
                    case .normal: return (isHovered || isPopoverPresented) ? palette.fgPrimary : palette.fgMuted
                    }
                }()
                let showInlinePercent = pct >= 75.0

                Button {
                    isPopoverPresented.toggle()
                    if isPopoverPresented {
                        Task { @MainActor in
                            await fetchOccupancy(immediate: true)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        ZStack {
                            Circle()
                                .stroke(tintColor.opacity(0.22), lineWidth: 1.65)
                            Circle()
                                .trim(from: 0, to: max(0.015, pct / 100.0))
                                .stroke(tintColor, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .animation(
                                    OrbitMotion.resolve(.easeOut(duration: 0.28), reduceMotion: reduceMotion),
                                    value: pct
                                )
                        }
                        .frame(width: 13.5, height: 13.5)

                        if showInlinePercent {
                            Text("\(roundedPct)%")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(tintColor)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, showInlinePercent ? 6 : 5)
                    .frame(height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { isHovered = $0 }
                .help(
                    OrbitL10n.fmt(
                        "%@: %d%% (%@ / %@)",
                        OrbitL10n.tr("Context window"),
                        roundedPct,
                        OrbitContextOccupancyLogic.formatTokenCount(breakdown.totalUsedTokens),
                        OrbitContextOccupancyLogic.formatTokenCount(breakdown.contextWindowTokens)
                    )
                )
                .accessibilityLabel(OrbitL10n.tr("Context window usage"))
                .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
                    OrbitMacContextOccupancyPopoverView(
                        breakdown: breakdown,
                        palette: palette,
                        hoveredCategory: $hoveredCategory
                    )
                }
            } else {
                // Concrete zero-size anchor so SwiftUI ALWAYS mounts the `.task(id:)` modifier
                // (attaching `.task` to an empty `Group` branch never executes on macOS SwiftUI!).
                Color.clear
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            }
        }
        .task(id: refreshKey) {
            let compactionSeq = latestCompactionSeq
            let needsImmediate = breakdown == nil
                || breakdown?.agentId != agentId
                || compactionSeq != lastFetchedCompactionSeq
            await fetchOccupancy(immediate: needsImmediate, observedCompactionSeq: compactionSeq)
        }
        .task(id: "\(hostId)::\(agentId)::\(isForegroundRunning)") {
            guard isForegroundRunning, !hostId.isEmpty, !agentId.isEmpty, !agentId.hasPrefix("opt_") else {
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.runningRefreshIntervalNs)
                guard !Task.isCancelled else { return }
                if OrbitMacAppVisibilityState.shared.isVisible {
                    await fetchOccupancy(immediate: true)
                }
            }
        }
        .onChange(of: "\(hostId)::\(agentId)") { _, _ in
            breakdown = nil
            hoveredCategory = nil
            lastFetchedCompactionSeq = 0
        }
    }

    private func fetchOccupancy(immediate: Bool, observedCompactionSeq: UInt64? = nil) async {
        guard !hostId.isEmpty,
              !agentId.isEmpty,
              !agentId.hasPrefix("opt_"),
              let core = store.session?.core else {
            breakdown = nil
            return
        }
        if !immediate {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
        }
        let targetHostId = hostId
        let targetAgentId = agentId
        let fetched: Result<FfiContextOccupancyBreakdown, Error> = await Task.detached(priority: .utility) {
            do {
                return .success(try core.getContextOccupancy(hostId: targetHostId, agentId: targetAgentId))
            } catch {
                return .failure(error)
            }
        }.value
        guard !Task.isCancelled else { return }
        switch fetched {
        case let .success(value):
            if let observedCompactionSeq {
                lastFetchedCompactionSeq = observedCompactionSeq
            }
            if value.contextWindowTokens > 0 {
                breakdown = value
            } else {
                breakdown = nil
            }
        case let .failure(error):
            OrbitMacLogger.shared.log(
                category: "composer",
                level: .debug,
                message: "getContextOccupancy failed for \(targetHostId)::\(targetAgentId): \(error)"
            )
        }
    }
}

struct OrbitMacContextOccupancyPopoverView: View {
    let breakdown: FfiContextOccupancyBreakdown
    let palette: OrbitPalette
    @Binding var hoveredCategory: String?

    var body: some View {
        let pct = min(100.0, max(0.0, breakdown.occupancyPercent.isFinite ? breakdown.occupancyPercent : 0.0))
        let roundedPct = OrbitContextOccupancyLogic.clampedPercent(pct)
        let tier = OrbitContextOccupancyLogic.tier(forPercent: pct)
        let pctText = (pct >= 10 || pct == 0)
            ? "\(roundedPct)%"
            : String(format: "%.1f%%", pct)
        let pctColor: Color = {
            switch tier {
            case .critical: return palette.danger
            case .warning: return palette.warning
            case .normal: return palette.fgPrimary
            }
        }()
        let used = breakdown.totalUsedTokens
        let windowTokens = breakdown.contextWindowTokens
        let remaining = windowTokens > used ? (windowTokens - used) : 0
        let visibleSegments = breakdown.segments.filter { $0.category != "free" && $0.tokens > 0 }

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(OrbitL10n.tr("Context window"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(pctText)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(pctColor)
            }

            VStack(alignment: .leading, spacing: 6) {
                // Ultra-fine 4pt stacked segment bar with crisp 1.5pt cuts
                GeometryReader { geo in
                    let gap: CGFloat = 1.5
                    let totalGaps = CGFloat(max(0, visibleSegments.count - 1)) * gap
                    let usableWidth = max(0, geo.size.width - totalGaps)
                    HStack(spacing: gap) {
                        ForEach(visibleSegments, id: \.category) { seg in
                            let safePct = seg.percent.isFinite ? max(0, min(100, seg.percent)) : 0
                            let dimmed = hoveredCategory != nil && hoveredCategory != seg.category
                            let segWidth = max(2, usableWidth * CGFloat(safePct / 100.0))
                            Rectangle()
                                .fill(Self.segmentColor(for: seg.category, palette: palette))
                                .frame(width: segWidth, height: 4)
                                .opacity(dimmed ? 0.25 : 1.0)
                                .animation(.easeOut(duration: 0.14), value: dimmed)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .frame(height: 4)
                .background(palette.recessed, in: Capsule())
                .clipShape(Capsule())

                HStack {
                    Text("\(OrbitContextOccupancyLogic.formatTokenCount(used)) / \(OrbitContextOccupancyLogic.formatTokenCount(windowTokens))")
                    Spacer(minLength: 8)
                    Text(OrbitL10n.fmt("%@ left", OrbitContextOccupancyLogic.formatTokenCount(remaining)))
                }
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
            }

            if !visibleSegments.isEmpty {
                OrbitMacHairline()
                VStack(spacing: 2) {
                    ForEach(visibleSegments, id: \.category) { seg in
                        let safePct = seg.percent.isFinite ? max(0, seg.percent) : 0
                        let segPctLabel = safePct >= 1 ? "\(Int(safePct.rounded()))%" : "<1%"
                        let isRowHovered = hoveredCategory == seg.category
                        HStack(spacing: 8) {
                            Circle()
                                .fill(Self.segmentColor(for: seg.category, palette: palette))
                                .frame(width: 6, height: 6)
                            Text(Self.segmentLabel(category: seg.category, fallback: seg.label))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Text(OrbitContextOccupancyLogic.formatTokenCount(seg.tokens))
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgMuted)
                            Text(segPctLabel)
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgFaint)
                                .frame(width: 30, alignment: .trailing)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isRowHovered ? palette.subtleFill : Color.clear)
                        )
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering {
                                hoveredCategory = seg.category
                            } else if hoveredCategory == seg.category {
                                hoveredCategory = nil
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 260)
        .environment(\.orbitPalette, palette)
    }

    static func segmentColor(for category: String, palette: OrbitPalette) -> Color {
        switch category {
        case "system": return palette.fgPrimary.opacity(0.82)
        case "tools": return palette.accentSky
        case "messages", "conversation": return palette.direct
        case "reasoning", "thinking": return palette.fgSecondary.opacity(0.75)
        case "attachments", "files": return palette.warning
        default: return palette.fgMuted
        }
    }

    static func segmentLabel(category: String, fallback: String) -> String {
        switch category {
        case "system": return OrbitL10n.tr("System prompt")
        case "tools": return OrbitL10n.tr("Tools")
        case "messages", "conversation": return OrbitL10n.tr("Messages")
        case "reasoning", "thinking": return OrbitL10n.tr("Reasoning")
        case "attachments", "files": return OrbitL10n.tr("Attachments")
        default: return fallback.isEmpty ? category.capitalized : fallback
        }
    }
}
