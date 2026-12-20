import SwiftUI

/// Centered Personal Agent activation card presented when Personal Agent is not yet configured
/// on any paired host (1:1 parity with Desktop `PersonalAgentSetupCard` & HarmonyOS).
struct PersonalAgentSetupCardView: View {
    @ObservedObject var store: OrbitIosStore
    let topHeaderInset: CGFloat

    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale

    @State private var selectedHostId: String = ""
    @State private var isActivating: Bool = false
    @State private var activationError: String? = nil

    private var candidateHosts: [RouterHostCapabilities] {
        store.routerHostCandidates
    }

    private var recommendedCandidate: RouterHostCapabilities? {
        if !selectedHostId.isEmpty,
           let explicit = candidateHosts.first(where: { $0.hostId == selectedHostId }) {
            return explicit
        }
        return store.primaryRouterCandidate
            ?? candidateHosts.first(where: { $0.online })
            ?? candidateHosts.first
    }

    private var onlineCandidates: [RouterHostCapabilities] {
        candidateHosts.filter(\.online)
    }

    private var capabilitySummary: String {
        guard let host = recommendedCandidate else { return "" }
        if let reason = host.recommendationReason?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reason.isEmpty {
            return reason
        }
        var parts: [String] = [
            host.isLocal ? OrbitL10n.tr("Local host") : OrbitL10n.tr("Always-on host")
        ]
        if host.hermesInstalled {
            parts.append("Hermes")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let hairlineWidth = 1.0 / max(displayScale, 1.0)
        ScrollView {
            VStack(spacing: 0) {
                Spacer(minLength: 28)

                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(palette.subtleFill)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: hairlineWidth)
                                )
                            Image(systemName: "sparkles")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                        }
                        .frame(width: 38, height: 38)
                        .accessibilityHidden(true)

                        Text(OrbitL10n.tr("Personal Agent"))
                            .font(OrbitTypography.title)
                            .foregroundStyle(palette.fgPrimary)

                        Text(OrbitL10n.tr("One continuous assistant across your paired hosts to delegate tasks, track background work, and surface decisions."))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    hostSelectionSection(hairlineWidth: hairlineWidth)

                    if let activationError, !activationError.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.xs) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.danger)
                            Text(activationError)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, OrbitSpacing.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    VStack(spacing: OrbitSpacing.xs) {
                        Button {
                            enableSelectedHost()
                        } label: {
                            HStack(spacing: OrbitSpacing.sm) {
                                if isActivating {
                                    OrbitSpinnerRingView(color: palette.onPrimary, size: 14)
                                }
                                Text(primaryButtonTitle)
                                    .font(OrbitTypography.subhead(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.onPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .background(palette.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .opacity(isPrimaryDisabled ? 0.45 : 1.0)
                        }
                        .buttonStyle(.plain)
                        .disabled(isPrimaryDisabled)

                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.presentSheetSafely(.settings)
                        } label: {
                            Text(OrbitL10n.tr("Configure in Settings"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(OrbitSpacing.xl)
                .frame(maxWidth: 440, alignment: .leading)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: hairlineWidth)
                )
                .padding(.horizontal, OrbitSpacing.lg)

                Spacer(minLength: 32)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, topHeaderInset)
        }
        .background(palette.canvas.ignoresSafeArea())
        .onAppear {
            if store.routerHostCandidates.isEmpty {
                store.refreshRouterAndMesh()
            }
            if let existing = store.resolvedPersonalAgentRef {
                store.openPersonalAgent(hostId: existing.hostId, agentId: existing.agentId)
            }
        }
        .onChange(of: store.resolvedPersonalAgentRef) { _, nextRef in
            if let nextRef {
                store.openPersonalAgent(hostId: nextRef.hostId, agentId: nextRef.agentId)
            }
        }
    }

    private var isPrimaryDisabled: Bool {
        store.routerBusy || isActivating || recommendedCandidate == nil || recommendedCandidate?.online != true
    }

    private var primaryButtonTitle: String {
        if isActivating {
            return OrbitL10n.tr("Enabling Personal Agent…")
        }
        if let host = recommendedCandidate {
            return OrbitL10n.fmt("Enable on %@", host.hostName)
        }
        return OrbitL10n.tr("Enable Personal Agent")
    }

    @ViewBuilder
    private func hostSelectionSection(hairlineWidth: CGFloat) -> some View {
        if store.routerBusy && candidateHosts.isEmpty {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 13)
                Text(OrbitL10n.tr("Discovering paired hosts…"))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgSecondary)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if let host = recommendedCandidate {
            let row = HStack(spacing: OrbitSpacing.md) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.elevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: hairlineWidth)
                        )
                    Image(systemName: "server.rack")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                }
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(host.hostName)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if !capabilitySummary.isEmpty {
                        Text(capabilitySummary)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Circle()
                    .fill(host.online ? palette.direct : palette.fgMuted.opacity(0.45))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                if onlineCandidates.count > 1 {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm + 2)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: hairlineWidth)
            )

            if onlineCandidates.count > 1 {
                Menu {
                    ForEach(onlineCandidates, id: \.hostId) { candidate in
                        Button {
                            selectedHostId = candidate.hostId
                        } label: {
                            HStack {
                                Text(candidate.hostName)
                                if candidate.hostId == host.hostId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    row
                }
                .buttonStyle(.plain)
            } else {
                row
            }
        } else {
            Text(OrbitL10n.tr("No online hosts available. Connect a paired host to enable Personal Agent."))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func enableSelectedHost() {
        guard let host = recommendedCandidate, host.online, !isActivating else { return }
        isActivating = true
        activationError = nil
        Task { @MainActor in
            let err = await store.activatePersonalAgentOneClick(candidate: host)
            isActivating = false
            if let err, !err.isEmpty {
                activationError = err
            }
        }
    }
}
