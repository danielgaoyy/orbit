import SwiftUI

/// Compact stage-top connection, offline, and daemon-version status banner aligned with Desktop `ConnectionStatusBanner`.
struct ConnectionStatusBannerView: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale

    private var activeHost: FfiHostCard? {
        store.activeHost
    }

    private var upgradeState: HostDaemonUpgradeState? {
        guard let hid = activeHost?.hostId else { return nil }
        return store.hostUpgradeStates[hid]
    }

    private var shouldShowVersionBanner: Bool {
        guard let host = activeHost else { return false }
        guard !store.isVersionMismatchDismissed(for: host) else { return false }
        return store.isHostProtocolBehind(host) || store.isHostDaemonOutdated(host)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let host = activeHost, let up = upgradeState, up.isUpgrading {
                let hostLabel = OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
                bannerRow(
                    tint: palette.accentSky,
                    icon: nil,
                    showSpinner: true,
                    title: OrbitL10n.fmt("Updating %@", hostLabel),
                    subtitle: up.statusMessage ?? OrbitL10n.tr("Downloading and restarting daemon…")
                ) {
                    EmptyView()
                }
            } else if let host = activeHost, let upErr = upgradeState?.error, !upErr.isEmpty {
                bannerRow(
                    tint: palette.danger,
                    icon: "exclamationmark.triangle",
                    title: OrbitL10n.tr("Daemon update failed"),
                    subtitle: upErr
                ) {
                    HStack(spacing: 0) {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.upgradeHostDaemon(host.hostId)
                        } label: {
                            Text(OrbitL10n.tr("Retry"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.danger)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    palette.danger.opacity(palette.isDark ? 0.18 : 0.12),
                                    in: Capsule()
                                )
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(ConnectionBannerTactileButtonStyle())
                        .accessibilityLabel(OrbitL10n.tr("Retry daemon update"))

                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.hostUpgradeStates.removeValue(forKey: host.hostId)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .orbitHitTarget()
                        }
                        .buttonStyle(ConnectionBannerTactileButtonStyle())
                        .accessibilityLabel(OrbitL10n.tr("Dismiss Error Banner"))
                    }
                }
            } else if let host = activeHost, shouldShowVersionBanner {
                let isBehind = store.isHostProtocolBehind(host)
                let hostLabel = OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
                let daemonVer = host.daemonVersion.map { $0.hasPrefix("v") ? $0 : "v\($0)" } ?? OrbitL10n.tr("older")
                let outdatedCount = store.outdatedOnlineHosts.count
                let accent = isBehind ? palette.warning : palette.accentSky

                bannerRow(
                    tint: accent,
                    icon: "arrow.down.circle",
                    title: isBehind
                        ? OrbitL10n.tr("Daemon protocol update needed")
                        : OrbitL10n.fmt("%@ is on %@", hostLabel, daemonVer),
                    subtitle: OrbitL10n.fmt("App v%@ has newer capabilities", store.appShortVersion)
                ) {
                    HStack(spacing: 0) {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            if outdatedCount > 1 {
                                store.upgradeAllOutdatedHosts()
                            } else {
                                store.upgradeHostDaemon(host.hostId)
                            }
                        } label: {
                            Text(
                                outdatedCount > 1
                                    ? OrbitL10n.fmt("Update All (%d)", outdatedCount)
                                    : OrbitL10n.tr("Update")
                            )
                            .font(OrbitTypography.meta(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                accent.opacity(palette.isDark ? 0.18 : 0.12),
                                in: Capsule()
                            )
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(ConnectionBannerTactileButtonStyle())

                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.dismissVersionMismatch(for: host.hostId)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .orbitHitTarget()
                        }
                        .buttonStyle(ConnectionBannerTactileButtonStyle())
                        .accessibilityLabel(OrbitL10n.tr("Dismiss Update Banner"))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bannerRow<Trailing: View>(
        tint: Color,
        icon: String?,
        showSpinner: Bool = false,
        title: String,
        subtitle: String?,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let strokeWidth = 1.0 / max(displayScale, 1.0)
        let hasTrailing = Trailing.self != EmptyView.self

        HStack(spacing: OrbitSpacing.sm) {
            if showSpinner {
                OrbitSpinnerRingView(color: tint, size: 12)
                    .accessibilityHidden(true)
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(OrbitTypography.meta(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let sub = subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 11, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, hasTrailing ? 8 : 9)
            .accessibilityElement(children: .combine)

            trailing()
        }
        .padding(.leading, OrbitSpacing.md)
        .padding(.trailing, hasTrailing ? OrbitSpacing.xs : OrbitSpacing.md)
        .frame(minHeight: OrbitSpacing.hitTarget)
        .background {
            shape
                .fill(palette.elevated)
                .overlay(shape.fill(tint.opacity(palette.isDark ? 0.08 : 0.045)))
        }
        .overlay(
            shape.strokeBorder(tint.opacity(palette.isDark ? 0.28 : 0.20), lineWidth: strokeWidth)
        )
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.xs)
    }
}

private struct ConnectionBannerTactileButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
            .opacity(configuration.isPressed ? 0.72 : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}
