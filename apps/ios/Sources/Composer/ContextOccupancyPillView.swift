import SwiftUI

// MARK: - Context Occupancy Thresholds & Formatting (H-29 / Parity-6)

public enum OrbitContextOccupancyLevel: Equatable, Sendable {
    case normal
    case warning
    case critical

    /// Warning (amber) at >= 70%, critical (danger red) at >= 90%, evaluated on raw float percent.
    public static let warningThreshold: Double = OrbitContextOccupancyLogic.warningThreshold
    public static let criticalThreshold: Double = OrbitContextOccupancyLogic.criticalThreshold

    public static func resolve(rawPercent: Double) -> OrbitContextOccupancyLevel {
        switch OrbitContextOccupancyLogic.tier(forPercent: rawPercent) {
        case .critical: return .critical
        case .warning: return .warning
        case .normal: return .normal
        }
    }
}

public enum OrbitContextOccupancyFormatter {
    public static func formatCompactTokens(_ tokens: UInt64) -> String {
        OrbitContextOccupancyLogic.formatTokenCount(tokens)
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
            return 0.26
        default:
            return 0.36
        }
    }
}

// MARK: - Header More Menu Label (Parity-6 — Zero Header Badge Dot)

/// Concise native `Menu` button label for the `•••` header menu's top Context Window section.
/// Applies semantic warning/critical palette tinting solely inside the menu icon when occupancy
/// crosses 70% / 90%; never adds a badge dot to the header `•••` trigger button.
struct OrbitContextOccupancyMenuLabel: View {
    let breakdown: FfiContextOccupancyBreakdown?

    @Environment(\.orbitPalette) private var palette

    private var validBreakdown: FfiContextOccupancyBreakdown? {
        guard let breakdown, breakdown.contextWindowTokens > 0 else { return nil }
        return breakdown
    }

    @ViewBuilder
    var body: some View {
        if let occ = validBreakdown {
            let percent = OrbitContextOccupancyLogic.clampedPercent(occ.occupancyPercent)
            let usedText = OrbitContextOccupancyLogic.formatTokenCount(occ.totalUsedTokens)
            let totalText = OrbitContextOccupancyLogic.formatTokenCount(occ.contextWindowTokens)
            let tier = OrbitContextOccupancyLogic.tier(forPercent: occ.occupancyPercent)
            let symbol = OrbitContextOccupancyLogic.symbolName(forPercent: occ.occupancyPercent)

            Text("\(OrbitL10n.tr("Context Window")) · \(percent)%")
                .monospacedDigit()
            Text("\(usedText) / \(totalText)")
                .monospacedDigit()
            menuGaugeIcon(systemName: symbol, tier: tier)
        } else {
            Label(OrbitL10n.tr("Context Window"), systemImage: "gauge")
        }
    }

    @ViewBuilder
    private func menuGaugeIcon(systemName: String, tier: OrbitOccupancyTier) -> some View {
        switch tier {
        case .critical:
            Image(systemName: systemName)
                .symbolRenderingMode(.palette)
                .foregroundStyle(palette.danger, palette.danger)
        case .warning:
            Image(systemName: systemName)
                .symbolRenderingMode(.palette)
                .foregroundStyle(palette.warning, palette.warning)
        case .normal:
            Image(systemName: systemName)
        }
    }
}

// MARK: - Native Context Occupancy Detail Sheet (Parity-6 — Strictly On-Demand, Zero Polling)

private struct IndexedContextSegment: Identifiable {
    let id: String
    let category: String
    let label: String
    let tokens: UInt64
    let safePercent: Double
    let isFree: Bool
}

/// Native `.insetGrouped` detail sheet displaying context window occupancy, model name,
/// per-category token breakdown (including Free space), and one-tap Compact Context.
/// Fetches strictly on-demand (sheet open, pull-to-refresh, Refresh button, post-compact)
/// with zero background polling timers and automatic task cancellation on dismiss.
struct ContextOccupancyDetailSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var localBreakdown: FfiContextOccupancyBreakdown? = nil
    @State private var localScopeKey: String = ""
    @State private var isLoading: Bool = false
    @State private var loadError: String? = nil
    @State private var isCompacting: Bool = false
    @State private var requestGeneration: UInt64 = 0
    @State private var compactGeneration: UInt64 = 0
    @State private var manualFetchTask: Task<Void, Never>? = nil
    @State private var compactTask: Task<Void, Never>? = nil

    private var activeScope: (hostId: String, agentId: String)? {
        guard !store.isDraftNewSession,
              !store.isActiveAgentPersonalAgent,
              let hid = store.selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty,
              let aid = store.selectedAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !aid.isEmpty,
              !aid.hasPrefix("opt_") else {
            return nil
        }
        return (hid, aid)
    }

    private var scopeKey: String {
        guard let scope = activeScope else { return "" }
        return "\(scope.hostId)::\(scope.agentId)"
    }

    private var activeBreakdown: FfiContextOccupancyBreakdown? {
        guard let scope = activeScope else { return nil }
        if let local = localBreakdown,
           localScopeKey == scopeKey,
           local.contextWindowTokens > 0,
           local.agentId.isEmpty || local.agentId == scope.agentId {
            return local
        }
        if let cached = store.activeContextOccupancy,
           cached.contextWindowTokens > 0,
           cached.agentId.isEmpty || cached.agentId == scope.agentId {
            return cached
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            List {
                if let occ = activeBreakdown {
                    summarySection(for: occ)
                    breakdownSection(for: occ)
                    actionsSection(for: occ)
                } else {
                    emptyOrLoadingSection
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .refreshable {
                guard let scope = activeScope else { return }
                await performFetch(
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    showToastOnError: true
                )
            }
            .navigationTitle(OrbitL10n.tr("Context Window"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        triggerManualRefresh()
                    } label: {
                        if isLoading {
                            OrbitSpinnerRingView(color: palette.fgSecondary, size: 15)
                                .frame(width: 20, height: 20)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .disabled(activeScope == nil || isLoading || isCompacting)
                    .accessibilityLabel(OrbitL10n.tr("Refresh"))
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
        }
        .environment(\.orbitPalette, palette)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onDisappear {
            cancelInFlightTasks()
            isLoading = false
            isCompacting = false
        }
        .task(id: scopeKey) {
            cancelInFlightTasks()
            isCompacting = false
            loadError = nil
            guard let scope = activeScope else {
                localBreakdown = nil
                localScopeKey = ""
                isLoading = false
                return
            }
            if localScopeKey != scopeKey {
                localBreakdown = nil
                localScopeKey = ""
            }
            // Strictly one-shot on-demand fetch; auto-cancelled on sheet dismiss or scope change.
            await performFetch(
                hostId: scope.hostId,
                agentId: scope.agentId,
                showToastOnError: false
            )
        }
    }

    // MARK: - Summary Section

    private func summarySection(for occ: FfiContextOccupancyBreakdown) -> some View {
        let tier = OrbitContextOccupancyLogic.tier(forPercent: occ.occupancyPercent)
        let safePercent = Self.sanitizePercent(occ.occupancyPercent)
        let roundedPercent = OrbitContextOccupancyLogic.clampedPercent(occ.occupancyPercent)
        let usedSegments = Self.buildUsedSegments(from: occ.segments)
        let remainingTokens = occ.contextWindowTokens > occ.totalUsedTokens
            ? (occ.contextWindowTokens - occ.totalUsedTokens)
            : 0
        let formattedPercent: String = {
            if safePercent > 0 && safePercent < 10 {
                return String(format: "%.1f%%", locale: Self.posixLocale, safePercent)
            }
            return "\(roundedPercent)%"
        }()
        let modelName = resolvedModelName(for: occ)
        let usedText = OrbitContextOccupancyLogic.formatTokenCount(occ.totalUsedTokens)
        let totalText = OrbitContextOccupancyLogic.formatTokenCount(occ.contextWindowTokens)
        let remainingText = OrbitContextOccupancyLogic.formatTokenCount(remainingTokens)

        return Section {
            VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.sm) {
                    Text(formattedPercent)
                        .font(.system(size: 28, weight: .semibold, design: .default).monospacedDigit())
                        .foregroundStyle(headlineColor(for: tier))
                        .lineLimit(1)
                        .fixedSize()

                    Spacer(minLength: OrbitSpacing.sm)

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(usedText) / \(totalText)")
                            .font(OrbitTypography.code(.medium).monospacedDigit())
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .fixedSize()

                        Text(OrbitL10n.fmt("%@ left", remainingText))
                            .font(OrbitTypography.meta(.regular).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }

                stackedProgressBar(
                    segments: usedSegments,
                    totalSafePercent: safePercent,
                    tier: tier
                )
            }
            .padding(.vertical, OrbitSpacing.sm)
            .listRowBackground(palette.elevated)
            .listRowSeparatorTint(palette.hairline)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(OrbitL10n.fmt("Context window %d%% used", roundedPercent))
            .accessibilityValue("\(usedText) / \(totalText), \(OrbitL10n.fmt("%@ left", remainingText))")

            if !modelName.isEmpty {
                HStack(spacing: OrbitSpacing.md) {
                    Text(OrbitL10n.tr("Model"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)

                    Spacer(minLength: OrbitSpacing.sm)

                    Text(modelName)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.vertical, OrbitSpacing.xs)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)
                .accessibilityElement(children: .combine)
            }
        } footer: {
            if let hint = statusHint(for: tier) {
                Text(hint)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(tier == .critical ? palette.danger : palette.warning)
                    .padding(.top, OrbitSpacing.xs)
            }
        }
    }

    private func stackedProgressBar(
        segments: [IndexedContextSegment],
        totalSafePercent: Double,
        tier: OrbitOccupancyTier
    ) -> some View {
        let barSegments = segments.filter { $0.tokens > 0 && $0.safePercent > 0 }
        let gap: CGFloat = 1.5

        return GeometryReader { geo in
            let totalWidth = max(1, geo.size.width)
            let widths = Self.normalizedSegmentWidths(
                percents: barSegments.map(\.safePercent),
                totalWidth: totalWidth,
                gap: gap
            )

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.recessed)

                if !barSegments.isEmpty, widths.count == barSegments.count {
                    HStack(spacing: gap) {
                        ForEach(Array(barSegments.enumerated()), id: \.element.id) { index, seg in
                            let width = widths[index]
                            if width > 0 {
                                Rectangle()
                                    .fill(segmentTint(for: seg.category, tier: tier))
                                    .frame(width: width)
                            }
                        }
                    }
                    .frame(maxWidth: totalWidth, alignment: .leading)
                    .clipShape(Capsule())
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                        value: totalSafePercent
                    )
                } else if totalSafePercent > 0 {
                    Capsule()
                        .fill(barTint(for: tier))
                        .frame(width: min(totalWidth, max(2, totalWidth * CGFloat(totalSafePercent / 100.0))))
                        .animation(
                            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                            value: totalSafePercent
                        )
                }
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    // MARK: - Breakdown Section

    @ViewBuilder
    private func breakdownSection(for occ: FfiContextOccupancyBreakdown) -> some View {
        let tier = OrbitContextOccupancyLogic.tier(forPercent: occ.occupancyPercent)
        let rows = Self.buildDisplaySegments(for: occ)

        if !rows.isEmpty {
            Section {
                ForEach(rows) { seg in
                    segmentRow(for: seg, tier: tier)
                        .listRowBackground(palette.elevated)
                        .listRowSeparatorTint(palette.hairline)
                }
            } header: {
                Text(OrbitL10n.tr("Breakdown"))
            }
        }
    }

    private func segmentRow(for seg: IndexedContextSegment, tier: OrbitOccupancyTier) -> some View {
        let segPctLabel: String = {
            if seg.tokens == 0 && seg.safePercent <= 0 {
                return "0%"
            }
            if seg.safePercent >= 1.0 {
                return "\(Int(seg.safePercent.rounded()))%"
            }
            return "<1%"
        }()
        let clampedFraction = CGFloat(min(1.0, max(0.0, seg.safePercent / 100.0)))
        let localizedLabel = OrbitContextOccupancyFormatter.localizedSegmentLabel(
            category: seg.category,
            fallbackLabel: seg.label
        )
        let tokenText = OrbitContextOccupancyLogic.formatTokenCount(seg.tokens)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: OrbitSpacing.sm) {
                if seg.isFree {
                    Circle()
                        .fill(palette.recessed)
                        .overlay(Circle().strokeBorder(palette.borderStrong, lineWidth: 1))
                        .frame(width: 8, height: 8)
                } else {
                    Circle()
                        .fill(segmentTint(for: seg.category, tier: tier))
                        .frame(width: 8, height: 8)
                }

                Text(localizedLabel)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(seg.isFree ? palette.fgSecondary : palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: OrbitSpacing.xs)

                Text(tokenText)
                    .font(OrbitTypography.code(.regular).monospacedDigit())
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .fixedSize()

                Text(segPctLabel)
                    .font(OrbitTypography.code(.medium).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .frame(minWidth: 38, alignment: .trailing)
            }

            GeometryReader { geo in
                let totalWidth = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.recessed)

                    if clampedFraction > 0 {
                        Capsule()
                            .fill(seg.isFree ? palette.borderDefault : segmentTint(for: seg.category, tier: tier))
                            .frame(width: min(totalWidth, max(2, totalWidth * clampedFraction)))
                    }
                }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(localizedLabel)
        .accessibilityValue("\(tokenText), \(segPctLabel)")
    }

    // MARK: - Actions Section

    private func actionsSection(for occ: FfiContextOccupancyBreakdown) -> some View {
        let tier = OrbitContextOccupancyLogic.tier(forPercent: occ.occupancyPercent)
        let actionColor = barTint(for: tier)
        let isDisabled = isCompacting || activeScope == nil

        return Section {
            Button {
                triggerCompactContext()
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    if isCompacting {
                        OrbitSpinnerRingView(color: actionColor, size: 14)
                    } else {
                        Image(systemName: "rectangle.compress.vertical")
                            .font(OrbitTypography.iconSmall)
                    }

                    Text(isCompacting ? OrbitL10n.tr("Compacting…") : OrbitL10n.tr("Compact Context"))
                        .font(OrbitTypography.body(.medium))

                    Spacer(minLength: 0)
                }
                .foregroundStyle(actionColor)
                .opacity(isDisabled && !isCompacting ? 0.5 : 1.0)
                .padding(.vertical, 6)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
            }
            .disabled(isDisabled)
            .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
            .listRowBackground(palette.elevated)
            .listRowSeparatorTint(palette.hairline)
        }
    }

    // MARK: - Empty / Loading / Error State

    private var emptyOrLoadingSection: some View {
        Section {
            if activeScope == nil {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "gauge")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)

                    Text(OrbitL10n.tr("No active session"))
                        .font(OrbitTypography.body(.medium))
                        .foregroundStyle(palette.fgPrimary)

                    Text(OrbitL10n.tr("Select an active session to inspect context window usage."))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, OrbitSpacing.xl)
                .listRowBackground(palette.elevated)
            } else if isLoading {
                HStack(spacing: OrbitSpacing.sm) {
                    Spacer(minLength: 0)
                    ProgressView()
                    Text(OrbitL10n.tr("Loading…"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, OrbitSpacing.xl)
                .listRowBackground(palette.elevated)
            } else if let loadError {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)

                    Text(OrbitL10n.tr("Couldn't load context usage"))
                        .font(OrbitTypography.body(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)

                    if !loadError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(loadError)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, OrbitSpacing.lg)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)

                Button {
                    triggerManualRefresh()
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "arrow.clockwise")
                            .font(OrbitTypography.iconSmall)
                        Text(OrbitL10n.tr("Retry"))
                            .font(OrbitTypography.body(.medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(palette.primary)
                    .padding(.vertical, 6)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
                .listRowBackground(palette.elevated)
            } else {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "gauge")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)

                    Text(OrbitL10n.tr("No context window data available"))
                        .font(OrbitTypography.body(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, OrbitSpacing.lg)
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)

                Button {
                    triggerManualRefresh()
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "arrow.clockwise")
                            .font(OrbitTypography.iconSmall)
                        Text(OrbitL10n.tr("Refresh"))
                            .font(OrbitTypography.body(.medium))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(palette.primary)
                    .padding(.vertical, 6)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
                .listRowBackground(palette.elevated)
            }
        }
    }

    // MARK: - Semantic Tones & Copy

    private func barTint(for tier: OrbitOccupancyTier) -> Color {
        switch tier {
        case .critical: return palette.danger
        case .warning: return palette.warning
        case .normal: return palette.primary
        }
    }

    private func headlineColor(for tier: OrbitOccupancyTier) -> Color {
        switch tier {
        case .critical: return palette.danger
        case .warning: return palette.warning
        case .normal: return palette.fgPrimary
        }
    }

    private func segmentTint(for category: String, tier: OrbitOccupancyTier) -> Color {
        let baseOpacity = OrbitContextOccupancyFormatter.segmentOpacity(for: category)
        switch tier {
        case .critical:
            return palette.danger.opacity(max(0.32, baseOpacity))
        case .warning:
            return palette.warning.opacity(max(0.32, baseOpacity))
        case .normal:
            return palette.primary.opacity(baseOpacity)
        }
    }

    private func statusHint(for tier: OrbitOccupancyTier) -> String? {
        switch tier {
        case .critical:
            return OrbitL10n.tr("Context window is nearly full. Compact context to continue smoothly.")
        case .warning:
            return OrbitL10n.tr("Context window is getting full. Consider compacting to keep responses focused.")
        case .normal:
            return nil
        }
    }

    private func resolvedModelName(for occ: FfiContextOccupancyBreakdown) -> String {
        let fromBreakdown = occ.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromBreakdown.isEmpty {
            return fromBreakdown
        }
        return (store.selectedModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Segment Sanitization & Overflow-Safe Bar Geometry

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    private static func sanitizePercent(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return min(100.0, value)
    }

    private static func buildUsedSegments(from segments: [FfiContextSegment]) -> [IndexedContextSegment] {
        segments.enumerated().compactMap { offset, seg in
            guard seg.category != "free", seg.tokens > 0 else { return nil }
            return IndexedContextSegment(
                id: "\(offset)_\(seg.category)_\(seg.label)",
                category: seg.category,
                label: seg.label,
                tokens: seg.tokens,
                safePercent: sanitizePercent(seg.percent),
                isFree: false
            )
        }
    }

    private static func buildDisplaySegments(for occ: FfiContextOccupancyBreakdown) -> [IndexedContextSegment] {
        var rows = buildUsedSegments(from: occ.segments)
        guard !rows.isEmpty else { return [] }

        let windowTokens = occ.contextWindowTokens
        let remainingTokens = windowTokens > occ.totalUsedTokens ? (windowTokens - occ.totalUsedTokens) : 0
        if let explicitFree = occ.segments.enumerated().first(where: { $0.element.category == "free" }) {
            let freeSeg = explicitFree.element
            let rawPct = sanitizePercent(freeSeg.percent)
            let resolvedPct: Double = {
                if rawPct > 0 || freeSeg.tokens == 0 || windowTokens == 0 {
                    return rawPct
                }
                return sanitizePercent((Double(freeSeg.tokens) / Double(windowTokens)) * 100.0)
            }()
            rows.append(
                IndexedContextSegment(
                    id: "\(explicitFree.offset)_free_\(freeSeg.label)",
                    category: "free",
                    label: freeSeg.label,
                    tokens: freeSeg.tokens,
                    safePercent: resolvedPct,
                    isFree: true
                )
            )
        } else if windowTokens > 0 {
            let freePct = sanitizePercent((Double(remainingTokens) / Double(windowTokens)) * 100.0)
            rows.append(
                IndexedContextSegment(
                    id: "free_remaining",
                    category: "free",
                    label: "Free",
                    tokens: remainingTokens,
                    safePercent: freePct,
                    isFree: true
                )
            )
        }
        return rows
    }

    /// Computes non-overflowing segment widths accounting for inter-segment gap spacing,
    /// non-finite percentages (`NaN`/`inf`), over-reported totals (>100%), and `2pt` minimum slivers.
    private static func normalizedSegmentWidths(
        percents: [Double],
        totalWidth: CGFloat,
        gap: CGFloat
    ) -> [CGFloat] {
        guard !percents.isEmpty else { return [] }
        let safeTotal = max(1, totalWidth)
        let gapTotal = CGFloat(max(0, percents.count - 1)) * gap
        let available = max(1, safeTotal - gapTotal)
        let sanitized = percents.map { sanitizePercent($0) }
        let sumPercent = sanitized.reduce(0, +)
        guard sumPercent > 0 else { return Array(repeating: 0, count: percents.count) }

        let scaleDivisor = max(100.0, sumPercent)
        var widths = sanitized.map { pct -> CGFloat in
            guard pct > 0 else { return 0 }
            return max(2.0, available * CGFloat(pct / scaleDivisor))
        }
        let usedSum = widths.reduce(0, +)
        if usedSum > available, usedSum > 0 {
            let shrink = available / usedSum
            widths = widths.map { $0 * shrink }
        }
        return widths
    }

    // MARK: - On-Demand Scoped Async Calls

    private func cancelInFlightTasks() {
        requestGeneration &+= 1
        compactGeneration &+= 1
        manualFetchTask?.cancel()
        manualFetchTask = nil
        compactTask?.cancel()
        compactTask = nil
    }

    private func triggerManualRefresh() {
        guard let scope = activeScope, !isLoading, !isCompacting else { return }
        OrbitHaptics.trigger(.selection)
        manualFetchTask?.cancel()
        manualFetchTask = Task { @MainActor in
            await performFetch(
                hostId: scope.hostId,
                agentId: scope.agentId,
                showToastOnError: true
            )
        }
    }

    private func performFetch(
        hostId: String,
        agentId: String,
        showToastOnError: Bool
    ) async {
        let expectedScope = "\(hostId)::\(agentId)"
        requestGeneration &+= 1
        let capturedGen = requestGeneration
        isLoading = true
        loadError = nil

        defer {
            if requestGeneration == capturedGen {
                isLoading = false
            }
        }

        let outcome = await store.fetchContextOccupancy(hostId: hostId, agentId: agentId)
        guard !Task.isCancelled,
              requestGeneration == capturedGen,
              scopeKey == expectedScope else {
            return
        }

        switch outcome {
        case let .success(next):
            guard next.agentId.isEmpty || next.agentId == agentId else { return }
            localBreakdown = next
            localScopeKey = expectedScope
            loadError = nil
        case .stale:
            break
        case let .failure(message):
            if activeBreakdown == nil {
                loadError = message
            } else if showToastOnError {
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    private func triggerCompactContext() {
        guard !isCompacting, let scope = activeScope else { return }
        let targetHostId = scope.hostId
        let targetAgentId = scope.agentId
        let expectedScope = "\(targetHostId)::\(targetAgentId)"

        compactGeneration &+= 1
        let capturedGen = compactGeneration
        isCompacting = true
        OrbitHaptics.trigger(.action)

        compactTask?.cancel()
        compactTask = Task { @MainActor in
            defer {
                if compactGeneration == capturedGen {
                    isCompacting = false
                }
            }

            let outcome = await store.compactAgentContextScoped(
                hostId: targetHostId,
                agentId: targetAgentId
            )
            guard !Task.isCancelled,
                  compactGeneration == capturedGen,
                  scopeKey == expectedScope else {
                return
            }

            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Compacting context…"))
                store.reloadAgentStage(hostId: targetHostId, agentId: targetAgentId)
                await performFetch(
                    hostId: targetHostId,
                    agentId: targetAgentId,
                    showToastOnError: false
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }
}
