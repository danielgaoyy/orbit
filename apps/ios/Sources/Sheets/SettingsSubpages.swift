import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

// MARK: - Group 2: Fleet & Sync Subpages (Hosts, Host Detail, Pair New Host, Cloud Sync)

struct OrbitSettingsHostsPage: View {
    @ObservedObject var store: OrbitIosStore
    let focusKey: String?
    let onSelectHostDetail: (String) -> Void
    let onOpenPairHost: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var fleetRelayDraft: String = ""
    @State private var relayStatusMessage: String? = nil
    @State private var relayErrorMessage: String? = nil

    var body: some View {
        let outdatedHosts = store.outdatedOnlineHosts
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                // 1. Paired Hosts
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    OrbitSettingsSectionHeader(
                        title: OrbitL10n.tr("Paired Hosts"),
                        trailingTitle: outdatedHosts.isEmpty
                            ? nil
                            : (outdatedHosts.count > 1
                                ? OrbitL10n.fmt("Update All (%d)", outdatedHosts.count)
                                : OrbitL10n.tr("Update Host")),
                        trailingAction: outdatedHosts.isEmpty ? nil : {
                            OrbitHaptics.trigger(.action)
                            store.upgradeAllOutdatedHosts()
                        }
                    )

                    VStack(spacing: 0) {
                        if store.hosts.isEmpty {
                            HStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "network")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 20, alignment: .center)
                                Text(OrbitL10n.tr("No hosts paired yet"))
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                Spacer()
                            }
                            .padding(.horizontal, OrbitSpacing.lg)
                            .frame(minHeight: 48)
                        } else {
                            ForEach(Array(store.hosts.enumerated()), id: \.element.hostId) { idx, host in
                                if idx > 0 {
                                    OrbitHairline().padding(.leading, 48)
                                }
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    onSelectHostDetail(host.hostId)
                                } label: {
                                    hostRow(host)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        OrbitHairline().padding(.leading, 48)

                        Button {
                            OrbitHaptics.trigger(.selection)
                            onOpenPairHost()
                        } label: {
                            HStack(spacing: OrbitSpacing.md) {
                                Image(systemName: "qrcode.viewfinder")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(palette.primary)
                                    .frame(width: 20, alignment: .center)
                                Text(OrbitL10n.tr("Pair New Host"))
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(palette.fgFaint)
                            }
                            .padding(.horizontal, OrbitSpacing.lg)
                            .frame(minHeight: OrbitSpacing.hitTarget + 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .orbitGroupedInsetCard()
                    .orbitSettingsFocusHighlight("hosts", activeFocusKey: focusKey)
                }

                // 2. One-Click Fleet Relay Sync
                if !store.hosts.isEmpty {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(title: OrbitL10n.tr("Fleet Relay"))
                        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                            Text(OrbitL10n.tr("Apply one E2EE relay URL across all paired hosts for off-LAN access."))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)

                            TextField("wss://relay.orbit.dev", text: $fleetRelayDraft)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(.horizontal, OrbitSpacing.md)
                                .frame(minHeight: 40)
                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                            Button {
                                OrbitHaptics.trigger(.action)
                                let trimmed = fleetRelayDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmed.isEmpty else {
                                    relayErrorMessage = OrbitL10n.tr("Enter a valid relay URL.")
                                    relayStatusMessage = nil
                                    OrbitHaptics.trigger(.warning)
                                    return
                                }
                                relayErrorMessage = nil
                                store.applyRelayToFleet(trimmed)
                                relayStatusMessage = OrbitL10n.fmt("Applied relay to %d host(s).", store.hosts.count)
                            } label: {
                                Text(OrbitL10n.tr("Apply Relay to All Hosts"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(palette.onPrimary)
                                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if let status = relayStatusMessage, !status.isEmpty {
                                Text(status)
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.direct)
                            }
                            if let err = relayErrorMessage, !err.isEmpty {
                                Text(err)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.danger)
                            }
                        }
                        .padding(OrbitSpacing.lg)
                        .orbitGroupedInsetCard()
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, OrbitSpacing.lg)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                store.reloadFleet()
                if let hid = store.selectedHostId {
                    store.reloadHostDetail(hid)
                }
            }
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Hosts"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if fleetRelayDraft.isEmpty {
                for host in store.hosts {
                    if let url = host.relayUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
                        fleetRelayDraft = url
                        break
                    }
                }
            }
            store.reloadFleet()
        }
    }

    private func hostRow(_ host: FfiHostCard) -> some View {
        let isActive = host.hostId == store.selectedHostId
        let detailParts: [String] = {
            var parts = [OrbitFormatters.compactTopBarConnectionLabel(for: host)]
            if let ping = host.lastPingMs {
                parts.append("\(ping)ms")
            }
            if let ver = host.daemonVersion, !ver.isEmpty {
                parts.append(ver.hasPrefix("v") ? ver : "v\(ver)")
            }
            return parts
        }()

        return HStack(spacing: OrbitSpacing.md) {
            Circle()
                .fill(palette.connectionColor(host.connectionState))
                .frame(width: 8, height: 8)
                .frame(width: 20, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(host.displayName)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if isActive && store.hosts.count > 1 {
                        Text(OrbitL10n.tr("Active"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(palette.subtleFill, in: Capsule())
                    }

                    if store.hostUpgradeStates[host.hostId]?.isUpgrading == true {
                        OrbitSpinnerRingView(color: palette.accentSky, size: 11)
                    } else if store.isHostDaemonOutdated(host) || store.isHostProtocolBehind(host) {
                        Text(OrbitL10n.tr("Update"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.accentSky)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(palette.accentSky.opacity(0.14), in: Capsule())
                    }
                }

                Text(detailParts.joined(separator: " · "))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: OrbitSpacing.sm)

            Image(systemName: "chevron.right")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.fgFaint)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 10)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

struct OrbitSettingsHostDetailPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let focusKey: String?
    let onHostRemoved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var customHostName = ""
    @State private var selectedRouteMode: FfiHostRouteMode = .auto
    @State private var customDirectEndpoint = ""
    @State private var relayUrl = ""
    @State private var confirmRemoveHost = false

    @State private var exportedPairingUri: String? = nil
    @State private var exportedForHostId: String = ""
    @State private var exportingQr = false
    @State private var exportErrorText: String? = nil

    @State private var meshBusy = false
    @State private var pendingMeshParticipate: Bool? = nil
    @State private var scopeNonce: UInt64 = 0

    private let selectableRouteModes: [FfiHostRouteMode] = [.auto, .directOnly, .relayOnly]

    private var host: FfiHostCard? {
        store.hosts.first { $0.hostId == hostId }
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            if let host = host {
                VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                    diagnosticsSection(host)
                    fleetMeshParticipationSection(host)
                    sharePairingQrSection(host)
                    connectionSection(host)
                    dangerSection(host)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.lg)
            } else {
                OrbitSettingsEmptyCard(
                    icon: "server.rack",
                    title: OrbitL10n.tr("Host Not Found"),
                    subtitle: OrbitL10n.tr("This host is no longer paired.")
                )
                .padding(OrbitSpacing.lg)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                store.reloadFleet()
                store.reloadHostDetail(hostId)
            }
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(host?.displayName ?? OrbitL10n.tr("Host"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: hostId) {
            scopeNonce &+= 1
            exportedPairingUri = nil
            exportedForHostId = ""
            exportErrorText = nil
            pendingMeshParticipate = nil
            syncFields()
            store.reloadHostDetail(hostId)
        }
        .confirmationDialog(
            OrbitL10n.tr("Remove this host from Orbit?"),
            isPresented: $confirmRemoveHost,
            titleVisibility: .visible
        ) {
            if let host = host {
                Button(OrbitL10n.fmt("Remove %@", host.displayName), role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    store.removeHost(host.hostId)
                    onHostRemoved()
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Running remote agent sessions on the host will not be terminated."))
        }
    }

    private func syncFields() {
        guard let host = host else { return }
        customHostName = host.customName ?? ""
        selectedRouteMode = (host.routeMode == .sshTunnel) ? .auto : host.routeMode
        customDirectEndpoint = host.customDirectEndpoint ?? ""
        relayUrl = host.relayUrl ?? ""
    }

    private func diagnosticsSection(_ host: FfiHostCard) -> some View {
        let daemonSummary: String = {
            var parts: [String] = []
            if let ver = host.daemonVersion, !ver.isEmpty {
                parts.append(ver.hasPrefix("v") ? ver : "v\(ver)")
            }
            if let arch = host.osArch, !arch.isEmpty {
                parts.append(arch)
            }
            return parts.isEmpty ? "—" : parts.joined(separator: " · ")
        }()

        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Diagnostics"))

            VStack(spacing: 0) {
                HStack(spacing: OrbitSpacing.sm) {
                    Circle()
                        .fill(palette.connectionColor(host.connectionState))
                        .frame(width: 8, height: 8)

                    Text(OrbitFormatters.connectionLabel(host.connectionState))
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)

                    Spacer(minLength: OrbitSpacing.xs)

                    Button {
                        OrbitHaptics.trigger(.action)
                        store.reconnectHost(host.hostId)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                            Text(OrbitL10n.tr("Reconnect"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .frame(minHeight: OrbitSpacing.hitTarget)

                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                metricRow(label: OrbitL10n.tr("Latency"), value: host.lastPingMs.map { "\($0) ms" } ?? "—")
                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                metricRow(label: OrbitL10n.tr("Daemon"), value: daemonSummary)

                if OrbitFormatters.isHostOnline(host.connectionState) {
                    let upState = store.hostUpgradeStates[host.hostId]
                    let isOutdated = store.isHostDaemonOutdated(host) || store.isHostProtocolBehind(host)

                    OrbitHairline().padding(.leading, OrbitSpacing.lg)

                    HStack(spacing: OrbitSpacing.sm) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OrbitL10n.tr("Daemon Update"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            if let err = upState?.error, !err.isEmpty {
                                Text(err)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.danger)
                                    .lineLimit(2)
                            } else if let msg = upState?.statusMessage, !msg.isEmpty {
                                Text(msg)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.accentSky)
                                    .lineLimit(1)
                            } else {
                                Text(isOutdated
                                    ? OrbitL10n.fmt("Update to v%@ available", store.appShortVersion)
                                    : OrbitL10n.fmt("Up to date (v%@)", store.appShortVersion))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(isOutdated ? palette.accentSky : palette.fgMuted)
                            }
                        }

                        Spacer(minLength: OrbitSpacing.xs)

                        if upState?.isUpgrading == true {
                            OrbitSpinnerRingView(color: palette.accentSky, size: 14)
                        } else {
                            Button {
                                OrbitHaptics.trigger(.action)
                                store.upgradeHostDaemon(host.hostId)
                            } label: {
                                Text(isOutdated ? OrbitL10n.tr("Update Now") : OrbitL10n.tr("Re-sync"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(isOutdated ? palette.onPrimary : palette.fgPrimary)
                                    .padding(.horizontal, 10)
                                    .frame(height: 30)
                                    .background(isOutdated ? palette.accentSky : palette.subtleFill, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 9)
                }

                OrbitHairline().padding(.leading, OrbitSpacing.lg)

                Button {
                    UIPasteboard.general.string = host.daemonPubkeyB64
                    OrbitHaptics.trigger(.selection)
                    store.showToast(OrbitL10n.tr("Copied public key"))
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Text(OrbitL10n.tr("Public Key"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer(minLength: OrbitSpacing.sm)
                        Text("\(String(host.daemonPubkeyB64.prefix(16)))…")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let err = host.lastError, !err.isEmpty {
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    Text(err)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.sm)
                }

                if !OrbitFormatters.isHostOnline(host.connectionState),
                   (host.relayUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    Text(OrbitL10n.tr("No E2EE Relay configured for this host. Add a relay URL below or share one from Orbit Desktop to reach it off-LAN."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.sm)
                }

                if host.hostId != store.selectedHostId {
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.selectHost(host.hostId)
                        dismiss()
                    } label: {
                        HStack {
                            Text(OrbitL10n.tr("Switch to This Host"))
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.primary)
                            Spacer()
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .orbitGroupedInsetCard()
            .orbitSettingsFocusHighlight("host_detail", activeFocusKey: focusKey)
        }
    }

    private func fleetMeshParticipationSection(_ host: FfiHostCard) -> some View {
        let isParticipating = pendingMeshParticipate ?? host.meshParticipate
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Fleet Mesh"))
            VStack(spacing: 0) {
                Toggle(isOn: Binding(
                    get: { isParticipating },
                    set: { nextVal in
                        toggleMeshParticipate(hostId: host.hostId, participate: nextVal)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Participate in Fleet Mesh"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Allow cross-host agent delegation with other paired hosts"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .tint(palette.direct)
                .disabled(meshBusy)
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, 10)
            }
            .orbitGroupedInsetCard()
            .onChange(of: host.meshParticipate) { confirmed in
                if pendingMeshParticipate == confirmed {
                    pendingMeshParticipate = nil
                }
            }
        }
    }

    private func sharePairingQrSection(_ host: FfiHostCard) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Share Pairing QR"))
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                Text(OrbitL10n.tr("Generate a pairing QR code or URI to link this host on another device."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)

                if let uri = exportedPairingUri, !uri.isEmpty, exportedForHostId == host.hostId {
                    VStack(spacing: OrbitSpacing.sm) {
                        if let qrImage = generateQrUIImage(from: uri) {
                            Image(uiImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 196, height: 196)
                                .padding(OrbitSpacing.md)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        Text(OrbitL10n.tr("Keep this QR code private — it grants paired access to this host."))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.warning)
                            .multilineTextAlignment(.center)

                        HStack(spacing: OrbitSpacing.sm) {
                            Button {
                                UIPasteboard.general.string = uri
                                OrbitHaptics.trigger(.selection)
                                store.showToast(OrbitL10n.tr("Pairing URI copied"))
                            } label: {
                                Text(OrbitL10n.tr("Copy Pairing URI"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.onPrimary)
                                    .frame(maxWidth: .infinity, minHeight: 36)
                                    .background(palette.primary, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                OrbitHaptics.trigger(.selection)
                                exportedPairingUri = nil
                                exportedForHostId = ""
                            } label: {
                                Text(OrbitL10n.tr("Hide"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .frame(minHeight: 36)
                                    .background(palette.subtleFill, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Button {
                        exportPairingUri(for: host.hostId)
                    } label: {
                        HStack(spacing: 6) {
                            if exportingQr {
                                OrbitSpinnerRingView(color: palette.fgPrimary, size: 13)
                            } else {
                                Image(systemName: "qrcode")
                                    .font(.system(size: 14, weight: .medium))
                            }
                            Text(OrbitL10n.tr("Show Pairing QR"))
                                .font(OrbitTypography.subhead(.medium))
                        }
                        .foregroundStyle(palette.fgPrimary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(exportingQr)
                }

                if let err = exportErrorText, !err.isEmpty {
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                }
            }
            .padding(OrbitSpacing.lg)
            .orbitGroupedInsetCard()
        }
    }

    private func connectionSection(_ host: FfiHostCard) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Connection"))

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
                    Text(OrbitL10n.tr("Route Mode"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)

                    HStack(spacing: 3) {
                        ForEach(selectableRouteModes, id: \.self) { mode in
                            let isSelected = selectedRouteMode == mode
                            Button {
                                OrbitHaptics.trigger(.selection)
                                selectedRouteMode = mode
                            } label: {
                                Text(OrbitL10n.tr(OrbitFormatters.routeModeLabel(mode)))
                                    .font(OrbitTypography.meta(isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                                    .frame(maxWidth: .infinity, minHeight: 32)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(isSelected ? palette.elevated : Color.clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(isSelected ? palette.hairline : Color.clear, lineWidth: 0.5)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)

                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                groupedInputRow(label: OrbitL10n.tr("Display Name"), placeholder: host.hostname, text: $customHostName, isMono: false)
                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                groupedInputRow(
                    label: OrbitL10n.tr("Direct Endpoint"),
                    placeholder: OrbitEndpointLogic.sanitizeDirectEndpoints(host.directEndpoints).first ?? "ws://192.168.1.x:6868",
                    text: $customDirectEndpoint,
                    isMono: true
                )
                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                groupedInputRow(label: OrbitL10n.tr("Relay URL"), placeholder: "wss://relay.orbit.dev", text: $relayUrl, isMono: true)
            }
            .orbitGroupedInsetCard()

            Button {
                OrbitHaptics.trigger(.success)
                store.saveHostConfig(
                    hostId: host.hostId,
                    customName: customHostName,
                    routeMode: selectedRouteMode,
                    customDirectEndpoint: customDirectEndpoint,
                    relayUrl: relayUrl
                )
            } label: {
                Text(OrbitL10n.tr("Save & Reconnect"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, OrbitSpacing.xs)

            if store.hosts.count > 1, !relayUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    OrbitHaptics.trigger(.action)
                    store.applyRelayToFleet(relayUrl)
                } label: {
                    Text(OrbitL10n.tr("Share Relay with All Hosts"))
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.primary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .orbitGroupedInsetCard(cornerRadius: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func dangerSection(_ host: FfiHostCard) -> some View {
        Button {
            OrbitHaptics.trigger(.warning)
            confirmRemoveHost = true
        } label: {
            Text(OrbitL10n.tr("Remove Host"))
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.danger)
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                .orbitGroupedInsetCard()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func metricRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
            Spacer(minLength: OrbitSpacing.sm)
            Text(value)
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .frame(minHeight: OrbitSpacing.hitTarget)
    }

    private func groupedInputRow(
        label: String,
        placeholder: String,
        text: Binding<String>,
        isMono: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
            TextField(placeholder, text: text)
                .font(isMono ? OrbitTypography.code(.regular) : OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 30)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 10)
    }

    @MainActor
    private func exportPairingUri(for targetHostId: String) {
        guard !exportingQr else { return }
        let capturedNonce = scopeNonce
        exportingQr = true
        exportErrorText = nil
        Task { @MainActor in
            let outcome = await store.exportHostPairingUri(hostId: targetHostId)
            guard !Task.isCancelled, scopeNonce == capturedNonce, targetHostId == hostId else { return }
            exportingQr = false
            switch outcome {
            case let .success(uri):
                exportedPairingUri = uri
                exportedForHostId = targetHostId
                OrbitHaptics.trigger(.success)
            case .stale:
                break
            case let .failure(msg):
                exportErrorText = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }

    @MainActor
    private func toggleMeshParticipate(hostId targetHostId: String, participate: Bool) {
        guard !meshBusy else { return }
        let capturedNonce = scopeNonce
        meshBusy = true
        pendingMeshParticipate = participate
        OrbitHaptics.trigger(.selection)
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: targetHostId) { core, hid in
                try core.setHostMeshParticipate(hostId: hid, participate: participate)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce, targetHostId == hostId else { return }
            meshBusy = false
            switch outcome {
            case .success:
                store.reloadFleet()
                store.showToast(
                    participate
                        ? OrbitL10n.tr("Host enabled in Fleet Mesh")
                        : OrbitL10n.tr("Host disabled in Fleet Mesh")
                )
            case .stale:
                pendingMeshParticipate = nil
            case let .failure(msg):
                pendingMeshParticipate = nil
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }

    private func generateQrUIImage(from string: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

struct OrbitSettingsPairHostPage: View {
    @ObservedObject var store: OrbitIosStore
    let focusKey: String?
    let onPaired: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var pairUriInput: String = ""
    @State private var isScannerSheetPresented: Bool = false
    @State private var isPairing: Bool = false
    @State private var errorMessage: String? = nil

    private var trimmedUri: String {
        pairUriInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                Button {
                    OrbitHaptics.trigger(.action)
                    isScannerSheetPresented = true
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 16, weight: .semibold))
                        Text(OrbitL10n.tr("Scan QR Code"))
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget + 4)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .orbitSettingsFocusHighlight("pair_host", activeFocusKey: focusKey)

                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    OrbitSettingsSectionHeader(title: OrbitL10n.tr("Pairing URI"))
                    VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                        HStack(spacing: OrbitSpacing.sm) {
                            TextField("orbit://pair?...", text: $pairUriInput)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.go)
                                .onSubmit { submitManualPair() }
                                .frame(minHeight: 38)

                            Button {
                                if let pasted = UIPasteboard.general.string {
                                    pairUriInput = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                    OrbitHaptics.trigger(.selection)
                                }
                            } label: {
                                Text(OrbitL10n.tr("Paste"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .padding(.horizontal, 12)
                                    .frame(height: 32)
                                    .background(palette.subtleFill, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if let err = errorMessage, !err.isEmpty {
                            Text(err)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.danger)
                        }
                    }
                    .padding(OrbitSpacing.lg)
                    .orbitGroupedInsetCard()
                }

                Button {
                    submitManualPair()
                } label: {
                    HStack(spacing: 6) {
                        if isPairing {
                            OrbitSpinnerRingView(color: palette.fgPrimary, size: 13)
                        }
                        Text(isPairing ? OrbitL10n.tr("Pairing…") : OrbitL10n.tr("Pair Host"))
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .orbitGroupedInsetCard()
                    .opacity(trimmedUri.isEmpty || isPairing ? 0.45 : 1.0)
                }
                .buttonStyle(.plain)
                .disabled(trimmedUri.isEmpty || isPairing)
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, OrbitSpacing.lg)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Pair New Host"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isScannerSheetPresented) {
            QrPairSheet(store: store)
                .environment(\.orbitPalette, palette)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }

    private func submitManualPair() {
        let uri = trimmedUri
        guard !uri.isEmpty, !isPairing else { return }
        isPairing = true
        errorMessage = nil
        OrbitHaptics.trigger(.action)
        if uri.lowercased().hasPrefix("orbit://sync") {
            let ok = store.handleScannedOrPastedUri(uri)
            isPairing = false
            if ok {
                pairUriInput = ""
                onPaired()
            } else {
                errorMessage = store.lastError ?? OrbitL10n.tr("Invalid pairing or sync URI.")
            }
            return
        }
        store.pairHostAsync(uri: uri) { ok in
            isPairing = false
            if ok {
                pairUriInput = ""
                onPaired()
            } else {
                errorMessage = store.lastError ?? OrbitL10n.tr("Failed to pair host.")
            }
        }
    }
}

struct OrbitSettingsCloudSyncPage: View {
    @ObservedObject var store: OrbitIosStore
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var cloudClientIdInput = ""
    @State private var cloudTokenInput = ""
    @State private var cloudUseTokenFallback = false
    @State private var cloudPassphraseInput = ""
    @State private var cloudConfirmPassphraseInput = ""
    @State private var cloudGeneratedKey: String? = nil
    @State private var isScanLinkPresented = false

    var body: some View {
        let status = store.cloudSyncStatus
        let state = status?.state ?? .signedOut
        let oauthReady = status?.githubOauthConfigured ?? false
        let combinedError = store.cloudSyncError ?? status?.lastError
        let isAuthError = state == .error || (combinedError.map {
            let low = $0.lowercased()
            return low.contains("401") || low.contains("bad credentials") || low.contains("expired") || low.contains("revoked")
        } ?? false)

        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    HStack {
                        OrbitSettingsSectionHeader(title: OrbitL10n.tr("GitHub E2EE Vault"))
                        Spacer()
                        statusBadge(state: state, isAuthError: isAuthError)
                    }

                    VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                        if let flow = store.cloudSyncDeviceFlow {
                            deviceFlowContent(flow)
                        } else if state == .signedOut {
                            signedOutContent(oauthReady: oauthReady)
                        } else if state == .locked, let status {
                            lockedContent(status)
                        } else if let status {
                            readyContent(status)
                        }

                        if let err = combinedError, !err.isEmpty {
                            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                                Text(err)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.danger)

                                if (isAuthError || state == .error) && store.cloudSyncDeviceFlow == nil {
                                    Button {
                                        store.startGithubCloudLogin(
                                            clientIdOverride: cloudClientIdInput.isEmpty ? nil : cloudClientIdInput
                                        )
                                    } label: {
                                        HStack(spacing: 6) {
                                            if store.cloudSyncBusy {
                                                OrbitSpinnerRingView(color: palette.onPrimary, size: 13)
                                            } else {
                                                Image(systemName: "arrow.clockwise")
                                            }
                                            Text(OrbitL10n.tr("Sign In Again with GitHub"))
                                                .font(OrbitTypography.meta(.semibold))
                                        }
                                        .foregroundStyle(palette.onPrimary)
                                        .frame(maxWidth: .infinity, minHeight: 38)
                                        .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(store.cloudSyncBusy)
                                }
                            }
                        }
                    }
                    .padding(OrbitSpacing.lg)
                    .orbitGroupedInsetCard()
                    .orbitSettingsFocusHighlight("cloud_sync", activeFocusKey: focusKey)
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, OrbitSpacing.lg)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                store.refreshCloudSyncStatus()
                store.reloadFleet()
            }
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Cloud Sync"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            store.refreshCloudSyncStatus()
        }
        .onChange(of: store.cloudSyncStatus?.state) { nextState in
            if nextState == .ready {
                cloudPassphraseInput = ""
                cloudConfirmPassphraseInput = ""
                cloudGeneratedKey = nil
            }
        }
        .sheet(isPresented: $isScanLinkPresented) {
            QrPairSheet(store: store)
                .environment(\.orbitPalette, palette)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private func statusBadge(state: FfiCloudSyncState, isAuthError: Bool) -> some View {
        if state == .error || isAuthError {
            Text(OrbitL10n.tr("Auth Expired"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.danger)
        } else if state == .ready {
            Text(OrbitL10n.tr("Synced"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.direct)
        } else if state == .locked {
            Text(OrbitL10n.tr("Locked"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.warning)
        }
    }

    private func deviceFlowContent(_ flow: FfiGitHubDeviceFlowStart) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Text(OrbitL10n.tr("Enter this code on GitHub"))
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.fgPrimary)

            HStack {
                Text(flow.userCode)
                    .font(.system(.title3, design: .monospaced).weight(.bold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(OrbitL10n.tr("Copy")) {
                    UIPasteboard.general.string = flow.userCode
                    OrbitHaptics.trigger(.selection)
                    store.showToast(OrbitL10n.tr("Code copied"))
                }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.accentSky)
            }
            .padding(OrbitSpacing.sm)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: OrbitSpacing.sm) {
                Button {
                    UIPasteboard.general.string = flow.userCode
                    if let url = URL(string: flow.verificationUri) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Text(OrbitL10n.tr("Copy & Open GitHub"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(OrbitL10n.tr("Cancel")) {
                    store.cancelGithubCloudLogin()
                }
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgSecondary)
                .padding(.horizontal, OrbitSpacing.sm)
            }
        }
    }

    @ViewBuilder
    private func signedOutContent(oauthReady: Bool) -> some View {
        Text(OrbitL10n.tr("Sync paired hosts & projects across devices via your own encrypted GitHub Secret Gist (gist scope only, zero Orbit servers)."))
            .font(OrbitTypography.meta(.regular))
            .foregroundStyle(palette.fgSecondary)

        if !cloudUseTokenFallback {
            if !oauthReady {
                TextField("GitHub OAuth Client ID (Ov23li...)", text: $cloudClientIdInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(OrbitTypography.code(.regular))
                    .padding(10)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            Button {
                store.startGithubCloudLogin(
                    clientIdOverride: cloudClientIdInput.isEmpty ? nil : cloudClientIdInput
                )
            } label: {
                HStack(spacing: 6) {
                    if store.cloudSyncBusy {
                        OrbitSpinnerRingView(color: palette.onPrimary, size: 13)
                    } else {
                        Image(systemName: "icloud.and.arrow.down")
                    }
                    Text(OrbitL10n.tr("Sign in with GitHub"))
                        .font(OrbitTypography.subhead(.semibold))
                }
                .foregroundStyle(palette.onPrimary)
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(store.cloudSyncBusy)
        } else {
            SecureField(OrbitL10n.tr("GitHub Token (gist scope)"), text: $cloudTokenInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(OrbitTypography.code(.regular))
                .padding(10)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            HStack(spacing: OrbitSpacing.sm) {
                Button {
                    store.loginCloudSyncWithToken(cloudTokenInput)
                    cloudTokenInput = ""
                } label: {
                    Text(store.cloudSyncBusy ? OrbitL10n.tr("Verifying…") : OrbitL10n.tr("Continue with Token"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(store.cloudSyncBusy)

                Button(OrbitL10n.tr("Create Token")) {
                    if let url = URL(string: "https://github.com/settings/tokens/new?scopes=gist&description=Orbit%20Cloud%20Sync") {
                        UIApplication.shared.open(url)
                    }
                }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.accentSky)
            }
        }

        Button {
            cloudUseTokenFallback.toggle()
            store.cloudSyncError = nil
        } label: {
            Text(cloudUseTokenFallback
                ? OrbitL10n.tr("Use GitHub OAuth Device Login instead")
                : OrbitL10n.tr("Or sign in with a Personal Access Token (gist)"))
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
        }
        .buttonStyle(.plain)

        OrbitHairline()

        Button {
            OrbitHaptics.trigger(.selection)
            isScanLinkPresented = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "qrcode.viewfinder")
                Text(OrbitL10n.tr("Scan 1-Step Device Link QR"))
                    .font(OrbitTypography.subhead(.semibold))
            }
            .foregroundStyle(palette.fgPrimary)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func lockedContent(_ status: FfiCloudSyncStatus) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("@\(status.accountLogin ?? "github")")
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(status.remoteVaultExists
                    ? OrbitL10n.tr("Encrypted vault found — enter Sync Passphrase to unlock.")
                    : OrbitL10n.tr("Create a Sync Passphrase to encrypt your first vault."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
            }
            Spacer()
            Button(OrbitL10n.tr("Sign Out")) {
                store.logoutCloudSync(clearLocalHosts: false)
            }
            .font(OrbitTypography.meta(.semibold))
            .foregroundStyle(palette.danger)
        }

        if let gen = cloudGeneratedKey {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(OrbitL10n.tr("Generated Recovery Key (save it!)"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.direct)
                    Spacer()
                    Button(OrbitL10n.tr("Copy")) {
                        UIPasteboard.general.string = gen
                        store.showToast(OrbitL10n.tr("Recovery Key copied"))
                    }
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.accentSky)
                }
                Text(gen)
                    .font(OrbitTypography.code(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
            }
            .padding(10)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }

        SecureField(
            status.remoteVaultExists
                ? OrbitL10n.tr("Sync Passphrase or Recovery Key")
                : OrbitL10n.tr("Create Sync Passphrase"),
            text: $cloudPassphraseInput
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .padding(10)
        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

        if !status.remoteVaultExists && cloudGeneratedKey == nil {
            SecureField(OrbitL10n.tr("Confirm Sync Passphrase"), text: $cloudConfirmPassphraseInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }

        HStack(spacing: OrbitSpacing.sm) {
            Button {
                if !status.remoteVaultExists && cloudGeneratedKey == nil && cloudPassphraseInput != cloudConfirmPassphraseInput {
                    store.cloudSyncError = OrbitL10n.tr("Sync Passphrases do not match.")
                    return
                }
                store.unlockCloudSyncWithPassphrase(cloudPassphraseInput)
            } label: {
                Text(store.cloudSyncBusy
                    ? OrbitL10n.tr("Unlocking…")
                    : (status.remoteVaultExists ? OrbitL10n.tr("Unlock & Sync") : OrbitL10n.tr("Encrypt & Sync")))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.onPrimary)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(store.cloudSyncBusy)

            if !status.remoteVaultExists {
                Button(OrbitL10n.tr("Generate Key")) {
                    let rec = store.generateCloudSyncPassphrase()
                    cloudGeneratedKey = rec
                    cloudPassphraseInput = rec
                    cloudConfirmPassphraseInput = rec
                }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.accentSky)
            }
        }
    }

    @ViewBuilder
    private func readyContent(_ status: FfiCloudSyncStatus) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("@\(status.accountLogin ?? "github")")
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text("\(status.syncedHostCount) hosts · \(status.syncedProjectCount) projects · rev #\(status.lastVaultRevision)")
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
            Spacer()
            Button {
                OrbitHaptics.trigger(.action)
                store.syncCloudNow()
            } label: {
                HStack(spacing: 4) {
                    if store.cloudSyncBusy {
                        OrbitSpinnerRingView(color: palette.onPrimary, size: 12)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    Text(OrbitL10n.tr("Sync"))
                }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.onPrimary)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .background(palette.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(store.cloudSyncBusy)
        }

        OrbitHairline()

        Toggle(isOn: Binding(
            get: { status.autoSyncEnabled },
            set: { store.setCloudAutoSync($0) }
        )) {
            Text(OrbitL10n.tr("Auto-sync changes"))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
        }
        .tint(palette.direct)

        Toggle(isOn: Binding(
            get: { !status.instantUnlockEnabled },
            set: { store.setCloudSyncManualPassphraseMode($0) }
        )) {
            VStack(alignment: .leading, spacing: 1) {
                Text(OrbitL10n.tr("Require manual passphrase"))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("Off = new devices auto-unlock cleanly via Dual-Gist."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .tint(palette.direct)

        OrbitHairline()

        HStack {
            Button(OrbitL10n.tr("Copy Link URI")) {
                if let uri = store.exportCloudSyncDeviceLinkUri() {
                    UIPasteboard.general.string = uri
                    OrbitHaptics.trigger(.selection)
                    store.showToast(OrbitL10n.tr("Device Link URI copied — keep secret"))
                } else {
                    store.showToast(OrbitL10n.tr("Unlock Cloud Sync first"), isWarning: true)
                }
            }
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.accentSky)

            if let gistUrl = status.gistHtmlUrl, let url = URL(string: gistUrl), !gistUrl.isEmpty {
                Text("·").foregroundStyle(palette.fgMuted)
                Button(OrbitL10n.tr("View Secret Gist")) {
                    UIApplication.shared.open(url)
                }
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.accentSky)
            }
            Spacer()
            Button(OrbitL10n.tr("Sign Out")) {
                store.logoutCloudSync(clearLocalHosts: false)
            }
            .font(OrbitTypography.meta(.semibold))
            .foregroundStyle(palette.danger)
        }
    }
}

// MARK: - Group 3: Agents & Safety Subpages (Agents & Models, Permissions & Guardian, Usage & Quotas)

struct OrbitSettingsAgentsModelsPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum ExpandedDefaultPicker: Equatable {
        case provider
        case model
        case effort
    }

    @State private var expandedPicker: ExpandedDefaultPicker? = nil
    @State private var showAllProviders: Bool = false
    @State private var acpAgents: [FfiAcpAgentAvailability] = []
    @State private var loadingRegistry: Bool = false
    @State private var testingAgentId: String? = nil
    @State private var isAddCustomAcpPresented: Bool = false
    @State private var confirmDeleteAcp: FfiAcpAgentAvailability? = nil
    @State private var scopeNonce: UInt64 = 0

    private var hostDetail: FfiHostDetail? {
        guard !hostId.isEmpty else { return store.currentHostDetail }
        return store.hostDetailsByHostId[hostId] ?? (hostId == store.selectedHostId ? store.currentHostDetail : nil)
    }

    private var hostCard: FfiHostCard? {
        store.hosts.first(where: { $0.hostId == hostId }) ?? store.activeHost
    }

    private var allProviderCatalogs: [FfiProviderModelCatalog] {
        var raw = hostDetail?.providerCatalogs ?? []
        if raw.isEmpty, let core = store.core {
            raw = core.fallbackProviderCatalogs()
        }
        var seen: Set<FfiProviderKind> = []
        var out: [FfiProviderModelCatalog] = []
        for cat in raw where seen.insert(cat.provider).inserted {
            out.append(cat)
        }
        if out.isEmpty {
            for prov in [FfiProviderKind.claudeCode, .codex, .antigravity] {
                out.append(store.catalog(for: prov))
            }
        }
        return out
    }

    private var installedProviderKinds: [FfiProviderKind] {
        let raw = hostDetail?.host.availableProviders ?? hostCard?.availableProviders ?? []
        var seen: Set<FfiProviderKind> = []
        return raw.filter { seen.insert($0).inserted }
    }

    private var installedProviderCatalogs: [FfiProviderModelCatalog] {
        let all = allProviderCatalogs
        let installed = installedProviderKinds
        guard !installed.isEmpty else { return all }
        let byProv = Dictionary(uniqueKeysWithValues: all.map { ($0.provider, $0) })
        return installed.map { prov in
            byProv[prov] ?? FfiProviderModelCatalog(
                provider: prov,
                models: [],
                configuredDefaultModel: nil,
                configuredDefaultEffort: nil
            )
        }
    }

    private var selectableProviders: [FfiProviderModelCatalog] {
        let installed = installedProviderCatalogs
        return installed.isEmpty ? allProviderCatalogs : installed
    }

    private var displayedCatalogs: [FfiProviderModelCatalog] {
        showAllProviders ? allProviderCatalogs : installedProviderCatalogs
    }

    private var hasHiddenUninstalledProviders: Bool {
        !installedProviderKinds.isEmpty && allProviderCatalogs.count > installedProviderCatalogs.count
    }

    private var activeProviderCatalog: FfiProviderModelCatalog {
        if let match = allProviderCatalogs.first(where: { $0.provider == store.selectedProvider }) {
            return match
        }
        return store.catalog(for: store.selectedProvider)
    }

    private var activeModels: [FfiProviderModelSpec] {
        activeProviderCatalog.models
    }

    private var activeModelLabel: String {
        if let raw = store.selectedModel, !raw.isEmpty {
            if let spec = activeModels.first(where: { $0.id == raw }), !spec.label.isEmpty {
                return spec.label
            }
            return raw
        }
        return OrbitL10n.tr("Default")
    }

    private var availableEfforts: [FfiReasoningEffort] {
        let spec: FfiProviderModelSpec? = {
            if let raw = store.selectedModel {
                if let match = activeModels.first(where: { $0.id == raw }) {
                    return match
                }
            }
            return activeModels.first(where: { $0.isDefault }) ?? activeModels.first
        }()
        if let spec, !spec.thinkingOptions.isEmpty {
            var seen: Set<FfiReasoningEffort> = []
            return spec.thinkingOptions.map(\.effort).filter { seen.insert($0).inserted }
        }
        return [.low, .medium, .high, .xhigh]
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                // 1. Default Composer Provider / Model / Effort (ALL 3 interactive — H-56)
                defaultsSection

                // 2. Installed Providers Catalog (refresh via pull-to-refresh)
                providersCatalogSection

                // 3. ACP Registry (refresh via pull-to-refresh; Add via modal sheet; Test via Toast)
                acpRegistrySection
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, OrbitSpacing.lg)
        }
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await refreshAll(force: true)
            }
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Agents & Models"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(hostId)::\(rootEpoch)") {
            scopeNonce &+= 1
            expandedPicker = nil
            showAllProviders = false
            acpAgents = hostDetail?.acpAgents ?? []
            testingAgentId = nil
            await refreshAll(force: false)
        }
        .sheet(isPresented: $isAddCustomAcpPresented) {
            OrbitAddCustomAcpSheet(store: store, hostId: hostId) { updated in
                acpAgents = updated
            }
            .environment(\.orbitPalette, palette)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete custom ACP agent?"),
            isPresented: Binding(
                get: { confirmDeleteAcp != nil },
                set: { if !$0 { confirmDeleteAcp = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let item = confirmDeleteAcp {
                Button(OrbitL10n.fmt("Delete %@", item.spec.name), role: .destructive) {
                    confirmDeleteAcp = nil
                    deleteCustomAcp(agentId: item.spec.id)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { confirmDeleteAcp = nil }
        }
    }

    private var defaultsSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Default Composer"))

            VStack(spacing: 0) {
                // Row 1: Provider
                VStack(spacing: 0) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            expandedPicker = (expandedPicker == .provider) ? nil : .provider
                        }
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Text(OrbitL10n.tr("Provider"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer(minLength: OrbitSpacing.sm)
                            OrbitProviderIcon(provider: store.selectedProvider, size: 15)
                            Text(OrbitFormatters.providerLabel(store.selectedProvider))
                                .font(OrbitTypography.code(.medium))
                                .foregroundStyle(palette.primary)
                                .lineLimit(1)
                            Image(systemName: expandedPicker == .provider ? "chevron.up" : "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .frame(minHeight: OrbitSpacing.hitTarget + 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if expandedPicker == .provider {
                        VStack(spacing: 2) {
                            ForEach(selectableProviders, id: \.provider) { cat in
                                let selected = cat.provider == store.selectedProvider
                                Button {
                                    selectDefaultProvider(cat.provider)
                                } label: {
                                    HStack(spacing: OrbitSpacing.sm) {
                                        OrbitProviderIcon(provider: cat.provider, size: 15)
                                        Text(OrbitFormatters.providerLabel(cat.provider))
                                            .font(OrbitTypography.meta(selected ? .semibold : .regular))
                                            .foregroundStyle(selected ? palette.primary : palette.fgPrimary)
                                        Spacer()
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(palette.primary)
                                        }
                                    }
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .frame(minHeight: 38)
                                    .background(
                                        selected ? palette.subtleFill : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.bottom, OrbitSpacing.sm)
                    }
                }

                OrbitHairline().padding(.leading, OrbitSpacing.lg)

                // Row 2: Model
                VStack(spacing: 0) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            expandedPicker = (expandedPicker == .model) ? nil : .model
                        }
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Text(OrbitL10n.tr("Model"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer(minLength: OrbitSpacing.sm)
                            Text(activeModelLabel)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                            Image(systemName: expandedPicker == .model ? "chevron.up" : "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .frame(minHeight: OrbitSpacing.hitTarget + 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if expandedPicker == .model {
                        VStack(spacing: 2) {
                            if activeModels.isEmpty {
                                Text(OrbitL10n.tr("No models reported for this provider yet."))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .padding(.vertical, OrbitSpacing.xs)
                            } else {
                                ForEach(activeModels, id: \.id) { spec in
                                    let selected = store.selectedModel == spec.id
                                    Button {
                                        selectDefaultModel(spec.id)
                                    } label: {
                                        HStack(spacing: OrbitSpacing.sm) {
                                            Text(spec.label.isEmpty ? spec.id : spec.label)
                                                .font(OrbitTypography.meta(selected ? .semibold : .regular))
                                                .foregroundStyle(selected ? palette.primary : palette.fgPrimary)
                                                .lineLimit(1)
                                            Spacer()
                                            if selected {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundStyle(palette.primary)
                                            }
                                        }
                                        .padding(.horizontal, OrbitSpacing.md)
                                        .frame(minHeight: 38)
                                        .background(
                                            selected ? palette.subtleFill : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.bottom, OrbitSpacing.sm)
                    }
                }

                OrbitHairline().padding(.leading, OrbitSpacing.lg)

                // Row 3: Effort
                VStack(spacing: 0) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            expandedPicker = (expandedPicker == .effort) ? nil : .effort
                        }
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Text(OrbitL10n.tr("Effort"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer(minLength: OrbitSpacing.sm)
                            Text(store.selectedEffort.map { OrbitFormatters.compactEffortLabel($0) } ?? OrbitL10n.tr("Default"))
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                            Image(systemName: expandedPicker == .effort ? "chevron.up" : "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .frame(minHeight: OrbitSpacing.hitTarget + 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if expandedPicker == .effort {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: OrbitSpacing.xs + 2) {
                                ForEach(availableEfforts, id: \.self) { effort in
                                    let selected = store.selectedEffort == effort
                                    Button {
                                        selectDefaultEffort(effort)
                                    } label: {
                                        Text(OrbitFormatters.compactEffortLabel(effort))
                                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                            .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                            .padding(.horizontal, 12)
                                            .frame(minHeight: 32)
                                            .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.bottom, OrbitSpacing.md)
                        }
                    }
                }
            }
            .orbitGroupedInsetCard()
            .orbitSettingsFocusHighlight("agents_models", activeFocusKey: focusKey)
        }
    }

    private var providersCatalogSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Installed Providers"))

            if displayedCatalogs.isEmpty {
                OrbitSettingsEmptyCard(
                    icon: "cpu",
                    title: OrbitL10n.tr("No Provider Catalogs"),
                    subtitle: OrbitL10n.tr("Pull down to refresh installed providers from your host.")
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(displayedCatalogs.enumerated()), id: \.element.provider) { idx, cat in
                        if idx > 0 {
                            OrbitHairline().padding(.leading, 48)
                        }
                        let selected = cat.provider == store.selectedProvider
                        Button {
                            selectDefaultProvider(cat.provider)
                        } label: {
                            HStack(spacing: OrbitSpacing.md) {
                                OrbitProviderIcon(provider: cat.provider, size: 18)
                                    .frame(width: 22, alignment: .center)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(OrbitFormatters.providerLabel(cat.provider))
                                        .font(OrbitTypography.subhead(.medium))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(cat.models.count == 1
                                        ? OrbitL10n.tr("1 model")
                                        : OrbitL10n.fmt("%d models", cat.models.count))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(palette.primary)
                                }
                            }
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.vertical, 10)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if hasHiddenUninstalledProviders {
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        Button {
                            OrbitHaptics.trigger(.selection)
                            showAllProviders.toggle()
                        } label: {
                            Text(showAllProviders
                                ? OrbitL10n.tr("Show Installed Only")
                                : OrbitL10n.tr("Show All Providers"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .orbitGroupedInsetCard()
            }
        }
    }

    private var acpRegistrySection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack(spacing: OrbitSpacing.sm) {
                Text(OrbitL10n.tr("ACP Registry"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .textCase(.uppercase)
                Spacer()
                if !hostId.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        isAddCustomAcpPresented = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text(OrbitL10n.tr("Add"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, OrbitSpacing.xs)

            if hostId.isEmpty {
                OrbitSettingsEmptyCard(
                    icon: "cpu",
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Pair or select a host to manage ACP agents.")
                )
            } else if loadingRegistry && acpAgents.isEmpty {
                OrbitSettingsLoadingCard()
            } else if acpAgents.isEmpty {
                OrbitSettingsEmptyCard(
                    icon: "terminal",
                    title: OrbitL10n.tr("No ACP Agents"),
                    subtitle: OrbitL10n.tr("Pull down to refresh the registry or add a custom ACP agent.")
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(acpAgents.enumerated()), id: \.element.spec.id) { idx, item in
                        if idx > 0 {
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        }
                        HStack(spacing: OrbitSpacing.sm) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(item.spec.name)
                                        .font(OrbitTypography.subhead(.medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Text(item.installed ? OrbitL10n.tr("Installed") : OrbitL10n.tr("Not Installed"))
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(item.installed ? palette.direct : palette.fgMuted)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(
                                            (item.installed ? palette.direct : palette.fgMuted).opacity(0.12),
                                            in: Capsule()
                                        )
                                }
                                let cmdLine = ([item.spec.command] + item.spec.args).joined(separator: " ")
                                Text(cmdLine)
                                    .font(OrbitTypography.code(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                testAcpAgent(agentId: item.spec.id)
                            } label: {
                                if testingAgentId == item.spec.id {
                                    OrbitSpinnerRingView(color: palette.primary, size: 12)
                                        .frame(width: 44, height: 30)
                                } else {
                                    Text(OrbitL10n.tr("Test"))
                                        .font(OrbitTypography.meta(.semibold))
                                        .foregroundStyle(palette.primary)
                                        .padding(.horizontal, 10)
                                        .frame(height: 30)
                                        .background(palette.subtleFill, in: Capsule())
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(testingAgentId != nil)

                            if item.spec.source == .custom {
                                Button {
                                    confirmDeleteAcp = item
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(palette.danger)
                                        .frame(width: 30, height: 30)
                                        .background(palette.subtleFill, in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 11)
                    }
                }
                .orbitGroupedInsetCard()
            }
        }
    }

    private func selectDefaultProvider(_ provider: FfiProviderKind) {
        OrbitHaptics.trigger(.selection)
        let cat = allProviderCatalogs.first(where: { $0.provider == provider }) ?? store.catalog(for: provider)
        let defaultModel = cat.configuredDefaultModel ?? cat.models.first(where: { $0.isDefault })?.id ?? cat.models.first?.id
        let defaultEffort = cat.configuredDefaultEffort
        if store.selectedAgentId != nil && store.activeAgent == nil {
            store.selectedProvider = provider
            store.selectedModel = defaultModel
            store.selectedEffort = defaultEffort
        } else {
            store.applyModelSelection(provider: provider, modelId: defaultModel, effort: defaultEffort)
        }
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            if expandedPicker == .provider { expandedPicker = nil }
        }
    }

    private func selectDefaultModel(_ modelId: String) {
        OrbitHaptics.trigger(.selection)
        if store.selectedAgentId != nil && store.activeAgent == nil {
            store.selectedModel = modelId
        } else {
            store.applyModelSelection(provider: store.selectedProvider, modelId: modelId, effort: store.selectedEffort)
        }
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            if expandedPicker == .model { expandedPicker = nil }
        }
    }

    private func selectDefaultEffort(_ effort: FfiReasoningEffort) {
        OrbitHaptics.trigger(.selection)
        if store.selectedAgentId != nil && store.activeAgent == nil {
            store.selectedEffort = effort
        } else {
            store.applyModelSelection(provider: store.selectedProvider, modelId: store.selectedModel, effort: effort)
        }
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            if expandedPicker == .effort { expandedPicker = nil }
        }
    }

    @MainActor
    private func refreshAll(force: Bool) async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        loadingRegistry = true

        _ = await store.runScopedCoreRpc(hostId: target) { core, hid in
            core.refreshProviderModels(hostId: hid, forceRefresh: force)
        }
        store.reloadHostDetail(target)

        let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid -> [FfiAcpAgentAvailability] in
            if force {
                return try core.refreshAcpRegistry(hostId: hid, registryUrl: nil).agents
            }
            let local = core.listAcpAgents(hostId: hid)
            if !local.isEmpty {
                return local
            }
            return try core.refreshAcpRegistry(hostId: hid, registryUrl: nil).agents
        }
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        loadingRegistry = false
        switch outcome {
        case let .success(list):
            acpAgents = list
        case .stale:
            break
        case let .failure(msg):
            if force {
                store.showToast(msg, isWarning: true)
            }
        }
    }

    @MainActor
    private func testAcpAgent(agentId: String) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, testingAgentId == nil else { return }
        let capturedNonce = scopeNonce
        testingAgentId = agentId
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.testAcpAgent(hostId: hid, agentId: agentId, cwd: nil)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            testingAgentId = nil
            switch outcome {
            case let .success(probe):
                if probe.ok {
                    OrbitHaptics.trigger(.success)
                    store.showToast(OrbitL10n.fmt("%@ ready · %dms", probe.agentId, Int(probe.latencyMs)))
                } else {
                    OrbitHaptics.trigger(.warning)
                    let detail = probe.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = detail.isEmpty
                        ? OrbitL10n.fmt("%@ test failed", probe.agentId)
                        : OrbitL10n.fmt("%@ failed: %@", probe.agentId, detail)
                    store.showToast(msg, isWarning: true)
                }
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }

    @MainActor
    private func deleteCustomAcp(agentId: String) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.deleteCustomAcpAgent(hostId: hid, agentId: agentId)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(updated):
                acpAgents = updated
                OrbitHaptics.trigger(.warning)
                store.showToast(OrbitL10n.tr("ACP agent removed"))
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }
}

private struct OrbitAddCustomAcpSheet: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let onSaved: ([FfiAcpAgentAvailability]) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var agentId = ""
    @State private var name = ""
    @State private var command = ""
    @State private var argsText = ""
    @State private var saving = false
    @State private var formError: String? = nil

    private var canSave: Bool {
        !saving
            && !agentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if let err = formError, !err.isEmpty {
                        OrbitSettingsErrorCard(message: err)
                    }

                    VStack(spacing: 0) {
                        fieldRow(label: OrbitL10n.tr("Agent ID"), placeholder: "my-acp-agent", text: $agentId, isMono: true)
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        fieldRow(label: OrbitL10n.tr("Display Name"), placeholder: "My ACP Agent", text: $name, isMono: false)
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        fieldRow(label: OrbitL10n.tr("Command"), placeholder: "npx", text: $command, isMono: true)
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        fieldRow(label: OrbitL10n.tr("Arguments"), placeholder: "-y @example/acp-agent", text: $argsText, isMono: true)
                    }
                    .orbitGroupedInsetCard()
                }
                .padding(OrbitSpacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Add Custom ACP Agent"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(OrbitL10n.tr("Cancel")) { dismiss() }
                        .foregroundStyle(palette.fgSecondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Save")) { saveAgent() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                        .disabled(!canSave)
                }
            }
        }
    }

    private func fieldRow(label: String, placeholder: String, text: Binding<String>, isMono: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
            TextField(placeholder, text: text)
                .font(isMono ? OrbitTypography.code(.regular) : OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 30)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 10)
    }

    @MainActor
    private func saveAgent() {
        guard canSave else { return }
        saving = true
        formError = nil
        let args = argsText.split(whereSeparator: \.isWhitespace).map(String.init)
        let spec = FfiAcpAgentSpec(
            id: agentId.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            description: "",
            command: command.trimmingCharacters(in: .whitespacesAndNewlines),
            args: args,
            env: [:],
            installHint: nil,
            homepage: nil,
            version: nil,
            source: .custom,
            enabled: true
        )
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.upsertCustomAcpAgent(hostId: hid, spec: spec)
            }
            saving = false
            switch outcome {
            case let .success(updated):
                OrbitHaptics.trigger(.success)
                onSaved(updated)
                store.showToast(OrbitL10n.tr("Custom ACP agent saved"))
                dismiss()
            case .stale:
                dismiss()
            case let .failure(msg):
                formError = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}

struct OrbitSettingsPermissionsGuardianPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette

    @State private var loadedHostId: String?
    @State private var guardianLoadError: String?
    @State private var loadGeneration: UInt64 = 0
    @State private var guardianSnapshot: GuardianConfigSnapshotView? = nil
    @State private var rules: [PermissionRuleRecord] = []
    @State private var loading: Bool = false
    @State private var savingGuardian: Bool = false
    @State private var errorText: String? = nil
    @State private var isAddRulePresented: Bool = false
    @State private var confirmDeleteRule: PermissionRuleRecord? = nil
    @State private var scopeNonce: UInt64 = 0

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if hostId.isEmpty {
                    OrbitSettingsEmptyCard(
                        icon: "shield",
                        title: OrbitL10n.tr("No Host Selected"),
                        subtitle: OrbitL10n.tr("Pair or select a host to configure Guardian policy and rules.")
                    )
                } else {
                    if let err = errorText, !err.isEmpty {
                        OrbitSettingsErrorCard(message: err)
                    }

                    // 1. Guardian Policy (NO duplicate Default Permission Mode — exclusively in General H-55!)
                    if let error = guardianLoadError {
                        OrbitSettingsErrorCard(message: error)
                    }
                    guardianSection

                    // 2. Recent Guardian Audits
                    if let audits = guardianSnapshot?.recentAudits, !audits.isEmpty {
                        recentAuditsSection(Array(audits.prefix(6)))
                    }

                    // 3. Saved Permission Rules
                    permissionRulesSection
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, OrbitSpacing.lg)
        }
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await loadAll()
            }
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Permissions & Guardian"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(hostId)::\(rootEpoch)") {
            scopeNonce &+= 1
            if loadedHostId != hostId {
                loadedHostId = hostId
                guardianSnapshot = (hostId == store.selectedHostId) ? store.guardianConfigSnapshot : nil
                rules = (hostId == store.selectedHostId) ? store.permissionRules : []
            }
            errorText = nil
            guardianLoadError = nil
            await loadAll()
        }
        .sheet(isPresented: $isAddRulePresented) {
            OrbitAddPermissionRuleSheet(store: store, hostId: hostId) { saved in
                if let idx = rules.firstIndex(where: { $0.id == saved.id }) {
                    rules[idx] = saved
                } else {
                    rules.insert(saved, at: 0)
                }
                if hostId == store.selectedHostId {
                    store.permissionRules = rules
                }
            }
            .environment(\.orbitPalette, palette)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete permission rule?"),
            isPresented: Binding(
                get: { confirmDeleteRule != nil },
                set: { if !$0 { confirmDeleteRule = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let rule = confirmDeleteRule {
                Button(OrbitL10n.fmt("Delete \"%@\"", rule.pattern), role: .destructive) {
                    confirmDeleteRule = nil
                    deleteRule(ruleId: rule.id)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { confirmDeleteRule = nil }
        }
    }

    @ViewBuilder
    private var guardianSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Guardian Policy"))

            if loading && guardianSnapshot == nil {
                OrbitSettingsLoadingCard()
            } else if let cfg = guardianSnapshot?.config {
                VStack(spacing: 0) {
                    Toggle(OrbitL10n.tr("Enable Guardian"), isOn: Binding(
                        get: { cfg.enabled },
                        set: { val in
                            var next = cfg
                            next.enabled = val
                            saveGuardian(next)
                        }
                    ))
                    .font(OrbitTypography.subhead(.medium))
                    .tint(palette.direct)
                    .disabled(savingGuardian)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 11)

                    if cfg.enabled {
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)

                        HStack(spacing: OrbitSpacing.sm) {
                            Text(OrbitL10n.tr("Max Auto-Approve Risk"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            HStack(spacing: 6) {
                                riskChip(label: OrbitL10n.tr("Low"), level: .low, current: cfg.autoApproveMaxRisk) {
                                    var next = cfg
                                    next.autoApproveMaxRisk = .low
                                    saveGuardian(next)
                                }
                                riskChip(label: OrbitL10n.tr("Medium"), level: .medium, current: cfg.autoApproveMaxRisk) {
                                    var next = cfg
                                    next.autoApproveMaxRisk = .medium
                                    saveGuardian(next)
                                }
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 10)

                        OrbitHairline().padding(.leading, OrbitSpacing.lg)

                        Toggle(OrbitL10n.tr("Auto-Approve Read-Only Tools"), isOn: Binding(
                            get: { cfg.allowReadOnlyTools },
                            set: { val in
                                var next = cfg
                                next.allowReadOnlyTools = val
                                saveGuardian(next)
                            }
                        ))
                        .font(OrbitTypography.subhead(.regular))
                        .tint(palette.direct)
                        .disabled(savingGuardian)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 10)

                        OrbitHairline().padding(.leading, OrbitSpacing.lg)

                        Toggle(OrbitL10n.tr("Auto-Approve Workspace Tests"), isOn: Binding(
                            get: { cfg.allowWorkspaceTests },
                            set: { val in
                                var next = cfg
                                next.allowWorkspaceTests = val
                                saveGuardian(next)
                            }
                        ))
                        .font(OrbitTypography.subhead(.regular))
                        .tint(palette.direct)
                        .disabled(savingGuardian)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 10)

                        OrbitHairline().padding(.leading, OrbitSpacing.lg)

                        Toggle(OrbitL10n.tr("LLM Tier-2 Classifier"), isOn: Binding(
                            get: { cfg.llmTier2Enabled },
                            set: { val in
                                var next = cfg
                                next.llmTier2Enabled = val
                                saveGuardian(next)
                            }
                        ))
                        .font(OrbitTypography.subhead(.regular))
                        .tint(palette.direct)
                        .disabled(savingGuardian)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 10)
                    }
                }
                .orbitGroupedInsetCard()
                .orbitSettingsFocusHighlight("permissions_guardian", activeFocusKey: focusKey)
            } else {
                OrbitSettingsEmptyCard(
                    icon: "shield",
                    title: OrbitL10n.tr("Guardian Unavailable"),
                    subtitle: OrbitL10n.tr("Pull down to reload Guardian policy from this host.")
                )
            }
        }
    }

    private func riskChip(
        label: String,
        level: GuardianRiskLevel,
        current: GuardianRiskLevel,
        action: @escaping () -> Void
    ) -> some View {
        let selected = current == level
        return Button(action: action) {
            Text(label)
                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(savingGuardian)
    }

    private func recentAuditsSection(_ audits: [GuardianAuditEntry]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Recent Guardian Audits"))
            VStack(spacing: 0) {
                ForEach(Array(audits.enumerated()), id: \.element.id) { idx, audit in
                    if idx > 0 {
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    }
                    let decision = audit.assessment.decision
                    let color: Color = {
                        switch decision {
                        case .autoAllow: return palette.direct
                        case .autoDeny: return palette.danger
                        case .requireHuman: return palette.warning
                        }
                    }()
                    let label: String = {
                        switch decision {
                        case .autoAllow: return OrbitL10n.tr("Allow")
                        case .autoDeny: return OrbitL10n.tr("Deny")
                        case .requireHuman: return OrbitL10n.tr("Ask")
                        }
                    }()
                    HStack(spacing: OrbitSpacing.sm) {
                        Text(label)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(color)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(color.opacity(0.14), in: Capsule())

                        VStack(alignment: .leading, spacing: 2) {
                            Text(audit.targetSummary.isEmpty ? audit.toolName : audit.targetSummary)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text(audit.assessment.reason)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 10)
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    private var permissionRulesSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack {
                Text(OrbitL10n.tr("Permission Rules"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .textCase(.uppercase)
                Spacer()
                Button {
                    OrbitHaptics.trigger(.selection)
                    isAddRulePresented = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                        Text(OrbitL10n.tr("Add"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .background(palette.elevated, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, OrbitSpacing.xs)

            if rules.isEmpty && !loading {
                OrbitSettingsEmptyCard(
                    icon: "list.bullet.rectangle",
                    title: OrbitL10n.tr("No Permission Rules"),
                    subtitle: OrbitL10n.tr("Add allow or deny rules for shell commands, file paths, or MCP tools.")
                )
            } else if !rules.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(rules.enumerated()), id: \.element.id) { idx, rule in
                        if idx > 0 {
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        }
                        HStack(spacing: OrbitSpacing.sm) {
                            let isAllow = rule.decision == .allow
                            let color = isAllow ? palette.direct : palette.danger
                            Text(isAllow ? OrbitL10n.tr("Allow") : OrbitL10n.tr("Deny"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(color)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(color.opacity(0.14), in: Capsule())

                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.pattern)
                                    .font(OrbitTypography.code(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(2)
                                Text("\(toolKindLabel(rule.toolKind)) · \(rule.scopeKind == .project ? OrbitL10n.tr("Project") : OrbitL10n.tr("Host")) · \(rule.matchCount) hits")
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                confirmDeleteRule = rule
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(palette.danger)
                                    .frame(width: 32, height: 32)
                                    .background(palette.subtleFill, in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 11)
                    }
                }
                .orbitGroupedInsetCard()
            }
        }
    }

    private func toolKindLabel(_ kind: PermissionRuleToolKind) -> String {
        switch kind {
        case .shell: return OrbitL10n.tr("Shell")
        case .fileWrite: return OrbitL10n.tr("File Write")
        case .fileRead: return OrbitL10n.tr("File Read")
        case .mcpTool: return OrbitL10n.tr("MCP Tool")
        case .network: return OrbitL10n.tr("Network")
        case .any: return OrbitL10n.tr("Any")
        }
    }

    @MainActor
    private func loadAll() async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        loadGeneration &+= 1
        let generation = loadGeneration
        loading = true
        errorText = nil
        guardianLoadError = nil
        let cwdParam: String? = (target == store.selectedHostId && store.activeCwd != "~") ? store.activeCwd : nil

        let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
            let guardian = Result { try core.getGuardianConfig(hostId: hid) }
            let fetchedRules = Result { try core.listPermissionRules(hostId: hid, projectCwd: cwdParam) }
            return (guardian, fetchedRules)
        }
        guard scopeNonce == capturedNonce, loadGeneration == generation else { return }
        loading = false
        guard !Task.isCancelled else { return }
        switch outcome {
        case let .success((guardian, fetchedRules)):
            switch guardian {
            case let .success(snapshot):
                guardianSnapshot = snapshot
                if target == store.selectedHostId { store.guardianConfigSnapshot = snapshot }
            case let .failure(error):
                guardianLoadError = OrbitL10n.fmt("Could not load Guardian policy: %@", OrbitErrorFormatter.humanize(error))
            }
            switch fetchedRules {
            case let .success(confirmedRules):
                rules = confirmedRules
                if target == store.selectedHostId { store.permissionRules = confirmedRules }
            case let .failure(error):
                errorText = OrbitErrorFormatter.humanize(error)
            }
        case .stale:
            break
        case let .failure(error):
            guardianLoadError = OrbitL10n.fmt("Could not load Guardian policy: %@", error)
            errorText = error
        }
    }

    @MainActor
    private func saveGuardian(_ config: GuardianPolicyConfig) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !savingGuardian else { return }
        let capturedNonce = scopeNonce
        savingGuardian = true
        errorText = nil
        OrbitHaptics.trigger(.selection)
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.updateGuardianConfig(hostId: hid, config: config)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            savingGuardian = false
            switch outcome {
            case let .success(snap):
                guardianSnapshot = snap
                if target == store.selectedHostId {
                    store.guardianConfigSnapshot = snap
                }
                OrbitHaptics.trigger(.success)
            case .stale:
                break
            case let .failure(msg):
                errorText = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }

    @MainActor
    private func deleteRule(ruleId: String) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.deletePermissionRule(hostId: hid, ruleId: ruleId)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case .success:
                rules.removeAll { $0.id == ruleId }
                if target == store.selectedHostId {
                    store.permissionRules = rules
                }
                OrbitHaptics.trigger(.warning)
                store.showToast(OrbitL10n.tr("Rule removed"))
            case .stale:
                break
            case let .failure(msg):
                errorText = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}

private struct OrbitAddPermissionRuleSheet: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let onSaved: (PermissionRuleRecord) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var pattern = ""
    @State private var decision: PermissionRuleDecision = .allow
    @State private var toolKind: PermissionRuleToolKind = .shell
    @State private var scopeKind: PermissionRuleScopeKind = .host
    @State private var selectedProjectCwd = ""
    @State private var note = ""
    @State private var saving = false
    @State private var formError: String? = nil

    private var availableProjectCwds: [String] {
        orbitCollectHostProjectCwds(store: store, hostId: hostId)
    }

    private var resolvedProjectCwd: String? {
        let clean = selectedProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, clean != "~", availableProjectCwds.contains(clean) {
            return clean
        }
        if hostId == store.selectedHostId {
            let active = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if !active.isEmpty, active != "~" {
                return active
            }
        }
        return availableProjectCwds.first
    }

    private var canSubmitRule: Bool {
        guard !saving, !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if scopeKind == .project {
            return resolvedProjectCwd != nil
        }
        return true
    }

    private var patternKind: PermissionRulePatternKind {
        switch toolKind {
        case .shell: return .commandPrefix
        case .fileWrite, .fileRead: return .pathGlob
        case .mcpTool, .network, .any: return .toolName
        }
    }

    private var patternPlaceholder: String {
        switch toolKind {
        case .shell: return "cargo test"
        case .fileWrite, .fileRead: return "src/**/*.rs"
        case .mcpTool, .network, .any: return "orbit_*"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if let err = formError, !err.isEmpty {
                        OrbitSettingsErrorCard(message: err)
                    }

                    VStack(spacing: 0) {
                        HStack {
                            Text(OrbitL10n.tr("Decision"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            Picker("", selection: $decision) {
                                Text(OrbitL10n.tr("Allow")).tag(PermissionRuleDecision.allow)
                                Text(OrbitL10n.tr("Deny")).tag(PermissionRuleDecision.deny)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 164)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 10)

                        OrbitHairline().padding(.leading, OrbitSpacing.lg)

                        HStack {
                            Text(OrbitL10n.tr("Tool"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            Picker("", selection: $toolKind) {
                                Text(OrbitL10n.tr("Shell")).tag(PermissionRuleToolKind.shell)
                                Text(OrbitL10n.tr("File Write")).tag(PermissionRuleToolKind.fileWrite)
                                Text(OrbitL10n.tr("File Read")).tag(PermissionRuleToolKind.fileRead)
                                Text(OrbitL10n.tr("MCP Tool")).tag(PermissionRuleToolKind.mcpTool)
                                Text(OrbitL10n.tr("Network")).tag(PermissionRuleToolKind.network)
                                Text(OrbitL10n.tr("Any")).tag(PermissionRuleToolKind.any)
                            }
                            .pickerStyle(.menu)
                            .tint(palette.fgPrimary)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 8)

                        OrbitHairline().padding(.leading, OrbitSpacing.lg)

                        HStack {
                            Text(OrbitL10n.tr("Scope"))
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            Picker("", selection: $scopeKind) {
                                Text(OrbitL10n.tr("Host")).tag(PermissionRuleScopeKind.host)
                                Text(OrbitL10n.tr("Project")).tag(PermissionRuleScopeKind.project)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 164)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 10)

                        if scopeKind == .project {
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            if let projectCwd = resolvedProjectCwd {
                                HStack(spacing: OrbitSpacing.sm) {
                                    Text(OrbitL10n.tr("Project"))
                                        .font(OrbitTypography.subhead(.regular))
                                        .foregroundStyle(palette.fgPrimary)
                                    Spacer(minLength: OrbitSpacing.sm)
                                    if availableProjectCwds.count > 1 {
                                        Picker("", selection: Binding(
                                            get: { projectCwd },
                                            set: { selectedProjectCwd = $0 }
                                        )) {
                                            ForEach(availableProjectCwds, id: \.self) { cwd in
                                                Text(OrbitFormatters.shortPath(cwd)).tag(cwd)
                                            }
                                        }
                                        .pickerStyle(.menu)
                                        .tint(palette.primary)
                                    } else {
                                        Text(OrbitFormatters.shortPath(projectCwd))
                                            .font(OrbitTypography.code(.regular))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.vertical, 10)
                            } else {
                                Text(OrbitL10n.tr("No project directory is available on this host. Switch scope to Host or open a workspace first."))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.warning)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, OrbitSpacing.lg)
                                    .padding(.vertical, 10)
                            }
                        }

                        OrbitHairline().padding(.leading, OrbitSpacing.lg)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("Pattern"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                            TextField(patternPlaceholder, text: $pattern)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .frame(minHeight: 30)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 10)

                        OrbitHairline().padding(.leading, OrbitSpacing.lg)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("Note (Optional)"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                            TextField(OrbitL10n.tr("Reason for this rule"), text: $note)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .frame(minHeight: 30)
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 10)
                    }
                    .orbitGroupedInsetCard()
                }
                .padding(OrbitSpacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Add Permission Rule"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(OrbitL10n.tr("Cancel")) { dismiss() }
                        .foregroundStyle(palette.fgSecondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Save")) { saveRule() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                        .disabled(!canSubmitRule)
                }
            }
            .onAppear {
                if selectedProjectCwd.isEmpty, let initial = resolvedProjectCwd {
                    selectedProjectCwd = initial
                }
            }
        }
    }

    @MainActor
    private func saveRule() {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !saving else { return }
        let projectCwd: String?
        if scopeKind == .project {
            guard let resolved = resolvedProjectCwd, !resolved.isEmpty else {
                formError = OrbitL10n.tr("No project directory is available on this host. Switch scope to Host or open a workspace first.")
                OrbitHaptics.trigger(.warning)
                return
            }
            projectCwd = resolved
        } else {
            projectCwd = nil
        }
        saving = true
        formError = nil
        let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = UpsertPermissionRuleInput(
            id: nil,
            scopeKind: scopeKind,
            projectCwd: projectCwd,
            provider: nil,
            toolKind: toolKind,
            patternKind: patternKind,
            pattern: trimmed,
            decision: decision,
            source: .manual,
            note: cleanNote.isEmpty ? nil : cleanNote
        )
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.upsertPermissionRule(hostId: hid, rule: input)
            }
            saving = false
            switch outcome {
            case let .success(saved):
                OrbitHaptics.trigger(.success)
                onSaved(saved)
                store.showToast(OrbitL10n.tr("Rule saved"))
                dismiss()
            case .stale:
                dismiss()
            case let .failure(msg):
                formError = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}

struct OrbitSettingsUsageQuotasPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette

    @State private var selectedDays: UInt32 = 7
    @State private var snapshot: FfiUsageInsightsSnapshot? = nil
    @State private var loading: Bool = false
    @State private var errorText: String? = nil
    @State private var scopeNonce: UInt64 = 0

    private var quotas: [FfiProviderQuota] {
        guard !hostId.isEmpty else { return store.currentHostDetail?.quotas ?? [] }
        return store.hostDetailsByHostId[hostId]?.quotas
            ?? (hostId == store.selectedHostId ? store.currentHostDetail?.quotas : nil)
            ?? []
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                // Period switcher (7D / 30D)
                Picker("", selection: $selectedDays) {
                    Text(OrbitL10n.tr("7 Days")).tag(UInt32(7))
                    Text(OrbitL10n.tr("30 Days")).tag(UInt32(30))
                }
                .pickerStyle(.segmented)
                .orbitSettingsFocusHighlight("usage_quotas", activeFocusKey: focusKey)

                if hostId.isEmpty {
                    OrbitSettingsEmptyCard(
                        icon: "chart.bar",
                        title: OrbitL10n.tr("No Host Selected"),
                        subtitle: OrbitL10n.tr("Pair or select a host to inspect usage insights and quotas.")
                    )
                } else {
                    if loading && snapshot == nil {
                        OrbitSettingsLoadingCard()
                    }
                    if let err = errorText, !err.isEmpty {
                        OrbitSettingsErrorCard(message: err)
                    }

                    if let snap = snapshot {
                        summarySection(snap)
                        if !snap.byModel.isEmpty {
                            byModelSection(Array(snap.byModel.prefix(6)))
                        }
                        if !snap.byProject.isEmpty {
                            byProjectSection(Array(snap.byProject.prefix(5)))
                        }
                        if !snap.forecasts.isEmpty {
                            forecastsSection(snap.forecasts)
                        }
                        if !snap.daily.isEmpty {
                            dailySection(Array(snap.daily.suffix(7)))
                        }
                    }

                    liveQuotasSection
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, OrbitSpacing.lg)
        }
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await loadUsage()
            }
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Usage & Quotas"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(hostId)::\(rootEpoch)::\(selectedDays)") {
            scopeNonce &+= 1
            snapshot = nil
            errorText = nil
            await loadUsage()
        }
    }

    private func summarySection(_ snap: FfiUsageInsightsSnapshot) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Summary"))
            VStack(spacing: 0) {
                usageMetricRow(label: OrbitL10n.tr("Total Spend"), value: formatUsd(snap.totalCostUsd), valueColor: palette.fgPrimary)
                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                usageMetricRow(label: OrbitL10n.tr("Cache Savings"), value: formatUsd(snap.totalCacheSavingsUsd), valueColor: palette.direct)
                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                let totalTokens = snap.totalInputTokens &+ snap.totalOutputTokens &+ snap.totalCacheReadTokens &+ snap.totalCacheWriteTokens
                usageMetricRow(
                    label: OrbitL10n.tr("Tokens & Turns"),
                    value: "\(formatTokenCompact(totalTokens)) · \(snap.totalTurns) turns",
                    valueColor: palette.fgMuted
                )
            }
            .orbitGroupedInsetCard()
        }
    }

    private func byModelSection(_ rows: [FfiUsageModelBreakdown]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("By Model"))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                    if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                    HStack(spacing: OrbitSpacing.sm) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.model)
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text("\(row.provider) · \(formatTokenCompact(row.inputTokens &+ row.outputTokens &+ row.cacheReadTokens &+ row.cacheWriteTokens))")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer(minLength: OrbitSpacing.sm)
                        Text(formatUsd(row.costUsd))
                            .font(OrbitTypography.code(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 10)
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    private func byProjectSection(_ rows: [FfiUsageProjectBreakdown]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("By Project"))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { idx, proj in
                    if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                    HStack(spacing: OrbitSpacing.sm) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OrbitFormatters.shortPath(proj.workspaceCwd))
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text("\(formatTokenCompact(proj.totalTokens)) · \(proj.turns) turns")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer(minLength: OrbitSpacing.sm)
                        Text(formatUsd(proj.costUsd))
                            .font(OrbitTypography.code(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 10)
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    private func forecastsSection(_ rows: [FfiQuotaDepletionForecast]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Depletion Forecasts"))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { idx, fc in
                    if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                    HStack(spacing: OrbitSpacing.sm) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(fc.provider) · \(fc.windowLabel)")
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text(String(format: "%.1f%%/h", fc.burnRatePctPerHour))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer(minLength: OrbitSpacing.sm)
                        Text("\(Int(fc.remainingPercent.rounded()))%")
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(fc.likelyToExhaustBeforeReset ? palette.warning : palette.direct)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 10)
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    private func dailySection(_ rows: [FfiUsageDailyPoint]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Daily Activity"))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { idx, pt in
                    if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                    HStack {
                        Text(pt.date)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                        Text("\(formatTokenCompact(pt.inputTokens &+ pt.outputTokens)) · \(formatUsd(pt.costUsd))")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .frame(minHeight: 40)
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    private var liveQuotasSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitSettingsSectionHeader(title: OrbitL10n.tr("Live Provider Quotas"))

            if quotas.isEmpty {
                OrbitSettingsEmptyCard(
                    icon: "gauge.medium",
                    title: OrbitL10n.tr("No Active Rate-Limit Windows"),
                    subtitle: OrbitL10n.tr("Pull down to query live provider quotas from your host.")
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(quotas.enumerated()), id: \.offset) { idx, quota in
                        if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                        quotaBlock(quota)
                    }
                }
                .orbitGroupedInsetCard()
            }
        }
    }

    private func quotaBlock(_ quota: FfiProviderQuota) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm + 2) {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitProviderIcon(provider: quota.provider, size: 15)
                Text(quota.providerLabel)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                if let account = quota.accountLabel, !account.isEmpty {
                    Text(account)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: OrbitSpacing.xs)
                if let credits = quota.creditsRemaining {
                    Text(formatUsd(credits))
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.direct)
                }
            }

            if let err = quota.error, !err.isEmpty {
                Text(err)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.warning)
            }

            if quota.windows.isEmpty && quota.error == nil {
                Text(OrbitL10n.tr("No active rate-limit windows"))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            } else {
                ForEach(Array(quota.windows.enumerated()), id: \.offset) { _, win in
                    quotaWindowBar(win)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.md)
    }

    private func quotaWindowBar(_ window: FfiQuotaWindow) -> some View {
        let clampedPct = min(100.0, max(0.0, Double(window.usedPercent)))
        let isRemainingStyle = window.label.localizedCaseInsensitiveContains("remaining")
        let normalizedUsedPct = isRemainingStyle ? (100.0 - clampedPct) : clampedPct
        let displayLabel = window.label
            .replacingOccurrences(of: " Limit Remaining", with: "")
            .replacingOccurrences(of: " Remaining", with: "")
        let barColor: Color = {
            if normalizedUsedPct >= 90 { return palette.danger }
            if normalizedUsedPct >= 70 { return palette.warning }
            return palette.direct
        }()

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: OrbitSpacing.xs) {
                Text(displayLabel)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                Spacer(minLength: OrbitSpacing.xs)
                if let reset = OrbitFormatters.resetCountdown(rfc3339: window.resetsAtRfc3339) {
                    Text(reset)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .fixedSize()
                }
                Text(isRemainingStyle ? "\(Int(clampedPct.rounded()))% left" : "\(Int(clampedPct.rounded()))% used")
                    .font(OrbitTypography.code(.medium))
                    .foregroundStyle(barColor)
                    .fixedSize()
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.subtleFill)
                        .frame(height: 3.5)
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(3.5, geo.size.width * CGFloat(clampedPct / 100.0)), height: 3.5)
                }
            }
            .frame(height: 3.5)
        }
    }

    private func usageMetricRow(label: String, value: String, valueColor: Color) -> some View {
        HStack {
            Text(label)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
            Spacer(minLength: OrbitSpacing.sm)
            Text(value)
                .font(OrbitTypography.code(.medium))
                .foregroundStyle(valueColor)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .frame(minHeight: OrbitSpacing.hitTarget)
    }

    private func formatUsd(_ value: Double) -> String {
        String(format: "$%.2f", value)
    }

    private func formatTokenCompact(_ count: UInt64) -> String {
        if count >= 1_000_000_000 {
            return String(format: "%.2fB", Double(count) / 1_000_000_000.0)
        }
        if count >= 1_000_000 {
            return String(format: "%.2fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    @MainActor
    private func loadUsage() async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        let days = selectedDays
        loading = true
        errorText = nil

        _ = await store.runScopedCoreRpc(hostId: target) { core, hid in
            core.refreshQuotas(hostId: hid)
        }
        let outcome = await store.fetchUsageInsights(hostId: target, days: days)
        store.reloadHostDetail(target)

        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        loading = false
        switch outcome {
        case let .success(snap):
            snapshot = snap
        case .stale:
            break
        case let .failure(msg):
            errorText = msg
        }
    }
}
