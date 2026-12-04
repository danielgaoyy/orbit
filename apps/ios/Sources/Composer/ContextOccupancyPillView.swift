import SwiftUI

// MARK: - Context Occupancy Thresholds & Formatting (H-29)

public enum OrbitContextOccupancyLevel: Equatable, Sendable {
    case normal
    case warning
    case critical

    /// Warning (amber) at >= 70%, critical (danger red) at >= 90%, evaluated on raw float percent.
    public static let warningThreshold: Double = 70.0
    public static let criticalThreshold: Double = 90.0

    public static func resolve(rawPercent: Double) -> OrbitContextOccupancyLevel {
        guard rawPercent.isFinite else { return .normal }
        if rawPercent >= criticalThreshold {
            return .critical
        }
        if rawPercent >= warningThreshold {
            return .warning
        }
        return .normal
    }
}

public enum OrbitContextOccupancyFormatter {
    public static func formatCompactTokens(_ tokens: UInt64) -> String {
        if tokens >= 1_000_000 {
            return String(format: "%.2fM", Double(tokens) / 1_000_000.0)
        }
        if tokens >= 1_000 {
            return String(format: "%.1fk", Double(tokens) / 1_000.0)
        }
        return "\(tokens)"
    }

    public static func localizedSegmentLabel(category: String, fallbackLabel: String) -> String {
        switch category {
        case "system_tools":
            return OrbitL10n.tr("System & tools")
        case "instructions":
            return OrbitL10n.tr("Instructions")
        case "rules":
            return OrbitL10n.tr("Rules")
        case "skills":
            return OrbitL10n.tr("Skills")
        case "history":
            return OrbitL10n.tr("History")
        case "tool_outputs":
            return OrbitL10n.tr("Tool outputs")
        case "reasoning":
            return OrbitL10n.tr("Reasoning")
        case "free":
            return OrbitL10n.tr("Free")
        default:
            return fallbackLabel.isEmpty ? category : fallbackLabel
        }
    }

    public static func segmentOpacity(for category: String) -> Double {
        switch category {
        case "system_tools", "instructions":
            return 0.82
        case "rules":
            return 0.68
        case "skills":
            return 0.54
        case "history":
            return 0.44
        case "tool_outputs":
            return 0.30
        case "reasoning":
            return 0.20
        default:
            return 0.34
        }
    }
}

// MARK: - Context Occupancy Pill & Breakdown Popover (H-29)

/// Compact circular progress ring + percentage pill in the Composer bottom bar.
/// Tapping opens a clean breakdown popover displaying `totalUsedTokens / contextWindowTokens`,
/// per-`FfiContextSegment` bars, and a one-tap `Compact Context` CTA.
struct ContextOccupancyPillView: View {
    private static let runningPollIntervalNs: UInt64 = 20_000_000_000

    @ObservedObject var store: OrbitIosStore

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var breakdown: FfiContextOccupancyBreakdown? = nil
    @State private var breakdownHostId: String? = nil
    @State private var breakdownAgentId: String? = nil
    @State private var loadFailed: Bool = false
    @State private var isPopoverPresented: Bool = false
    @State private var isCompacting: Bool = false
    @State private var requestGeneration: UInt64 = 0

    private var activeScopeId: String {
        guard !store.isDraftNewSession,
              !store.isActiveAgentPersonalAgent,
              let hid = store.selectedHostId, !hid.isEmpty,
              let aid = store.selectedAgentId, !aid.isEmpty,
              !aid.hasPrefix("opt_") else {
            return ""
        }
        return "\(hid)::\(aid)"
    }

    private var refreshTriggerKey: String {
        guard !activeScopeId.isEmpty else { return "" }
        let busyFlag = store.isActiveAgentTurnBusy ? "1" : "0"
        return "\(activeScopeId)|\(store.selectedModel ?? "")|\(busyFlag)"
    }

    private var activeBreakdown: FfiContextOccupancyBreakdown? {
        guard let breakdown,
              breakdownHostId == store.selectedHostId,
              breakdownAgentId == store.selectedAgentId,
              breakdown.contextWindowTokens > 0 else {
            return nil
        }
        return breakdown
    }

    private var clampedPercent: Double {
        guard let occ = activeBreakdown, occ.occupancyPercent.isFinite else { return 0 }
        return min(100.0, max(0.0, occ.occupancyPercent))
    }

    private var roundedPercent: Int {
        Int(clampedPercent.rounded())
    }

    private var level: OrbitContextOccupancyLevel {
        guard let occ = activeBreakdown else { return .normal }
        switch occ.level {
        case .critical: return .critical
        case .warning: return .warning
        case .normal: return .normal
        }
    }

    private var toneForeground: Color {
        switch level {
        case .critical:
            return palette.danger
        case .warning:
            return palette.warning
        case .normal:
            return isPopoverPresented ? palette.fgPrimary : palette.fgMuted
        }
    }

    private var tonePillBackground: Color {
        switch level {
        case .critical:
            return palette.danger.opacity(0.14)
        case .warning:
            return palette.warning.opacity(0.14)
        case .normal:
            return isPopoverPresented ? palette.activeRowFill : palette.subtleFill
        }
    }

    var body: some View {
        Group {
            if !activeScopeId.isEmpty {
                if let occ = activeBreakdown {
                    occupancyPillButton(for: occ)
                } else if loadFailed {
                    loadFailedButton
                }
            }
        }
        .onChange(of: activeScopeId) { nextScope in
            if nextScope.isEmpty {
                requestGeneration &+= 1
            }
            breakdown = nil
            breakdownHostId = nil
            breakdownAgentId = nil
            loadFailed = false
            isPopoverPresented = false
            isCompacting = false
        }
        .task(id: refreshTriggerKey) {
            guard !refreshTriggerKey.isEmpty else { return }
            await performFetch()
        }
        .task(id: (store.isActiveAgentTurnBusy && !activeScopeId.isEmpty) ? activeScopeId : "") {
            guard store.isActiveAgentTurnBusy, !activeScopeId.isEmpty else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: Self.runningPollIntervalNs)
                } catch {
                    break
                }
                guard !Task.isCancelled, store.isActiveAgentTurnBusy, !activeScopeId.isEmpty else {
                    break
                }
                await performFetch()
            }
        }
    }

    // MARK: - Trigger Pill (32pt visual height inside 44pt touch target)

    private func occupancyPillButton(for occ: FfiContextOccupancyBreakdown) -> some View {
        let fraction = CGFloat(clampedPercent / 100.0)
        return Button {
            store.composerState.requestBlur()
            store.hapticLight()
            isPopoverPresented.toggle()
            if isPopoverPresented {
                triggerFetch()
            }
        } label: {
            HStack(spacing: 4) {
                ZStack {
                    Circle()
                        .stroke(toneForeground.opacity(0.22), lineWidth: 1.75)
                    Circle()
                        .trim(from: 0, to: max(0.02, fraction))
                        .stroke(
                            toneForeground,
                            style: StrokeStyle(lineWidth: 1.75, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .animation(reduceMotion ? nil : OrbitMotion.ui, value: fraction)
                }
                .frame(width: 13.5, height: 13.5)

                Text("\(roundedPercent)%")
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(toneForeground)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(tonePillBackground, in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Context window %d%% used", roundedPercent))
        .orbitCompactPopover(
            isPresented: $isPopoverPresented,
            arrowEdge: .bottom,
            palette: palette
        ) {
            breakdownPopoverContent(for: occ)
        }
    }

    private var loadFailedButton: some View {
        Button {
            store.composerState.requestBlur()
            store.hapticLight()
            isPopoverPresented.toggle()
            if isPopoverPresented {
                triggerFetch()
            }
        } label: {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 32, height: 32)
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.tr("Couldn't load context usage"))
        .orbitCompactPopover(
            isPresented: $isPopoverPresented,
            arrowEdge: .bottom,
            palette: palette
        ) {
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                Text(OrbitL10n.tr("Couldn't load context usage"))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgSecondary)

                Button {
                    loadFailed = false
                    triggerFetch()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                        Text(OrbitL10n.tr("Retry"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .background(palette.subtleFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
            }
            .padding(OrbitSpacing.md)
            .frame(width: 228)
        }
    }

    // MARK: - Breakdown Popover Content

    private func breakdownPopoverContent(for occ: FfiContextOccupancyBreakdown) -> some View {
        let visibleSegments = occ.segments.filter { $0.category != "free" && $0.tokens > 0 }
        let remainingTokens = occ.contextWindowTokens > occ.totalUsedTokens
            ? (occ.contextWindowTokens - occ.totalUsedTokens)
            : 0
        let formattedPercent: String = {
            if clampedPercent >= 10 || clampedPercent == 0 {
                return "\(roundedPercent)%"
            }
            return String(format: "%.1f%%", clampedPercent)
        }()
        let headerPercentColor: Color = {
            switch level {
            case .critical: return palette.danger
            case .warning: return palette.warning
            case .normal: return palette.fgPrimary
            }
        }()

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm + 2) {
            // Header row
            HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.sm) {
                Text(OrbitL10n.tr("Context window"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(formattedPercent)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced).monospacedDigit())
                    .foregroundStyle(headerPercentColor)
                    .fixedSize()
            }

            // Stacked multi-segment progress bar + token scale
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geo in
                    let totalWidth = max(1, geo.size.width)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.recessed)

                        if !visibleSegments.isEmpty {
                            HStack(spacing: 1.5) {
                                ForEach(visibleSegments, id: \.self) { seg in
                                    let segFraction = max(0.01, min(1.0, seg.percent / 100.0))
                                    Rectangle()
                                        .fill(segmentTint(for: seg.category))
                                        .frame(width: max(2, totalWidth * CGFloat(segFraction)))
                                }
                            }
                            .frame(maxWidth: totalWidth, alignment: .leading)
                            .clipShape(Capsule())
                        } else {
                            Capsule()
                                .fill(headerPercentColor)
                                .frame(width: max(2, totalWidth * CGFloat(clampedPercent / 100.0)))
                        }
                    }
                }
                .frame(height: 5)

                HStack(spacing: OrbitSpacing.xs) {
                    Text("\(OrbitContextOccupancyFormatter.formatCompactTokens(occ.totalUsedTokens)) / \(OrbitContextOccupancyFormatter.formatCompactTokens(occ.contextWindowTokens))")
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced).monospacedDigit())
                        .foregroundStyle(palette.fgMuted)

                    Spacer(minLength: 4)

                    Text(OrbitL10n.fmt("%@ left", OrbitContextOccupancyFormatter.formatCompactTokens(remainingTokens)))
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced).monospacedDigit())
                        .foregroundStyle(palette.fgMuted)
                }
            }

            // Per-segment breakdown list with proportional mini-bars
            if !visibleSegments.isEmpty {
                OrbitHairline()

                VStack(alignment: .leading, spacing: 7) {
                    ForEach(visibleSegments, id: \.self) { seg in
                        segmentRow(for: seg)
                    }
                }
            }

            OrbitHairline()

            // One-tap Compact Context CTA
            compactContextButton
        }
        .padding(OrbitSpacing.md)
        .frame(width: 268)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(OrbitL10n.tr("Context window usage"))
    }

    private func segmentRow(for seg: FfiContextSegment) -> some View {
        let segPctLabel = seg.percent >= 1.0 ? "\(Int(seg.percent.rounded()))%" : "<1%"
        let clampedSegFraction = CGFloat(min(1.0, max(0.0, seg.percent / 100.0)))

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(segmentTint(for: seg.category))
                    .frame(width: 6, height: 6)

                Text(OrbitContextOccupancyFormatter.localizedSegmentLabel(category: seg.category, fallbackLabel: seg.label))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Text(OrbitContextOccupancyFormatter.formatCompactTokens(seg.tokens))
                    .font(.system(size: 11, weight: .regular, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)

                Text(segPctLabel)
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgFaint)
                    .frame(width: 30, alignment: .trailing)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.recessed)
                    Capsule()
                        .fill(segmentTint(for: seg.category))
                        .frame(width: max(2, geo.size.width * clampedSegFraction))
                }
            }
            .frame(height: 2.5)
        }
    }

    private var compactContextButton: some View {
        let bgColor: Color = {
            switch level {
            case .critical: return palette.danger
            case .warning: return palette.warning.opacity(0.16)
            case .normal: return palette.subtleFill
            }
        }()
        let fgColor: Color = {
            switch level {
            case .critical: return Color.white
            case .warning: return palette.warning
            case .normal: return palette.fgPrimary
            }
        }()

        return Button {
            triggerCompactContext()
        } label: {
            HStack(spacing: 6) {
                if isCompacting {
                    OrbitSpinnerRingView(color: fgColor, size: 12)
                } else {
                    Image(systemName: "rectangle.compress.vertical")
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(isCompacting ? OrbitL10n.tr("Compacting…") : OrbitL10n.tr("Compact Context"))
                    .font(OrbitTypography.meta(.semibold))
            }
            .foregroundStyle(fgColor)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(bgColor, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        level == .critical ? Color.clear : palette.hairline,
                        lineWidth: 0.75
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isCompacting)
    }

    private func segmentTint(for category: String) -> Color {
        let baseOpacity = OrbitContextOccupancyFormatter.segmentOpacity(for: category)
        switch level {
        case .critical:
            return palette.danger.opacity(max(0.28, baseOpacity))
        case .warning:
            return palette.warning.opacity(max(0.28, baseOpacity))
        case .normal:
            return palette.fgPrimary.opacity(baseOpacity)
        }
    }

    // MARK: - Scoped Async Bridge Calls

    private func triggerFetch() {
        Task { @MainActor in
            await performFetch()
        }
    }

    private func performFetch() async {
        guard !store.isDraftNewSession,
              !store.isActiveAgentPersonalAgent,
              let hid = store.selectedHostId, !hid.isEmpty,
              let aid = store.selectedAgentId, !aid.isEmpty,
              !aid.hasPrefix("opt_") else {
            return
        }
        requestGeneration &+= 1
        let capturedGen = requestGeneration

        let outcome = await store.fetchContextOccupancy(hostId: hid, agentId: aid)
        guard !Task.isCancelled,
              requestGeneration == capturedGen,
              store.selectedHostId == hid,
              store.selectedAgentId == aid else {
            return
        }
        switch outcome {
        case let .success(next):
            guard next.agentId == aid else { return }
            breakdown = next
            breakdownHostId = hid
            breakdownAgentId = aid
            loadFailed = false
        case .stale:
            break
        case .failure:
            if breakdown == nil {
                loadFailed = true
            }
        }
    }

    private func triggerCompactContext() {
        guard !isCompacting,
              let hid = store.selectedHostId, !hid.isEmpty,
              let aid = store.selectedAgentId, !aid.isEmpty else {
            return
        }
        isCompacting = true
        store.hapticMedium()

        Task { @MainActor in
            let outcome = await store.compactAgentContextScoped(hostId: hid, agentId: aid)
            guard store.selectedHostId == hid && store.selectedAgentId == aid else {
                isCompacting = false
                return
            }
            isCompacting = false
            switch outcome {
            case .success:
                isPopoverPresented = false
                store.hapticSuccess()
                store.showToast(OrbitL10n.tr("Compacting context…"))
                store.reloadAgentStage(hostId: hid, agentId: aid)
                triggerFetch()
            case .stale:
                break
            case let .failure(msg):
                store.hapticWarning()
                store.showToast(msg, isWarning: true)
            }
        }
    }
}
