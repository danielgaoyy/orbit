import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Milestones, Account Switches, Wakeups & Retry/Notice Banners

struct OrbitMacCompactionMilestoneRow: View {
    let label: String
    var isCompacting: Bool = false

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let parsed = OrbitStageParityLogic.parseCompactionLabel(label)
        let titleText: String = {
            if isCompacting {
                return OrbitL10n.tr("stage.compacting", defaultValue: "Compacting context…")
            }
            switch parsed.kind {
            case .default:
                return OrbitL10n.tr("stage.compacted", defaultValue: "Context compacted")
            case .auto:
                return OrbitL10n.tr("stage.compactedAuto", defaultValue: "Context compacted automatically")
            case .handoff:
                return OrbitL10n.tr("stage.compactedHandoff", defaultValue: "Context compacted for next turn")
            case .custom:
                let custom = parsed.customText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if custom.lowercased() == "context compacted for next turn" {
                    return OrbitL10n.tr("stage.compactedHandoff", defaultValue: "Context compacted for next turn")
                }
                return custom.isEmpty ? OrbitL10n.tr("stage.compacted", defaultValue: "Context compacted") : custom
            }
        }()

        HStack(spacing: 10) {
            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)
            HStack(spacing: 6) {
                if isCompacting {
                    OrbitMacActivitySpinner(.inline)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .medium))
                }
                Text(titleText)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let meta = parsed.meta, !meta.isEmpty {
                    Text("(from \(meta))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .foregroundStyle(palette.fgMuted)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)
        }
        .padding(.vertical, 6)
    }
}

struct OrbitMacAccountSwitchMilestoneRow: View {
    let notice: OrbitParsedAccountSwitchNotice

    @Environment(\.orbitPalette) private var palette

    private var labelText: String {
        switch notice.kind {
        case .reloaded:
            if let provider = notice.provider, !provider.isEmpty {
                let prefix = OrbitL10n.fmtKey("stage.accountReloaded", defaultValue: "Reloaded %@ credentials", provider)
                return "\(prefix) · \(notice.account)"
            }
            return OrbitL10n.fmt("Reloaded credentials · %@", notice.account)
        case .switched:
            if let provider = notice.provider, !provider.isEmpty {
                let prefix = OrbitL10n.fmtKey("stage.accountSwitched", defaultValue: "Switched to %@", provider)
                return "\(prefix) · \(notice.account)"
            }
            let prefix = OrbitL10n.tr("stage.accountSwitchedGeneric", defaultValue: "Switched account")
            return "\(prefix) · \(notice.account)"
        }
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        HStack(spacing: 10) {
            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)
            HStack(spacing: 6) {
                Image(systemName: notice.kind == .reloaded ? "key.horizontal" : "person.2.badge.gearshape")
                    .font(.system(size: 11, weight: .medium))
                Text(labelText)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(palette.fgMuted)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(palette.elevated, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)
        }
        .padding(.vertical, 4)
    }
}

struct OrbitMacWakeupRow: View {
    let label: String

    @Environment(\.orbitPalette) private var palette

    private var iconName: String {
        let lower = label.lowercased()
        if lower.contains("heartbeat") {
            return "waveform.path.ecg"
        }
        if lower.contains("goal") || lower.contains("verify") {
            return "target"
        }
        if lower.contains("timer") || lower.contains("cron") || lower.contains("schedule") || lower.contains("wakeup") {
            return "alarm"
        }
        return "bell"
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let trimmed = OrbitMacStageLogic.localizeWakeupLabel(label)
        if !trimmed.isEmpty {
            HStack(spacing: 10) {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: 0.5)
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Text(trimmed)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(palette.elevated, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .fixedSize(horizontal: false, vertical: true)
                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: 0.5)
            }
            .padding(.vertical, 4)
        }
    }
}

struct OrbitMacNoticeRow: View {
    let level: String
    let message: String
    let retry: FfiRetryNotice?
    var timestampMs: Int64? = nil
    var isTurnActive: Bool = false
    var highlightQuery: String = ""

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showRetryDetail: Bool = false

    private var tintColor: Color {
        switch level.lowercased() {
        case "error", "danger": return palette.danger
        case "warn", "warning": return palette.warning
        default: return palette.fgSecondary
        }
    }

    private var iconName: String {
        switch level.lowercased() {
        case "error", "danger": return "exclamationmark.triangle.fill"
        case "warn", "warning": return "exclamationmark.circle.fill"
        default: return "info.circle"
        }
    }

    @ViewBuilder
    private func highlightedNoticeText(
        _ text: String,
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        color: Color
    ) -> some View {
        if highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text(text)
                .font(.system(size: round(fontSize), weight: weight, design: design))
                .foregroundStyle(color)
        } else {
            Text(
                OrbitStageTraceSearchHelper.highlightedAttributedString(
                    text,
                    fontSize: round(fontSize),
                    weight: weight,
                    design: design,
                    color: color,
                    highlightQuery: highlightQuery
                )
            )
        }
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        if retry == nil, let accountSwitch = OrbitStageParityLogic.parseAccountSwitchNotice(message) {
            OrbitMacAccountSwitchMilestoneRow(notice: accountSwitch)
        } else if let retry, retry.recovered {
            recoveredRetryPill(retry: retry)
        } else if let retry {
            activeRetryBanner(retry: retry)
        } else {
            standardNoticeBanner
        }
    }

    private func recoveredRetryPill(retry: FfiRetryNotice) -> some View {
        let retryCount = max(Int(retry.mergedCount), max(1, Int(retry.attempt)))
        let headline = retryCount == 1
            ? OrbitL10n.tr("stage.apiRetryRecoveredOne", defaultValue: "Recovered after 1 API retry")
            : OrbitL10n.fmtKey("stage.apiRetryRecoveredMany", defaultValue: "Recovered after %d API retries", retryCount)
        let hasDetail = !retry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !retry.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let matchesDetail = !highlightQuery.isEmpty
            && (OrbitStageTraceSearchHelper.containsQuery(retry.summary, query: highlightQuery)
                || OrbitStageTraceSearchHelper.containsQuery(retry.detail, query: highlightQuery))
        let effectiveOpen = (showRetryDetail || matchesDetail) && hasDetail

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasDetail else { return }
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    showRetryDetail = !effectiveOpen
                }
            } label: {
                HStack(spacing: 6) {
                    OrbitLucideIcon(.rotateCw, size: 12)
                        .foregroundStyle(palette.fgMuted)
                    Text(headline)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(palette.fgMuted)
                    if hasDetail {
                        OrbitMacDisclosureChevron(
                            isExpanded: effectiveOpen,
                            size: 9
                        )
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(palette.elevated, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: effectiveOpen) {
                VStack(alignment: .leading, spacing: 4) {
                    if !retry.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        highlightedNoticeText(
                            retry.summary,
                            fontSize: 12,
                            color: palette.fgPrimary
                        )
                        .textSelection(.enabled)
                    }
                    if !retry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        highlightedNoticeText(
                            retry.detail,
                            fontSize: 11,
                            design: .monospaced,
                            color: palette.fgSecondary
                        )
                        .textSelection(.enabled)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.top, 5)
            }
        }
    }

    private func activeRetryBanner(retry: FfiRetryNotice) -> some View {
        let isErrorLevel = level.lowercased() == "error" || level.lowercased() == "danger"
        let isLiveRetrying = isTurnActive && !isErrorLevel && !retry.recovered
        let attemptLabel: String = {
            if let maxAttempts = retry.maxAttempts, maxAttempts > 0 {
                return OrbitL10n.fmt("Attempt %d/%d", Int(retry.attempt), Int(maxAttempts))
            }
            return OrbitL10n.fmt("Attempt %d", max(1, Int(retry.attempt)))
        }()
        let hasDetail = !retry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let matchesDetail = !highlightQuery.isEmpty
            && OrbitStageTraceSearchHelper.containsQuery(retry.detail, query: highlightQuery)
        let effectiveOpen = (showRetryDetail || matchesDetail) && hasDetail

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                if isLiveRetrying {
                    OrbitMacActivitySpinner(.inline)
                        .frame(width: 13, height: 13)
                        .padding(.top, 1.5)
                } else {
                    OrbitLucideIcon(.triangleAlert, size: 13)
                        .foregroundStyle(tintColor)
                        .padding(.top, 1.5)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        highlightedNoticeText(
                            retry.summary.isEmpty ? message : retry.summary,
                            fontSize: 13,
                            weight: .medium,
                            color: palette.fgPrimary
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)

                        Spacer(minLength: 4)

                        Text(attemptLabel)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(tintColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(tintColor.opacity(0.14), in: Capsule())

                        if isLiveRetrying, let ts = timestampMs, ts > 0 {
                            OrbitMacLiveElapsedLabel(startedAtMs: ts)
                        }
                    }

                    if hasDetail {
                        Button(effectiveOpen ? OrbitL10n.tr("Hide details") : OrbitL10n.tr("Show details")) {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                showRetryDetail = !effectiveOpen
                            }
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 12))
                    }
                }
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: effectiveOpen) {
                highlightedNoticeText(
                    retry.detail,
                    fontSize: 12,
                    design: .monospaced,
                    color: palette.fgSecondary
                )
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .textSelection(.enabled)
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(tintColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tintColor.opacity(0.24), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var standardNoticeBanner: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: iconName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tintColor)
                .padding(.top, 1.5)
            highlightedNoticeText(
                message,
                fontSize: 13,
                color: palette.fgPrimary
            )
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(tintColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tintColor.opacity(0.24), lineWidth: 0.5)
        )
    }
}
