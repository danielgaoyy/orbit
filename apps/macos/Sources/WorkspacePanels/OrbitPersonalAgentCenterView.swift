import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Upgraded Personal Agent Overview (`OrbitMacPersonalAgentOverviewView`)

public struct OrbitMacPersonalAgentOverviewView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)

        GeometryReader { geo in
            let canDockRail = geo.size.width >= 860
            let primaryShowsAwayBanner = store.resolvedPersonalAgentRef != nil

            if canDockRail {
                HStack(spacing: 0) {
                    primaryColumn(palette: palette)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    OrbitMacPersonalAgentBriefingRail(
                        store: store,
                        preferences: preferences,
                        showsAwayBanner: !primaryShowsAwayBanner,
                        isDocked: true,
                        onOpenSettings: onOpenSettings
                    )
                    .padding(.vertical, 14)
                    .padding(.trailing, 14)
                }
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 20) {
                        primaryColumnContent(palette: palette)
                        OrbitMacPersonalAgentBriefingRail(
                            store: store,
                            preferences: preferences,
                            showsAwayBanner: !primaryShowsAwayBanner,
                            isDocked: true,
                            onOpenSettings: onOpenSettings
                        )
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
    }

    @ViewBuilder
    private func primaryColumn(palette: OrbitPalette) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 20) {
                primaryColumnContent(palette: palette)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 28)
            .frame(maxWidth: .infinity, minHeight: 440, alignment: .center)
        }
    }

    @ViewBuilder
    private func primaryColumnContent(palette: OrbitPalette) -> some View {
        if let paRef = store.resolvedPersonalAgentRef {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(paRef.title.isEmpty ? OrbitL10n.tr("Personal Agent") : paRef.title)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Text("\(paRef.hostName) · \(paRef.statusLabel)")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Spacer()
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Open Conversation"),
                        systemImage: "bubble.left.and.bubble.right",
                        isProminent: true
                    ) {
                        store.selectSession(hostId: paRef.hostId, agentId: paRef.agentId)
                    }
                }

                OrbitPersonalAgentAwayBanner(
                    store: store,
                    preferences: preferences
                )

                if let counts = store.personalAgentBriefing?.counts {
                    HStack(spacing: 10) {
                        summaryMetric(
                            label: OrbitL10n.tr("Needs You"),
                            value: "\(counts.needsYou)",
                            accent: counts.needsYou > 0 ? palette.warning : palette.fgPrimary,
                            palette: palette
                        )
                        summaryMetric(
                            label: OrbitL10n.tr("In Progress"),
                            value: "\(counts.running)",
                            accent: counts.running > 0 ? palette.direct : palette.fgPrimary,
                            palette: palette
                        )
                        summaryMetric(
                            label: OrbitL10n.tr("Completed"),
                            value: "\(counts.doneRecent)",
                            accent: palette.fgPrimary,
                            palette: palette
                        )
                        summaryMetric(
                            label: OrbitL10n.tr("Hosts"),
                            value: "\(counts.hostsOnline)/\(counts.hostsTotal)",
                            accent: palette.fgPrimary,
                            palette: palette
                        )
                    }
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
        } else {
            OrbitPersonalAgentSetupCard(
                store: store,
                preferences: preferences,
                onOpenSettings: onOpenSettings
            )
        }
    }

    @ViewBuilder
    private func summaryMetric(
        label: String,
        value: String,
        accent: Color,
        palette: OrbitPalette
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Text(value)
                    .font(.system(size: 18, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }
}
