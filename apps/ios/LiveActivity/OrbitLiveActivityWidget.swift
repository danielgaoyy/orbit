import SwiftUI
import WidgetKit
#if canImport(ActivityKit)
import ActivityKit
#endif

#if canImport(ActivityKit)
/// Adaptive semantic color tokens mirroring `OrbitPalette` (light/dark OKLCH 258° axis)
/// plus dimmed Always-On Display support, self-contained for `OrbitLiveActivityExtension`.
@available(iOS 16.2, *)
private struct OrbitActivityPalette {
    let direct: Color
    let warning: Color
    let danger: Color
    let fgPrimary: Color
    let fgSecondary: Color
    let fgMuted: Color
    let activePillFillOpacity: Double
    let idlePillFillOpacity: Double

    /// Dynamic Island always renders over the hardware black bezel.
    static let dynamicIsland = OrbitActivityPalette.resolve(colorScheme: .dark, isLuminanceReduced: false)

    static func resolve(colorScheme: ColorScheme, isLuminanceReduced: Bool) -> OrbitActivityPalette {
        let isDark = colorScheme == .dark
        let baseDirect = isDark
            ? Color(red: 62.0 / 255.0, green: 213.0 / 255.0, blue: 152.0 / 255.0)  // #3ED598
            : Color(red: 15.0 / 255.0, green: 123.0 / 255.0, blue: 85.0 / 255.0)   // #0F7B55
        let baseWarning = isDark
            ? Color(red: 245.0 / 255.0, green: 183.0 / 255.0, blue: 73.0 / 255.0)  // #F5B749
            : Color(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0)    // #B45309
        let baseDanger = isDark
            ? Color(red: 248.0 / 255.0, green: 113.0 / 255.0, blue: 113.0 / 255.0) // #F87171
            : Color(red: 200.0 / 255.0, green: 40.0 / 255.0, blue: 59.0 / 255.0)   // #C8283B
        let baseFgPrimary = isDark
            ? Color(red: 241.0 / 255.0, green: 242.0 / 255.0, blue: 247.0 / 255.0) // #F1F2F7
            : Color(red: 20.0 / 255.0, green: 22.0 / 255.0, blue: 29.0 / 255.0)    // #14161D
        let baseFgSecondary = isDark
            ? Color(red: 178.0 / 255.0, green: 182.0 / 255.0, blue: 199.0 / 255.0) // #B2B6C7
            : Color(red: 74.0 / 255.0, green: 80.0 / 255.0, blue: 96.0 / 255.0)    // #4A5060
        let baseFgMuted = isDark
            ? Color(red: 131.0 / 255.0, green: 136.0 / 255.0, blue: 156.0 / 255.0) // #83889C
            : Color(red: 110.0 / 255.0, green: 116.0 / 255.0, blue: 135.0 / 255.0) // #6E7487

        if isLuminanceReduced {
            return OrbitActivityPalette(
                direct: baseDirect.opacity(0.68),
                warning: baseWarning.opacity(0.68),
                danger: baseDanger.opacity(0.68),
                fgPrimary: baseFgPrimary.opacity(0.78),
                fgSecondary: baseFgSecondary.opacity(0.62),
                fgMuted: baseFgMuted.opacity(0.54),
                activePillFillOpacity: 0.08,
                idlePillFillOpacity: 0.07
            )
        }

        return OrbitActivityPalette(
            direct: baseDirect,
            warning: baseWarning,
            danger: baseDanger,
            fgPrimary: baseFgPrimary,
            fgSecondary: baseFgSecondary,
            fgMuted: baseFgMuted,
            activePillFillOpacity: isDark ? 0.16 : 0.12,
            idlePillFillOpacity: isDark ? 0.14 : 0.10
        )
    }

    func accentColor(for state: OrbitAgentActivityAttributes.ContentState) -> Color {
        if state.needsAttention {
            return warning
        }
        if state.isError {
            return danger
        }
        if state.isRunning {
            return direct
        }
        return fgMuted
    }
}

@available(iOS 16.2, *)
private enum OrbitLiveActivityCopy {
    static let timerMaxWidth: CGFloat = 58

    static func decisionBadgeText(count: Int) -> String {
        let normalized = max(1, count)
        if normalized == 1 {
            return NSLocalizedString("1 Decision", comment: "")
        }
        return String(format: NSLocalizedString("%d Decisions", comment: ""), normalized)
    }

    static func decisionAccessibilityLabel(count: Int) -> String {
        let normalized = max(1, count)
        if normalized == 1 {
            return NSLocalizedString("Decision waiting", comment: "")
        }
        return String(format: NSLocalizedString("%d decisions waiting", comment: ""), normalized)
    }

    static func statusAccessibilityLabel(for state: OrbitAgentActivityAttributes.ContentState) -> String {
        if state.needsAttention {
            return decisionAccessibilityLabel(count: state.pendingDecisionCount)
        }
        if !state.statusLabel.isEmpty {
            return state.statusLabel
        }
        if state.isError {
            return NSLocalizedString("Error", comment: "")
        }
        if state.isRunning {
            return NSLocalizedString("Running", comment: "")
        }
        return NSLocalizedString("Completed", comment: "")
    }

    static func widgetURL(for state: OrbitAgentActivityAttributes.ContentState) -> URL? {
        if let url = URL(string: state.deepLink), url.scheme?.lowercased() == "orbit" {
            return url
        }
        return URL(string: OrbitAgentActivityAttributes.ContentState.deepLink(hostId: state.hostId, agentId: state.agentId))
    }
}

private extension View {
    @ViewBuilder
    func orbitNumericTextTransition(count: Int) -> some View {
        if #available(iOS 17.0, *) {
            self.contentTransition(.numericText(value: Double(count)))
        } else {
            self.contentTransition(.numericText())
        }
    }

    @ViewBuilder
    func orbitTimerTextTransition() -> some View {
        self.contentTransition(.numericText(countsDown: false))
    }
}

@available(iOS 16.2, *)
struct OrbitLiveActivityWidget: Widget {
    private let islandPalette = OrbitActivityPalette.dynamicIsland

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: OrbitAgentActivityAttributes.self) { context in
            OrbitLockScreenActivityView(context: context)
                .activitySystemActionForegroundColor(.primary)
                .widgetURL(OrbitLiveActivityCopy.widgetURL(for: context.state))
        } dynamicIsland: { context in
            let accent = islandPalette.accentColor(for: context.state)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        statusIndicatorDot(color: accent, size: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(context.state.agentTitle)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(islandPalette.fgPrimary)
                                .lineLimit(1)
                            if !context.state.hostName.isEmpty {
                                Text(context.state.hostName)
                                    .font(.caption2)
                                    .foregroundStyle(islandPalette.fgSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                    .padding(.leading, 2)
                    .accessibilityElement(children: .combine)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    statusPill(for: context.state, accent: accent)
                        .padding(.trailing, 2)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(context.state.body.isEmpty ? context.state.statusLabel : context.state.body)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(islandPalette.fgSecondary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if context.state.isRunning {
                            Text(context.attributes.startedAt, style: .timer)
                                .font(.caption2.weight(.medium).monospaced())
                                .monospacedDigit()
                                .orbitTimerTextTransition()
                                .multilineTextAlignment(.trailing)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .frame(maxWidth: OrbitLiveActivityCopy.timerMaxWidth, alignment: .trailing)
                                .foregroundStyle(islandPalette.fgMuted)
                        }
                    }
                    .padding(.top, 4)
                    .padding(.horizontal, 2)
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    statusIndicatorDot(color: accent, size: 7)
                    Text(context.state.hostName.isEmpty ? context.state.agentTitle : context.state.hostName)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(islandPalette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 62, alignment: .leading)
                }
                .dynamicTypeSize(...DynamicTypeSize.large)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    context.state.hostName.isEmpty
                        ? context.state.agentTitle
                        : "\(context.state.agentTitle), \(context.state.hostName)"
                )
            } compactTrailing: {
                Group {
                    if context.state.needsAttention {
                        let count = max(1, context.state.pendingDecisionCount)
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.shield.fill")
                                .font(.caption2.weight(.semibold))
                                .accessibilityHidden(true)
                            Text("\(count)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .orbitNumericTextTransition(count: count)
                        }
                        .foregroundStyle(islandPalette.warning)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(OrbitLiveActivityCopy.decisionAccessibilityLabel(count: count))
                    } else if context.state.isError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(islandPalette.danger)
                            .accessibilityLabel(OrbitLiveActivityCopy.statusAccessibilityLabel(for: context.state))
                    } else if context.state.isRunning {
                        Image(systemName: "sparkle")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(islandPalette.direct)
                            .accessibilityLabel(OrbitLiveActivityCopy.statusAccessibilityLabel(for: context.state))
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(islandPalette.fgMuted)
                            .accessibilityLabel(OrbitLiveActivityCopy.statusAccessibilityLabel(for: context.state))
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.large)
            } minimal: {
                Group {
                    if context.state.needsAttention {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(islandPalette.warning)
                    } else if context.state.isError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(islandPalette.danger)
                    } else {
                        statusIndicatorDot(color: accent, size: 8)
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.large)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(context.state.agentTitle), \(OrbitLiveActivityCopy.statusAccessibilityLabel(for: context.state))"
                )
            }
            .widgetURL(OrbitLiveActivityCopy.widgetURL(for: context.state))
            .keylineTint(accent)
        }
    }

    @ViewBuilder
    private func statusIndicatorDot(color: Color, size: CGFloat) -> some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func statusPill(for state: OrbitAgentActivityAttributes.ContentState, accent: Color) -> some View {
        HStack(spacing: 4) {
            if state.needsAttention {
                let count = max(1, state.pendingDecisionCount)
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
                Text("\(count)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .orbitNumericTextTransition(count: count)
            } else {
                Text(state.statusLabel)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(accent)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(accent.opacity(islandPalette.activePillFillOpacity), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(OrbitLiveActivityCopy.statusAccessibilityLabel(for: state))
    }
}

@available(iOS 16.2, *)
private struct OrbitLockScreenActivityView: View {
    let context: ActivityViewContext<OrbitAgentActivityAttributes>
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    private var palette: OrbitActivityPalette {
        OrbitActivityPalette.resolve(colorScheme: colorScheme, isLuminanceReduced: isLuminanceReduced)
    }

    private var secondaryText: String {
        context.state.body.isEmpty ? context.attributes.providerLabel : context.state.body
    }

    var body: some View {
        let currentPalette = palette
        let accent = currentPalette.accentColor(for: context.state)
        let hostText = context.state.hostName
        let detailText = secondaryText

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(accent)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(context.state.agentTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(currentPalette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if context.state.needsAttention {
                    let count = max(1, context.state.pendingDecisionCount)
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                        Text(OrbitLiveActivityCopy.decisionBadgeText(count: count))
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .orbitNumericTextTransition(count: count)
                            .lineLimit(1)
                    }
                    .foregroundStyle(accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(accent.opacity(currentPalette.activePillFillOpacity), in: Capsule())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(OrbitLiveActivityCopy.decisionAccessibilityLabel(count: count))
                } else {
                    Text(context.state.statusLabel)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(accent.opacity(currentPalette.idlePillFillOpacity), in: Capsule())
                        .accessibilityLabel(OrbitLiveActivityCopy.statusAccessibilityLabel(for: context.state))
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !hostText.isEmpty {
                    Text(hostText)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(currentPalette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if !hostText.isEmpty && !detailText.isEmpty {
                    Text("·")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(currentPalette.fgMuted)
                        .accessibilityHidden(true)
                }

                if !detailText.isEmpty {
                    Text(detailText)
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(currentPalette.fgSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if context.state.isRunning {
                    Text(context.attributes.startedAt, style: .timer)
                        .font(.caption2.weight(.medium).monospaced())
                        .monospacedDigit()
                        .orbitTimerTextTransition()
                        .multilineTextAlignment(.trailing)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: OrbitLiveActivityCopy.timerMaxWidth, alignment: .trailing)
                        .foregroundStyle(currentPalette.fgMuted)
                        .layoutPriority(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}
#endif
