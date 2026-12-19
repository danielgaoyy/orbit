import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

// MARK: - Shared Off-Main QR Bitmap Generator (Single Reusable CIContext)

private final class OrbitQrCodeGenerator: @unchecked Sendable {
    static let shared = OrbitQrCodeGenerator()
    private let context = CIContext()

    func makeImage(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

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

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    var body: some View {
        let hosts = store.hosts
        let outdatedHosts = store.outdatedOnlineHosts
        let hostLabels = Dictionary(
            hosts.map { ($0.hostId, OrbitFormatters.compactHostLabel(for: $0, in: hosts)) },
            uniquingKeysWith: { first, _ in first }
        )

        List {
            // 1. Paired Hosts
            Section {
                if hosts.isEmpty {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "network")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 20, alignment: .center)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("No hosts paired yet"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                    }
                    .frame(minHeight: OrbitSpacing.hitTarget - 16)
                    .orbitSubpageRowSurface(palette, focusKey: "hosts", activeFocusKey: focusKey, insets: Self.rowInsets)
                } else {
                    ForEach(Array(hosts.enumerated()), id: \.element.hostId) { idx, host in
                        let isActive = host.hostId == store.selectedHostId
                        let compactLabel = hostLabels[host.hostId] ?? OrbitFormatters.compactHostLabel(for: host, in: hosts)
                        Button {
                            OrbitHaptics.trigger(.selection)
                            onSelectHostDetail(host.hostId)
                        } label: {
                            hostRow(host, compactLabel: compactLabel, isActive: isActive, totalHostCount: hosts.count)
                        }
                        .tint(palette.fgPrimary)
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                        .orbitSubpageRowSurface(
                            palette,
                            focusKey: idx == 0 ? "hosts" : nil,
                            activeFocusKey: focusKey,
                            insets: Self.rowInsets
                        )
                    }
                }

                Button {
                    OrbitHaptics.trigger(.selection)
                    onOpenPairHost()
                } label: {
                    HStack(spacing: OrbitSpacing.md) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(OrbitTypography.icon)
                            .foregroundStyle(palette.primary)
                            .frame(width: 20, alignment: .center)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Pair New Host"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgFaint)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: OrbitSpacing.hitTarget - 16)
                    .contentShape(Rectangle())
                }
                .tint(palette.primary)
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } header: {
                OrbitSubpageSectionHeader(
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
            }

            // 2. One-Click Fleet Relay Sync
            if !hosts.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                        Text(OrbitL10n.tr("Apply one E2EE relay URL across all paired hosts for off-LAN access."))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)

                        TextField("wss://relay.orbit.dev", text: $fleetRelayDraft)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .padding(.horizontal, OrbitSpacing.md)
                            .frame(minHeight: OrbitSpacing.hitTarget)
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
                        .buttonStyle(.borderless)

                        if let status = relayStatusMessage, !status.isEmpty {
                            Text(status)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.direct)
                                .monospacedDigit()
                        }
                        if let err = relayErrorMessage, !err.isEmpty {
                            Text(err)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.danger)
                        }
                    }
                    .orbitSubpageRowSurface(
                        palette,
                        insets: EdgeInsets(top: OrbitSpacing.lg, leading: OrbitSpacing.lg, bottom: OrbitSpacing.lg, trailing: OrbitSpacing.lg)
                    )
                } header: {
                    OrbitSubpageSectionHeader(title: OrbitL10n.tr("Fleet Relay"))
                }
            }
        }
        .orbitSubpageListStyle(palette)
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

    private func hostRow(
        _ host: FfiHostCard,
        compactLabel: String,
        isActive: Bool,
        totalHostCount: Int
    ) -> some View {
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
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(compactLabel)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if isActive && totalHostCount > 1 {
                        Text(OrbitL10n.tr("Active"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                            .fixedSize()
                    }

                    if store.hostUpgradeStates[host.hostId]?.isUpgrading == true {
                        OrbitSpinnerRingView(color: palette.accentSky, size: 12)
                            .accessibilityHidden(true)
                    } else if store.isHostDaemonOutdated(host) || store.isHostProtocolBehind(host) {
                        Text(OrbitL10n.tr("Update"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.accentSky)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.accentSky.opacity(0.14), in: Capsule())
                            .fixedSize()
                    }
                }

                Text(detailParts.joined(separator: " · "))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            Spacer(minLength: OrbitSpacing.sm)

            Image(systemName: "chevron.right")
                .font(OrbitTypography.iconMicro)
                .foregroundStyle(palette.fgFaint)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 36)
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
    @State private var exportedQrImage: UIImage? = nil
    @State private var exportedForHostId: String = ""
    @State private var exportingQr = false
    @State private var exportErrorText: String? = nil
    @State private var exportQrTask: Task<Void, Never>? = nil

    @State private var meshBusy = false
    @State private var pendingMeshParticipate: Bool? = nil
    @State private var meshTask: Task<Void, Never>? = nil
    @State private var scopeNonce: UInt64 = 0

    private let selectableRouteModes: [FfiHostRouteMode] = [.auto, .directOnly, .relayOnly]
    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)
    private static let cardInsets = EdgeInsets(top: OrbitSpacing.lg, leading: OrbitSpacing.lg, bottom: OrbitSpacing.lg, trailing: OrbitSpacing.lg)

    private var host: FfiHostCard? {
        store.hosts.first { $0.hostId == hostId }
    }

    var body: some View {
        let currentHost = host
        let hostLabel = currentHost.map { OrbitFormatters.compactHostLabel(for: $0, in: store.hosts) }

        List {
            if let currentHost {
                let resolvedLabel = hostLabel ?? OrbitFormatters.compactHostLabel(for: currentHost, in: store.hosts)
                diagnosticsSection(currentHost)
                fleetMeshParticipationSection(currentHost)
                sharePairingQrSection(currentHost, hostLabel: resolvedLabel)
                connectionSection(currentHost)
                dangerSection(currentHost)
            } else {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "server.rack",
                        title: OrbitL10n.tr("Host Not Found"),
                        subtitle: OrbitL10n.tr("This host is no longer paired.")
                    )
                    .orbitSubpageRowSurface(palette, insets: Self.cardInsets)
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                store.reloadFleet()
                store.reloadHostDetail(hostId)
            }
        }
        .navigationTitle(hostLabel ?? OrbitL10n.tr("Host"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: hostId) {
            cancelPendingTasks()
            scopeNonce &+= 1
            exportingQr = false
            meshBusy = false
            exportedPairingUri = nil
            exportedQrImage = nil
            exportedForHostId = ""
            exportErrorText = nil
            pendingMeshParticipate = nil
            syncFields()
            store.reloadHostDetail(hostId)
        }
        .onDisappear {
            cancelPendingTasks()
            scopeNonce &+= 1
            exportingQr = false
            meshBusy = false
            pendingMeshParticipate = nil
        }
        .confirmationDialog(
            OrbitL10n.tr("Remove this host from Orbit?"),
            isPresented: $confirmRemoveHost,
            titleVisibility: .visible
        ) {
            if let currentHost {
                Button(OrbitL10n.fmt("Remove %@", hostLabel ?? OrbitFormatters.compactHostLabel(for: currentHost, in: store.hosts)), role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    store.removeHost(currentHost.hostId)
                    onHostRemoved()
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Running remote agent sessions on the host will not be terminated."))
        }
    }

    @MainActor
    private func cancelPendingTasks() {
        exportQrTask?.cancel()
        exportQrTask = nil
        meshTask?.cancel()
        meshTask = nil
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

        return Section {
            HStack(spacing: OrbitSpacing.sm) {
                Circle()
                    .fill(palette.connectionColor(host.connectionState))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(OrbitFormatters.connectionLabel(host.connectionState))
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)

                Spacer(minLength: OrbitSpacing.xs)

                Button {
                    OrbitHaptics.trigger(.action)
                    store.reconnectHost(host.hostId)
                } label: {
                    HStack(spacing: OrbitSpacing.xs) {
                        Image(systemName: "arrow.clockwise")
                            .font(OrbitTypography.iconMicro)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Reconnect"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, 6)
                    .frame(minHeight: 32)
                    .background(palette.subtleFill, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
            .orbitSubpageRowSurface(
                palette,
                focusKey: "host_detail",
                activeFocusKey: focusKey,
                insets: EdgeInsets(top: OrbitSpacing.xs, leading: OrbitSpacing.lg, bottom: OrbitSpacing.xs, trailing: OrbitSpacing.lg)
            )

            metricRow(label: OrbitL10n.tr("Latency"), value: host.lastPingMs.map { "\($0) ms" } ?? "—")
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

            metricRow(label: OrbitL10n.tr("Daemon"), value: daemonSummary)
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

            if OrbitFormatters.isHostOnline(host.connectionState) {
                let upState = store.hostUpgradeStates[host.hostId]
                let isOutdated = store.isHostDaemonOutdated(host) || store.isHostProtocolBehind(host)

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
                                .monospacedDigit()
                        }
                    }

                    Spacer(minLength: OrbitSpacing.xs)

                    if upState?.isUpgrading == true {
                        OrbitSpinnerRingView(color: palette.accentSky, size: 14)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .accessibilityLabel(OrbitL10n.tr("Loading…"))
                    } else {
                        Button {
                            OrbitHaptics.trigger(.action)
                            store.upgradeHostDaemon(host.hostId)
                        } label: {
                            Text(isOutdated ? OrbitL10n.tr("Update Now") : OrbitL10n.tr("Re-sync"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(isOutdated ? palette.onPrimary : palette.fgPrimary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, 6)
                                .frame(minHeight: 32)
                                .background(isOutdated ? palette.accentSky : palette.subtleFill, in: Capsule())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .orbitSubpageRowSurface(
                    palette,
                    insets: EdgeInsets(top: 6, leading: OrbitSpacing.lg, bottom: 6, trailing: OrbitSpacing.lg)
                )
            }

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
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "doc.on.doc")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: OrbitSpacing.hitTarget - 20)
                .contentShape(Rectangle())
            }
            .tint(palette.fgPrimary)
            .accessibilityElement(children: .combine)
            .accessibilityHint(OrbitL10n.tr("Copies public key to clipboard"))
            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

            if let err = host.lastError, !err.isEmpty {
                Text(err)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            }

            if !OrbitFormatters.isHostOnline(host.connectionState),
               (host.relayUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(OrbitL10n.tr("No E2EE Relay configured for this host. Add a relay URL below or share one from Orbit Desktop to reach it off-LAN."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            }

            if host.hostId != store.selectedHostId {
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
                    .frame(minHeight: OrbitSpacing.hitTarget - 20)
                    .contentShape(Rectangle())
                }
                .tint(palette.primary)
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Diagnostics"))
        }
    }

    private func fleetMeshParticipationSection(_ host: FfiHostCard) -> some View {
        let isParticipating = pendingMeshParticipate ?? host.meshParticipate
        return Section {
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
            .onChange(of: host.meshParticipate) { confirmed in
                if pendingMeshParticipate == confirmed {
                    pendingMeshParticipate = nil
                }
            }
            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Fleet Mesh"))
        }
    }

    private func sharePairingQrSection(_ host: FfiHostCard, hostLabel: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                Text(OrbitL10n.tr("Generate a pairing QR code or URI to link this host on another device."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)

                if let uri = exportedPairingUri, !uri.isEmpty, exportedForHostId == host.hostId {
                    VStack(spacing: OrbitSpacing.sm) {
                        if let qrImage = exportedQrImage {
                            Image(uiImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 196, height: 196)
                                .padding(OrbitSpacing.md)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .accessibilityLabel(OrbitL10n.fmt("Pairing QR code for %@", hostLabel))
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
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)

                            Button {
                                OrbitHaptics.trigger(.selection)
                                exportedPairingUri = nil
                                exportedQrImage = nil
                                exportedForHostId = ""
                            } label: {
                                Text(OrbitL10n.tr("Hide"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .frame(minHeight: 36)
                                    .background(palette.subtleFill, in: Capsule())
                                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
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
                                    .accessibilityHidden(true)
                            } else {
                                Image(systemName: "qrcode")
                                    .font(OrbitTypography.icon)
                                    .accessibilityHidden(true)
                            }
                            Text(OrbitL10n.tr("Show Pairing QR"))
                                .font(OrbitTypography.subhead(.medium))
                        }
                        .foregroundStyle(palette.fgPrimary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(exportingQr)
                }

                if let err = exportErrorText, !err.isEmpty {
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                }
            }
            .orbitSubpageRowSurface(palette, insets: Self.cardInsets)
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Share Pairing QR"))
        }
    }

    private func connectionSection(_ host: FfiHostCard) -> some View {
        Group {
            Section {
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Route Mode"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)

                    Picker(OrbitL10n.tr("Route Mode"), selection: $selectedRouteMode) {
                        ForEach(selectableRouteModes, id: \.self) { mode in
                            Text(OrbitL10n.tr(OrbitFormatters.routeModeLabel(mode))).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: selectedRouteMode) { _ in
                        OrbitHaptics.trigger(.selection)
                    }
                }
                .orbitSubpageRowSurface(
                    palette,
                    insets: EdgeInsets(top: OrbitSpacing.md, leading: OrbitSpacing.lg, bottom: OrbitSpacing.md, trailing: OrbitSpacing.lg)
                )

                groupedInputRow(
                    label: OrbitL10n.tr("Display Name"),
                    placeholder: host.hostname,
                    text: $customHostName,
                    isMono: false,
                    isUrl: false
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                groupedInputRow(
                    label: OrbitL10n.tr("Direct Endpoint"),
                    placeholder: OrbitEndpointLogic.sanitizeDirectEndpoints(host.directEndpoints).first ?? "ws://192.168.1.x:6868",
                    text: $customDirectEndpoint,
                    isMono: true,
                    isUrl: true
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                groupedInputRow(
                    label: OrbitL10n.tr("Relay URL"),
                    placeholder: "wss://relay.orbit.dev",
                    text: $relayUrl,
                    isMono: true,
                    isUrl: true
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } header: {
                OrbitSubpageSectionHeader(title: OrbitL10n.tr("Connection"))
            }

            Section {
                VStack(spacing: OrbitSpacing.sm) {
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
                    .buttonStyle(.borderless)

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
                        .buttonStyle(.borderless)
                    }
                }
                .orbitSubpageClearRow()
            }
        }
    }

    private func dangerSection(_ host: FfiHostCard) -> some View {
        Section {
            Button(role: .destructive) {
                OrbitHaptics.trigger(.warning)
                confirmRemoveHost = true
            } label: {
                Text(OrbitL10n.tr("Remove Host"))
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.danger)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .orbitSubpageRowSurface(
                palette,
                insets: EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
            )
        }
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
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(minHeight: OrbitSpacing.hitTarget - 20)
        .accessibilityElement(children: .combine)
    }

    private func groupedInputRow(
        label: String,
        placeholder: String,
        text: Binding<String>,
        isMono: Bool,
        isUrl: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(label)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
            TextField(placeholder, text: text)
                .font(isMono ? OrbitTypography.code(.regular) : OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .keyboardType(isUrl ? .URL : .default)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 30)
        }
    }

    @MainActor
    private func exportPairingUri(for targetHostId: String) {
        guard !exportingQr else { return }
        let capturedNonce = scopeNonce
        exportingQr = true
        exportErrorText = nil
        exportQrTask?.cancel()
        exportQrTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    exportingQr = false
                    exportQrTask = nil
                }
            }
            let outcome = await store.exportHostPairingUri(hostId: targetHostId)
            guard !Task.isCancelled, scopeNonce == capturedNonce, targetHostId == hostId else { return }
            switch outcome {
            case let .success(uri):
                let qrDetached = Task.detached(priority: .userInitiated) { () -> UIImage? in
                    guard !Task.isCancelled else { return nil }
                    return OrbitQrCodeGenerator.shared.makeImage(from: uri)
                }
                let qrImage = await withTaskCancellationHandler {
                    await qrDetached.value
                } onCancel: {
                    qrDetached.cancel()
                }
                guard !Task.isCancelled, scopeNonce == capturedNonce, targetHostId == hostId else { return }
                exportedPairingUri = uri
                exportedQrImage = qrImage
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
        meshTask?.cancel()
        meshTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    meshBusy = false
                    meshTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: targetHostId) { core, hid in
                try core.setHostMeshParticipate(hostId: hid, participate: participate)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce, targetHostId == hostId else { return }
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
    @State private var isMounted: Bool = true

    private var trimmedUri: String {
        pairUriInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let isActionDisabled = trimmedUri.isEmpty || isPairing

        List {
            Section {
                Button {
                    OrbitHaptics.trigger(.action)
                    isScannerSheetPresented = true
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(OrbitTypography.icon)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Scan QR Code"))
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget + 4)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .orbitSettingsFocusHighlight("pair_host", activeFocusKey: focusKey)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .orbitSubpageClearRow()
            }

            Section {
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    HStack(spacing: OrbitSpacing.sm) {
                        TextField("orbit://pair?...", text: $pairUriInput)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit { submitManualPair() }
                            .frame(minHeight: OrbitSpacing.hitTarget)

                        Button {
                            if let pasted = UIPasteboard.general.string {
                                pairUriInput = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                OrbitHaptics.trigger(.selection)
                            }
                        } label: {
                            Text(OrbitL10n.tr("Paste"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, 6)
                                .frame(minHeight: 32)
                                .background(palette.subtleFill, in: Capsule())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                    }

                    if let err = errorMessage, !err.isEmpty {
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.danger)
                    }
                }
                .orbitSubpageRowSurface(
                    palette,
                    insets: EdgeInsets(top: OrbitSpacing.sm, leading: OrbitSpacing.lg, bottom: OrbitSpacing.sm, trailing: OrbitSpacing.lg)
                )
            } header: {
                OrbitSubpageSectionHeader(title: OrbitL10n.tr("Pairing URI"))
            }

            Section {
                Button {
                    submitManualPair()
                } label: {
                    HStack(spacing: 6) {
                        if isPairing {
                            OrbitSpinnerRingView(color: palette.fgPrimary, size: 13)
                                .accessibilityHidden(true)
                        }
                        Text(isPairing ? OrbitL10n.tr("Pairing…") : OrbitL10n.tr("Pair Host"))
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .opacity(isActionDisabled ? 0.45 : 1.0)
                    .contentShape(Rectangle())
                }
                .tint(palette.fgPrimary)
                .disabled(isActionDisabled)
                .orbitSubpageRowSurface(
                    palette,
                    insets: EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
                )
            }
        }
        .orbitSubpageListStyle(palette)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(OrbitL10n.tr("Pair New Host"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { isMounted = true }
        .onDisappear { isMounted = false }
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
            guard isMounted else { return }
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
    @State private var cloudServerUrlInput = ""
    @State private var cloudPassphraseInput = ""
    @State private var cloudConfirmPassphraseInput = ""
    @State private var cloudGeneratedKey: String? = nil
    @State private var isScanLinkPresented = false
    @State private var confirmSignOut = false

    private static let cardInsets = EdgeInsets(top: OrbitSpacing.lg, leading: OrbitSpacing.lg, bottom: OrbitSpacing.lg, trailing: OrbitSpacing.lg)

    private func formatAccountHandle(_ status: FfiCloudSyncStatus) -> String {
        if let login = status.accountLogin?.trimmingCharacters(in: .whitespacesAndNewlines), !login.isEmpty {
            if status.authProvider == "github", !login.contains("@") {
                return "@\(login)"
            }
            return login
        }
        return status.accountName ?? "Orbit Cloud"
    }

    var body: some View {
        let status = store.cloudSyncStatus
        let state = status?.state ?? .signedOut
        let serverConfigured = status?.serverConfigured ?? false
        let combinedError = store.cloudSyncError ?? status?.lastError
        let isAuthError = state == .error || (combinedError.map {
            let low = $0.lowercased()
            return low.contains("401") || low.contains("bad credentials") || low.contains("expired") || low.contains("revoked")
        } ?? false)
        let badge = statusBadgeInfo(state: state, isAuthError: isAuthError)
        let reauthProvider: FfiCloudAuthProvider = (status?.authProvider == "google") ? .google : .github

        List {
            Section {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if let flow = store.cloudSyncAuthFlow {
                        authFlowContent(flow)
                    } else if state == .signedOut {
                        signedOutContent(serverConfigured: serverConfigured)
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

                            if (isAuthError || state == .error) && store.cloudSyncAuthFlow == nil {
                                Button {
                                    store.startCloudLogin(
                                        provider: reauthProvider,
                                        serverUrlOverride: cloudServerUrlInput.isEmpty ? nil : cloudServerUrlInput
                                    )
                                } label: {
                                    HStack(spacing: 6) {
                                        if store.cloudSyncBusy {
                                            OrbitSpinnerRingView(color: palette.onPrimary, size: 13)
                                                .accessibilityHidden(true)
                                        } else {
                                            Image(systemName: "arrow.clockwise")
                                                .font(OrbitTypography.iconSmall)
                                                .accessibilityHidden(true)
                                        }
                                        Text(OrbitL10n.tr("Sign In Again"))
                                            .font(OrbitTypography.meta(.semibold))
                                    }
                                    .foregroundStyle(palette.onPrimary)
                                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(store.cloudSyncBusy)
                            }
                        }
                    }
                }
                .orbitSubpageRowSurface(palette, focusKey: "cloud_sync", activeFocusKey: focusKey, insets: Self.cardInsets)
            } header: {
                OrbitSubpageSectionHeader(
                    title: OrbitL10n.tr("Orbit Cloud Vault"),
                    trailingBadgeText: badge?.text,
                    trailingBadgeColor: badge?.color
                )
            }
        }
        .orbitSubpageListStyle(palette)
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                store.refreshCloudSyncStatus()
                store.reloadFleet()
            }
        }
        .navigationTitle(OrbitL10n.tr("Cloud Sync"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            store.refreshCloudSyncStatus()
            if cloudServerUrlInput.isEmpty, let overrideUrl = store.cloudSyncStatus?.serverUrlOverride {
                cloudServerUrlInput = overrideUrl
            }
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
        .confirmationDialog(
            OrbitL10n.tr("Sign out of Cloud Sync?"),
            isPresented: $confirmSignOut,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Sign Out"), role: .destructive) {
                OrbitHaptics.trigger(.warning)
                store.logoutCloudSync(clearLocalHosts: false)
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Paired hosts on this device will remain intact."))
        }
    }

    private func statusBadgeInfo(state: FfiCloudSyncState, isAuthError: Bool) -> (text: String, color: Color)? {
        if state == .error || isAuthError {
            return (OrbitL10n.tr("Auth Expired"), palette.danger)
        }
        if state == .ready {
            return (OrbitL10n.tr("Synced"), palette.direct)
        }
        if state == .locked {
            return (OrbitL10n.tr("Locked"), palette.warning)
        }
        return nil
    }

    private func authFlowContent(_ flow: FfiCloudAuthFlowStart) -> some View {
        let providerLabel = flow.provider == .google ? "Google" : "GitHub"
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitSpinnerRingView(color: palette.fgPrimary, size: 14)
                    .accessibilityHidden(true)
                Text(OrbitL10n.fmt("Waiting for %@ sign-in…", providerLabel))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
            }

            Text(OrbitL10n.tr("Finish signing in in your browser. Orbit will connect automatically once approved."))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)

            HStack(spacing: OrbitSpacing.sm) {
                Button {
                    if let url = URL(string: flow.authorizeUrl) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Text(OrbitL10n.tr("Reopen Browser"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)

                Button {
                    store.cancelCloudLogin()
                } label: {
                    Text(OrbitL10n.tr("Cancel"))
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, OrbitSpacing.sm)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func signedOutContent(serverConfigured: Bool) -> some View {
        Text(OrbitL10n.tr("Sync paired hosts, projects, and preferences across all your devices with end-to-end encryption. Sign in once with GitHub or Google — no manual tokens or device limits."))
            .font(OrbitTypography.meta(.regular))
            .foregroundStyle(palette.fgSecondary)

        if !serverConfigured {
            TextField(OrbitL10n.tr("Orbit Cloud Sync URL (https://…workers.dev)"), text: $cloudServerUrlInput)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, OrbitSpacing.md)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }

        let canStartLogin = serverConfigured || !cloudServerUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        Button {
            store.startCloudLogin(
                provider: .github,
                serverUrlOverride: cloudServerUrlInput.isEmpty ? nil : cloudServerUrlInput
            )
        } label: {
            HStack(spacing: 6) {
                if store.cloudSyncBusy {
                    OrbitSpinnerRingView(color: palette.onPrimary, size: 13)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(OrbitTypography.iconSmall)
                        .accessibilityHidden(true)
                }
                Text(OrbitL10n.tr("Continue with GitHub"))
                    .font(OrbitTypography.subhead(.semibold))
            }
            .foregroundStyle(palette.onPrimary)
            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
            .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(store.cloudSyncBusy || !canStartLogin)

        Button {
            store.startCloudLogin(
                provider: .google,
                serverUrlOverride: cloudServerUrlInput.isEmpty ? nil : cloudServerUrlInput
            )
        } label: {
            HStack(spacing: 6) {
                if store.cloudSyncBusy {
                    OrbitSpinnerRingView(color: palette.fgPrimary, size: 13)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "globe")
                        .font(OrbitTypography.iconSmall)
                        .accessibilityHidden(true)
                }
                Text(OrbitL10n.tr("Continue with Google"))
                    .font(OrbitTypography.subhead(.semibold))
            }
            .foregroundStyle(palette.fgPrimary)
            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(store.cloudSyncBusy || !canStartLogin)

        OrbitHairline()

        Button {
            OrbitHaptics.trigger(.selection)
            isScanLinkPresented = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "qrcode.viewfinder")
                    .font(OrbitTypography.iconSmall)
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("Scan 1-Step Device Link QR"))
                    .font(OrbitTypography.subhead(.semibold))
            }
            .foregroundStyle(palette.fgPrimary)
            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private func lockedContent(_ status: FfiCloudSyncStatus) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(formatAccountHandle(status))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(status.remoteVaultExists
                    ? OrbitL10n.tr("Encrypted vault found — enter Sync Passphrase to unlock.")
                    : OrbitL10n.tr("Create a Sync Passphrase to encrypt your first vault."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
            }
            Spacer()
            Button {
                OrbitHaptics.trigger(.warning)
                confirmSignOut = true
            } label: {
                Text(OrbitL10n.tr("Sign Out"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.danger)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }

        if let gen = cloudGeneratedKey {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack {
                    Text(OrbitL10n.tr("Generated Recovery Key (save it!)"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.direct)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = gen
                        OrbitHaptics.trigger(.selection)
                        store.showToast(OrbitL10n.tr("Recovery Key copied"))
                    } label: {
                        Text(OrbitL10n.tr("Copy"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.accentSky)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(OrbitL10n.tr("Copy recovery key"))
                }
                Text(gen)
                    .font(OrbitTypography.code(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
            }
            .padding(OrbitSpacing.md)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }

        SecureField(
            status.remoteVaultExists
                ? OrbitL10n.tr("Sync Passphrase or Recovery Key")
                : OrbitL10n.tr("Create Sync Passphrase"),
            text: $cloudPassphraseInput
        )
        .font(OrbitTypography.subhead(.regular))
        .foregroundStyle(palette.fgPrimary)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .padding(.horizontal, OrbitSpacing.md)
        .frame(minHeight: OrbitSpacing.hitTarget)
        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

        if !status.remoteVaultExists && cloudGeneratedKey == nil {
            SecureField(OrbitL10n.tr("Confirm Sync Passphrase"), text: $cloudConfirmPassphraseInput)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, OrbitSpacing.md)
                .frame(minHeight: OrbitSpacing.hitTarget)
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
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(store.cloudSyncBusy)

            if !status.remoteVaultExists {
                Button {
                    let rec = store.generateCloudSyncPassphrase()
                    cloudGeneratedKey = rec
                    cloudPassphraseInput = rec
                    cloudConfirmPassphraseInput = rec
                } label: {
                    Text(OrbitL10n.tr("Generate Key"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func readyContent(_ status: FfiCloudSyncStatus) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(formatAccountHandle(status))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.fmt(
                    "%d hosts · %d projects · rev #%llu",
                    Int(status.syncedHostCount),
                    Int(status.syncedProjectCount),
                    status.lastVaultRevision
                ))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .monospacedDigit()
            }
            Spacer()
            Button {
                OrbitHaptics.trigger(.action)
                store.syncCloudNow()
            } label: {
                HStack(spacing: OrbitSpacing.xs) {
                    if store.cloudSyncBusy {
                        OrbitSpinnerRingView(color: palette.onPrimary, size: 12)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(OrbitTypography.iconMicro)
                            .accessibilityHidden(true)
                    }
                    Text(OrbitL10n.tr("Sync"))
                }
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.onPrimary)
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .background(palette.primary, in: Capsule())
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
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
                Text(OrbitL10n.tr("Off = new devices auto-unlock automatically without entering a passphrase."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .tint(palette.direct)

        OrbitHairline()

        HStack(spacing: OrbitSpacing.xs) {
            Button {
                Task { @MainActor in
                    if let uri = await store.exportCloudSyncDeviceLinkUri() {
                        UIPasteboard.general.string = uri
                        OrbitHaptics.trigger(.selection)
                        store.showToast(OrbitL10n.tr("Device Link URI copied — keep secret"))
                    } else {
                        store.showToast(OrbitL10n.tr("Unlock Cloud Sync first"), isWarning: true)
                    }
                }
            } label: {
                Text(OrbitL10n.tr("Copy Link URI"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.accentSky)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)

            Spacer(minLength: OrbitSpacing.xs)
            Button {
                OrbitHaptics.trigger(.warning)
                confirmSignOut = true
            } label: {
                Text(OrbitL10n.tr("Sign Out"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.danger)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
    }
}

// MARK: - Cached Fallback Provider Catalogs (Loaded Once Off Main Actor)

@MainActor
private enum OrbitFallbackCatalogCache {
    static var cached: [FfiProviderModelCatalog]? = nil
}

// MARK: - Group 3: Agents & Safety Subpages (Agents & Models, Permissions & Guardian, Usage & Quotas)

struct OrbitSettingsAgentsModelsPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette

    private struct Scope: Equatable {
        let hostId: String
        let rootEpoch: UInt64
        let hostEpoch: UInt64
    }

    private struct CatalogSnapshot {
        let selectableProviders: [FfiProviderModelCatalog]
        let displayedCatalogs: [FfiProviderModelCatalog]
        let hasHiddenUninstalled: Bool
        let activeModels: [FfiProviderModelSpec]
        let activeModelLabel: String
        let availableEfforts: [FfiReasoningEffort]

        static func build(
            hostDetail: FfiHostDetail?,
            hostCard: FfiHostCard?,
            fallbackCatalogs: [FfiProviderModelCatalog],
            selectedProvider: FfiProviderKind,
            selectedModel: String?,
            showAllProviders: Bool
        ) -> CatalogSnapshot {
            let liveRaw = hostDetail?.providerCatalogs ?? []
            let sourceRaw = liveRaw.isEmpty ? fallbackCatalogs : liveRaw
            var seenProviders: Set<FfiProviderKind> = []
            var allCatalogs: [FfiProviderModelCatalog] = []
            allCatalogs.reserveCapacity(sourceRaw.count)
            for cat in sourceRaw where seenProviders.insert(cat.provider).inserted {
                allCatalogs.append(cat)
            }

            let rawInstalled = hostDetail?.host.availableProviders ?? hostCard?.availableProviders ?? []
            var seenInstalled: Set<FfiProviderKind> = []
            let installedKinds = rawInstalled.filter { seenInstalled.insert($0).inserted }

            let byProvider = Dictionary(allCatalogs.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
            let installedCatalogs: [FfiProviderModelCatalog] = installedKinds.isEmpty
                ? allCatalogs
                : installedKinds.map { prov in
                    byProvider[prov] ?? FfiProviderModelCatalog(
                        provider: prov,
                        models: [],
                        configuredDefaultModel: nil,
                        configuredDefaultEffort: nil
                    )
                }

            let selectableProviders = installedCatalogs.isEmpty ? allCatalogs : installedCatalogs
            let displayedCatalogs = showAllProviders ? allCatalogs : installedCatalogs
            let hasHiddenUninstalled = !installedKinds.isEmpty && allCatalogs.count > installedCatalogs.count

            let activeModels = byProvider[selectedProvider]?.models ?? []
            let activeModelLabel: String = {
                if let raw = selectedModel, !raw.isEmpty {
                    if let spec = activeModels.first(where: { $0.id == raw }), !spec.label.isEmpty {
                        return spec.label
                    }
                    return raw
                }
                return OrbitL10n.tr("Default")
            }()

            let availableEfforts: [FfiReasoningEffort] = {
                let spec: FfiProviderModelSpec? = {
                    if let raw = selectedModel, let match = activeModels.first(where: { $0.id == raw }) {
                        return match
                    }
                    return activeModels.first(where: { $0.isDefault }) ?? activeModels.first
                }()
                if let spec, !spec.thinkingOptions.isEmpty {
                    var seenEfforts: Set<FfiReasoningEffort> = []
                    return spec.thinkingOptions.map(\.effort).filter { seenEfforts.insert($0).inserted }
                }
                return [.low, .medium, .high, .xhigh]
            }()

            return CatalogSnapshot(
                selectableProviders: selectableProviders,
                displayedCatalogs: displayedCatalogs,
                hasHiddenUninstalled: hasHiddenUninstalled,
                activeModels: activeModels,
                activeModelLabel: activeModelLabel,
                availableEfforts: availableEfforts
            )
        }
    }

    @State private var showAllProviders: Bool = false
    @State private var fallbackCatalogs: [FfiProviderModelCatalog] = []
    @State private var acpAgents: [FfiAcpAgentAvailability] = []
    @State private var cliHarnesses: [OrbitIosStore.OrbitCliHarnessStatus] = []
    @State private var routingSnapshot: OrbitIosStore.OrbitTaskRoutingSnapshot? = nil
    @State private var loadingRegistry: Bool = false
    @State private var refreshingModelsNow: Bool = false
    @State private var updatingAllClis: Bool = false
    @State private var updatingHarnessId: String? = nil
    @State private var pullingRecommended: Bool = false
    @State private var testingAgentId: String? = nil
    @State private var testAcpTask: Task<Void, Never>? = nil
    @State private var deleteAcpTask: Task<Void, Never>? = nil
    @State private var harnessMutationTask: Task<Void, Never>? = nil
    @State private var routingMutationTask: Task<Void, Never>? = nil
    @State private var isAddCustomAcpPresented: Bool = false
    @State private var confirmDeleteAcp: FfiAcpAgentAvailability? = nil
    @State private var scopeNonce: UInt64 = 0

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private var currentScope: Scope {
        Scope(hostId: hostId, rootEpoch: rootEpoch, hostEpoch: store.hostSelectionEpoch)
    }

    private var targetHostId: String {
        let clean = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? (store.selectedHostId ?? "") : clean
    }

    private var hostDetail: FfiHostDetail? {
        let hid = targetHostId
        guard !hid.isEmpty else { return store.currentHostDetail }
        return store.hostDetailsByHostId[hid] ?? (hid == store.selectedHostId ? store.currentHostDetail : nil)
    }

    private var hostCard: FfiHostCard? {
        let hid = targetHostId
        return store.hosts.first(where: { $0.hostId == hid }) ?? store.activeHost
    }

    var body: some View {
        let effectiveFallback = fallbackCatalogs.isEmpty ? (OrbitFallbackCatalogCache.cached ?? []) : fallbackCatalogs
        let hostDefault = store.hostDefaultComposerSelection(
            forHostId: targetHostId,
            fallbackCatalogs: effectiveFallback
        )
        let snapshot = CatalogSnapshot.build(
            hostDetail: hostDetail,
            hostCard: hostCard,
            fallbackCatalogs: effectiveFallback,
            selectedProvider: hostDefault.provider,
            selectedModel: hostDefault.modelId,
            showAllProviders: showAllProviders
        )
        let scope = currentScope

        List {
            // 1. Default Composer Provider / Model / Effort (ALL 3 interactive — H-56)
            defaultsSection(snapshot, hostDefault: hostDefault)

            // 2. Installed Providers Catalog (version + one-click update + model refresh)
            providersCatalogSection(snapshot, hostDefault: hostDefault)

            // 3. Recommended Sub-Agent Routing (one-click pull latest recommended config)
            taskRoutingSection

            // 4. ACP Registry (refresh via pull-to-refresh; Add via modal sheet; Test/Update via Toast)
            acpRegistrySection
        }
        .orbitSubpageListStyle(palette)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await refreshAll(force: true)
            }
        }
        .navigationTitle(OrbitL10n.tr("Agents & Models"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scope) {
            cancelMutationTasks()
            scopeNonce &+= 1
            showAllProviders = false
            acpAgents = hostDetail?.acpAgents ?? []
            cliHarnesses = []
            routingSnapshot = nil
            testingAgentId = nil
            updatingAllClis = false
            updatingHarnessId = nil
            refreshingModelsNow = false
            pullingRecommended = false
            loadingRegistry = false
            await loadFallbackCatalogsIfNeeded()
            await refreshAll(force: false)
        }
        .onDisappear {
            cancelMutationTasks()
            scopeNonce &+= 1
            testingAgentId = nil
            updatingAllClis = false
            updatingHarnessId = nil
            refreshingModelsNow = false
            pullingRecommended = false
            loadingRegistry = false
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

    @MainActor
    private func cancelMutationTasks() {
        testAcpTask?.cancel()
        testAcpTask = nil
        deleteAcpTask?.cancel()
        deleteAcpTask = nil
        harnessMutationTask?.cancel()
        harnessMutationTask = nil
        routingMutationTask?.cancel()
        routingMutationTask = nil
    }

    private func defaultsSection(
        _ snapshot: CatalogSnapshot,
        hostDefault: (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?)
    ) -> some View {
        let effortLabel = hostDefault.effort.map { OrbitFormatters.compactEffortLabel($0) } ?? OrbitL10n.tr("Default")
        return Section {
            // Row 1: Provider (native Menu)
            Menu {
                ForEach(snapshot.selectableProviders, id: \.provider) { cat in
                    Button {
                        selectDefaultProvider(cat)
                    } label: {
                        if cat.provider == hostDefault.provider {
                            Label(OrbitFormatters.providerLabel(cat.provider), systemImage: "checkmark")
                        } else {
                            Text(OrbitFormatters.providerLabel(cat.provider))
                        }
                    }
                }
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Provider"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: OrbitSpacing.sm)
                    OrbitProviderIcon(provider: hostDefault.provider, size: 15)
                        .accessibilityHidden(true)
                    Text(OrbitFormatters.providerLabel(hostDefault.provider))
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: OrbitSpacing.hitTarget - 20)
                .contentShape(Rectangle())
            }
            .disabled(snapshot.selectableProviders.isEmpty)
            .accessibilityElement(children: .combine)
            .orbitSubpageRowSurface(palette, focusKey: "agents_models", activeFocusKey: focusKey, insets: Self.rowInsets)

            // Row 2: Model (native Menu)
            Menu {
                if snapshot.activeModels.isEmpty {
                    Text(OrbitL10n.tr("No models reported for this provider yet."))
                } else {
                    ForEach(snapshot.activeModels, id: \.id) { spec in
                        let title = spec.label.isEmpty ? spec.id : spec.label
                        Button {
                            selectDefaultModel(spec.id, currentDefault: hostDefault)
                        } label: {
                            if hostDefault.modelId?.caseInsensitiveCompare(spec.id) == .orderedSame {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Model"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: OrbitSpacing.sm)
                    Text(snapshot.activeModelLabel)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: OrbitSpacing.hitTarget - 20)
                .contentShape(Rectangle())
            }
            .accessibilityElement(children: .combine)
            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

            // Row 3: Effort (native Menu)
            Menu {
                ForEach(snapshot.availableEfforts, id: \.self) { effort in
                    Button {
                        selectDefaultEffort(effort, currentDefault: hostDefault)
                    } label: {
                        if hostDefault.effort == effort {
                            Label(OrbitFormatters.compactEffortLabel(effort), systemImage: "checkmark")
                        } else {
                            Text(OrbitFormatters.compactEffortLabel(effort))
                        }
                    }
                }
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Effort"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: OrbitSpacing.sm)
                    Text(effortLabel)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: OrbitSpacing.hitTarget - 20)
                .contentShape(Rectangle())
            }
            .accessibilityElement(children: .combine)
            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Default Composer"))
        }
    }

    private func providersCatalogSection(
        _ snapshot: CatalogSnapshot,
        hostDefault: (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?)
    ) -> some View {
        let harnessByProvider = Dictionary(
            uniqueKeysWithValues: cliHarnesses.compactMap { h -> (String, OrbitIosStore.OrbitCliHarnessStatus)? in
                guard let prov = h.provider else { return nil }
                return (prov, h)
            }
        )
        let hasUpdatable = cliHarnesses.contains { $0.installed && $0.canUpdate }
        let busy = refreshingModelsNow || updatingAllClis || updatingHarnessId != nil

        return Section {
            if !hostId.isEmpty {
                HStack(spacing: OrbitSpacing.sm) {
                    Button {
                        runRefreshModelsNow()
                    } label: {
                        HStack(spacing: 6) {
                            if refreshingModelsNow {
                                OrbitSpinnerRingView(color: palette.primary, size: 12)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(OrbitTypography.iconMicro)
                            }
                            Text(OrbitL10n.tr(refreshingModelsNow ? "Refreshing…" : "Refresh Models"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 7)
                        .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy)

                    if hasUpdatable {
                        Button {
                            runUpdateHarnesses(harnessIds: [], includeAcp: true)
                        } label: {
                            HStack(spacing: 6) {
                                if updatingAllClis {
                                    OrbitSpinnerRingView(color: palette.primary, size: 12)
                                } else {
                                    Image(systemName: "arrow.up.circle")
                                        .font(OrbitTypography.iconMicro)
                                }
                                Text(OrbitL10n.tr(updatingAllClis ? "Updating…" : "Update All CLIs"))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 7)
                            .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                    }
                    Spacer(minLength: 0)
                }
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            }

            if snapshot.displayedCatalogs.isEmpty {
                OrbitSubpageEmptyRow(
                    icon: "cpu",
                    title: OrbitL10n.tr("No Provider Catalogs"),
                    subtitle: OrbitL10n.tr("Pull down to refresh installed providers from your host.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else {
                ForEach(snapshot.displayedCatalogs, id: \.provider) { cat in
                    let selected = cat.provider == hostDefault.provider
                    let slug = OrbitIosStore.wireProviderSlug(cat.provider)
                    let harness = harnessByProvider[slug]
                    let modelText = cat.models.count == 1
                        ? OrbitL10n.tr("1 model")
                        : OrbitL10n.fmt("%d models", cat.models.count)
                    let subtitleText = if let ver = harness?.installedVersion, !ver.isEmpty {
                        "v\(ver) · \(modelText)"
                    } else {
                        modelText
                    }
                    let rowUpdating = updatingAllClis || updatingHarnessId == slug

                    HStack(spacing: OrbitSpacing.md) {
                        Button {
                            selectDefaultProvider(cat)
                        } label: {
                            HStack(spacing: OrbitSpacing.md) {
                                OrbitProviderIcon(provider: cat.provider, size: 18)
                                    .frame(width: 22, alignment: .center)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(OrbitFormatters.providerLabel(cat.provider))
                                        .font(OrbitTypography.subhead(.medium))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(subtitleText)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .monospacedDigit()
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(OrbitTypography.iconSmall)
                                        .foregroundStyle(palette.primary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .tint(palette.fgPrimary)

                        if let h = harness, h.installed, h.canUpdate {
                            Button {
                                runUpdateHarnesses(harnessIds: [h.harnessId], includeAcp: false)
                            } label: {
                                Group {
                                    if rowUpdating {
                                        OrbitSpinnerRingView(color: palette.primary, size: 12)
                                            .frame(minWidth: 52, minHeight: 28)
                                    } else {
                                        Text(OrbitL10n.tr("Update"))
                                            .font(OrbitTypography.meta(.semibold))
                                            .foregroundStyle(palette.primary)
                                            .padding(.horizontal, OrbitSpacing.sm)
                                            .padding(.vertical, 5)
                                            .background(palette.subtleFill, in: Capsule())
                                    }
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy)
                        }
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }

                if snapshot.hasHiddenUninstalled {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        showAllProviders.toggle()
                    } label: {
                        Text(showAllProviders
                            ? OrbitL10n.tr("Show Installed Only")
                            : OrbitL10n.tr("Show All Providers"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .tint(palette.fgSecondary)
                    .orbitSubpageRowSurface(
                        palette,
                        insets: EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
                    )
                }
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Installed Providers"))
        }
    }

    @ViewBuilder
    private var taskRoutingSection: some View {
        if !hostId.isEmpty {
            let src = routingSnapshot?.recommendedSource
            let revLine: String = {
                guard let src else { return OrbitL10n.tr("Recommended sub-agent model routing") }
                return src.source == "remote"
                    ? OrbitL10n.fmt("Remote · rev %@", src.revision)
                    : OrbitL10n.fmt("Built-in · rev %@", src.revision)
            }()
            Section {
                HStack(spacing: OrbitSpacing.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Recommended Routing"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                        Text(revLine)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        runPullRecommendedRouting(resetCustomOverrides: false)
                    } label: {
                        HStack(spacing: 5) {
                            if pullingRecommended {
                                OrbitSpinnerRingView(color: palette.primary, size: 12)
                            } else {
                                Image(systemName: "icloud.and.arrow.down")
                                    .font(OrbitTypography.iconMicro)
                            }
                            Text(OrbitL10n.tr(pullingRecommended ? "Pulling…" : "Pull Latest"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 6)
                        .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.borderless)
                    .disabled(pullingRecommended)
                }
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                if let routes = routingSnapshot?.effectiveRoutes, !routes.isEmpty {
                    ForEach(routes.prefix(4)) { route in
                        HStack(spacing: OrbitSpacing.sm) {
                            Text(route.roleLabel)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Spacer(minLength: OrbitSpacing.sm)
                            Text([route.resolvedProvider, route.resolvedModel, route.effort].compactMap { $0 }.joined(separator: " · "))
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }
            } header: {
                OrbitSubpageSectionHeader(title: OrbitL10n.tr("Sub-Agent Routing"))
            }
        }
    }

    private var acpRegistrySection: some View {
        Section {
            if hostId.isEmpty {
                OrbitSubpageEmptyRow(
                    icon: "cpu",
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Pair or select a host to manage ACP agents.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if loadingRegistry && acpAgents.isEmpty {
                OrbitSubpageLoadingRow()
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if acpAgents.isEmpty {
                OrbitSubpageEmptyRow(
                    icon: "terminal",
                    title: OrbitL10n.tr("No ACP Agents"),
                    subtitle: OrbitL10n.tr("Pull down to refresh the registry or add a custom ACP agent.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else {
                ForEach(acpAgents, id: \.spec.id) { item in
                    acpAgentRow(item)
                        .orbitSubpageRowSurface(
                            palette,
                            insets: EdgeInsets(top: 8, leading: OrbitSpacing.lg, bottom: 8, trailing: OrbitSpacing.lg)
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if item.spec.source == .custom {
                                Button(role: .destructive) {
                                    OrbitHaptics.trigger(.warning)
                                    confirmDeleteAcp = item
                                } label: {
                                    Label(OrbitL10n.tr("Delete"), systemImage: "trash")
                                }
                            }
                        }
                }
            }
        } header: {
            OrbitSubpageSectionHeader(
                title: OrbitL10n.tr("ACP Registry"),
                trailingTitle: hostId.isEmpty ? nil : OrbitL10n.tr("Add"),
                trailingSystemImage: hostId.isEmpty ? nil : "plus",
                trailingIsCapsule: true,
                trailingAccessibilityLabel: hostId.isEmpty ? nil : OrbitL10n.tr("Add Custom ACP Agent"),
                trailingAction: hostId.isEmpty ? nil : {
                    OrbitHaptics.trigger(.selection)
                    isAddCustomAcpPresented = true
                }
            )
        }
    }

    private func acpAgentRow(_ item: FfiAcpAgentAvailability) -> some View {
        let cmdLine = ([item.spec.command] + item.spec.args).joined(separator: " ")
        let acpHarnessId = "acp:\(item.spec.id)"
        let acpHarness = cliHarnesses.first(where: { $0.harnessId == acpHarnessId })
        let rowUpdating = updatingAllClis || updatingHarnessId == acpHarnessId
        return HStack(spacing: OrbitSpacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.spec.name)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text(item.installed ? OrbitL10n.tr("Installed") : OrbitL10n.tr("Not Installed"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(item.installed ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (item.installed ? palette.direct : palette.fgMuted).opacity(0.12),
                            in: Capsule()
                        )
                        .fixedSize()
                }
                Text(cmdLine)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: OrbitSpacing.sm) {
                if let h = acpHarness, h.installed, h.canUpdate {
                    Button {
                        runUpdateHarnesses(harnessIds: [h.harnessId], includeAcp: true)
                    } label: {
                        Group {
                            if rowUpdating {
                                OrbitSpinnerRingView(color: palette.primary, size: 12)
                                    .frame(minWidth: 48, minHeight: 32)
                            } else {
                                Text(OrbitL10n.tr("Update"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.sm)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 32)
                                    .background(palette.subtleFill, in: Capsule())
                            }
                        }
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(updatingAllClis || updatingHarnessId != nil)
                    .accessibilityLabel(OrbitL10n.fmt("Update %@", item.spec.name))
                }

                Button {
                    testAcpAgent(agentId: item.spec.id)
                } label: {
                    Group {
                        if testingAgentId == item.spec.id {
                            OrbitSpinnerRingView(color: palette.primary, size: 12)
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: 32)
                        } else {
                            Text(OrbitL10n.tr("Test"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, 6)
                                .frame(minHeight: 32)
                                .background(palette.subtleFill, in: Capsule())
                        }
                    }
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(testingAgentId != nil)
                .accessibilityLabel(OrbitL10n.fmt("Test %@", item.spec.name))

                if item.spec.source == .custom {
                    Button {
                        OrbitHaptics.trigger(.warning)
                        confirmDeleteAcp = item
                    } label: {
                        Image(systemName: "trash")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.danger)
                            .frame(width: 32, height: 32)
                            .background(palette.subtleFill, in: Circle())
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(OrbitL10n.fmt("Delete %@", item.spec.name))
                }
            }
        }
    }

    private func selectDefaultProvider(_ catalog: FfiProviderModelCatalog) {
        OrbitHaptics.trigger(.selection)
        let effectiveFallback = fallbackCatalogs.isEmpty ? (OrbitFallbackCatalogCache.cached ?? []) : fallbackCatalogs
        let resolved: FfiProviderModelCatalog = {
            if !catalog.models.isEmpty { return catalog }
            if let live = hostDetail?.providerCatalogs.first(where: { $0.provider == catalog.provider && !$0.models.isEmpty }) {
                return live
            }
            if let fb = effectiveFallback.first(where: { $0.provider == catalog.provider && !$0.models.isEmpty }) {
                return fb
            }
            return store.catalog(for: catalog.provider)
        }()
        let defaultModel = resolved.configuredDefaultModel
            ?? resolved.models.first(where: { $0.isDefault })?.id
            ?? resolved.models.first?.id
        let defaultEffort = resolved.configuredDefaultEffort
        store.setHostDefaultComposerSelection(
            hostId: targetHostId,
            provider: catalog.provider,
            modelId: defaultModel,
            effort: defaultEffort
        )
    }

    private func selectDefaultModel(
        _ modelId: String,
        currentDefault: (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?)
    ) {
        OrbitHaptics.trigger(.selection)
        store.setHostDefaultComposerSelection(
            hostId: targetHostId,
            provider: currentDefault.provider,
            modelId: modelId,
            effort: currentDefault.effort
        )
    }

    private func selectDefaultEffort(
        _ effort: FfiReasoningEffort,
        currentDefault: (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?)
    ) {
        OrbitHaptics.trigger(.selection)
        store.setHostDefaultComposerSelection(
            hostId: targetHostId,
            provider: currentDefault.provider,
            modelId: currentDefault.modelId,
            effort: effort
        )
    }

    @MainActor
    private func loadFallbackCatalogsIfNeeded() async {
        guard fallbackCatalogs.isEmpty else { return }
        if let cached = OrbitFallbackCatalogCache.cached, !cached.isEmpty {
            fallbackCatalogs = cached
            return
        }
        guard let core = store.core else { return }
        let capturedNonce = scopeNonce
        let detached = Task.detached(priority: .userInitiated) { () -> [FfiProviderModelCatalog] in
            guard !Task.isCancelled else { return [] }
            return core.fallbackProviderCatalogs()
        }
        let loaded = await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
        guard !Task.isCancelled, scopeNonce == capturedNonce, !loaded.isEmpty else { return }
        OrbitFallbackCatalogCache.cached = loaded
        fallbackCatalogs = loaded
    }

    @MainActor
    private func refreshAll(force: Bool) async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        loadingRegistry = true
        defer {
            if scopeNonce == capturedNonce {
                loadingRegistry = false
            }
        }

        _ = await store.runScopedCoreRpc(hostId: target) { core, hid in
            core.refreshProviderModels(hostId: hid, forceRefresh: force)
        }
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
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

        async let harnessesOutcome = store.listCliHarnesses(hostId: target, includeAcp: true)
        async let routingOutcome = store.getTaskRoutingSnapshot(hostId: target)
        let (hRes, rRes) = await (harnessesOutcome, routingOutcome)
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        if case let .success(harnesses) = hRes {
            cliHarnesses = harnesses
        }
        if case let .success(routing) = rRes {
            routingSnapshot = routing
        }
    }

    @MainActor
    private func runRefreshModelsNow() {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !refreshingModelsNow, !updatingAllClis else { return }
        let capturedNonce = scopeNonce
        refreshingModelsNow = true
        OrbitHaptics.trigger(.action)
        harnessMutationTask?.cancel()
        harnessMutationTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    refreshingModelsNow = false
                    harnessMutationTask = nil
                }
            }
            let outcome = await store.refreshProviderModelsNow(hostId: target, forceRefresh: true)
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(summary):
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.fmt("Refreshed %d models across %d CLIs", summary.models, summary.providers))
                if case let .success(h) = await store.listCliHarnesses(hostId: target, includeAcp: true), scopeNonce == capturedNonce {
                    cliHarnesses = h
                }
                if case let .success(r) = await store.getTaskRoutingSnapshot(hostId: target), scopeNonce == capturedNonce {
                    routingSnapshot = r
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
    private func runUpdateHarnesses(harnessIds: [String], includeAcp: Bool) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !updatingAllClis, updatingHarnessId == nil else { return }
        let capturedNonce = scopeNonce
        let isAll = harnessIds.isEmpty
        if isAll {
            updatingAllClis = true
        } else {
            updatingHarnessId = harnessIds.first
        }
        OrbitHaptics.trigger(.action)
        harnessMutationTask?.cancel()
        harnessMutationTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    updatingAllClis = false
                    updatingHarnessId = nil
                    harnessMutationTask = nil
                }
            }
            let outcome = await store.updateCliHarnesses(
                hostId: target,
                harnessIds: harnessIds,
                includeAcp: includeAcp,
                refreshModels: true
            )
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(report):
                OrbitHaptics.trigger(report.failedCount > 0 ? .warning : .success)
                if report.failedCount > 0 {
                    store.showToast(
                        OrbitL10n.fmt("Updated %d, %d up to date, %d failed", report.upgradedCount, report.upToDateCount, report.failedCount),
                        isWarning: true
                    )
                } else {
                    store.showToast(
                        OrbitL10n.fmt("Updated %d, %d up to date · models refreshed", report.upgradedCount, report.upToDateCount)
                    )
                }
                if case let .success(h) = await store.listCliHarnesses(hostId: target, includeAcp: true), scopeNonce == capturedNonce {
                    cliHarnesses = h
                }
                if case let .success(r) = await store.getTaskRoutingSnapshot(hostId: target), scopeNonce == capturedNonce {
                    routingSnapshot = r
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
    private func runPullRecommendedRouting(resetCustomOverrides: Bool) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !pullingRecommended else { return }
        let capturedNonce = scopeNonce
        pullingRecommended = true
        OrbitHaptics.trigger(.action)
        routingMutationTask?.cancel()
        routingMutationTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    pullingRecommended = false
                    routingMutationTask = nil
                }
            }
            let outcome = await store.refreshRecommendedTaskRouting(
                hostId: target,
                sourceUrl: nil,
                resetCustomOverrides: resetCustomOverrides
            )
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(snap):
                routingSnapshot = snap
                OrbitHaptics.trigger(.success)
                store.showToast(
                    OrbitL10n.fmt("Pulled recommended config (rev %@)", snap.recommendedSource?.revision ?? "latest")
                )
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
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
        testAcpTask?.cancel()
        testAcpTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    testingAgentId = nil
                    testAcpTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.testAcpAgent(hostId: hid, agentId: agentId, cwd: nil)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(probe):
                if probe.ok {
                    OrbitHaptics.trigger(.success)
                    store.showToast(OrbitL10n.fmt("%@ ready · %dms", probe.agentId, Int(clamping: probe.latencyMs)))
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
        deleteAcpTask?.cancel()
        deleteAcpTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    deleteAcpTask = nil
                }
            }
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
    @State private var saveTask: Task<Void, Never>? = nil

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private var canSave: Bool {
        !saving
            && !agentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                if let err = formError, !err.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }

                Section {
                    fieldRow(label: OrbitL10n.tr("Agent ID"), placeholder: "my-acp-agent", text: $agentId, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Display Name"), placeholder: OrbitL10n.tr("My ACP Agent"), text: $name, isMono: false)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Command"), placeholder: "npx", text: $command, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Arguments"), placeholder: "-y @example/acp-agent", text: $argsText, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }
            .orbitSubpageListStyle(palette)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(OrbitL10n.tr("Add Custom ACP Agent"))
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear {
                saveTask?.cancel()
                saveTask = nil
                saving = false
            }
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
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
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
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.upsertCustomAcpAgent(hostId: hid, spec: spec)
            }
            guard !Task.isCancelled else { return }
            saving = false
            saveTask = nil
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

    private struct Scope: Equatable {
        let hostId: String
        let rootEpoch: UInt64
        let hostEpoch: UInt64
    }

    @State private var loadedHostId: String?
    @State private var guardianLoadError: String?
    @State private var loadGeneration: UInt64 = 0
    @State private var guardianSnapshot: GuardianConfigSnapshotView? = nil
    @State private var rules: [PermissionRuleRecord] = []
    @State private var loading: Bool = false
    @State private var savingGuardian: Bool = false
    @State private var saveGuardianTask: Task<Void, Never>? = nil
    @State private var deleteRuleTask: Task<Void, Never>? = nil
    @State private var errorText: String? = nil
    @State private var isAddRulePresented: Bool = false
    @State private var confirmDeleteRule: PermissionRuleRecord? = nil
    @State private var scopeNonce: UInt64 = 0

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private var currentScope: Scope {
        Scope(hostId: hostId, rootEpoch: rootEpoch, hostEpoch: store.hostSelectionEpoch)
    }

    var body: some View {
        let scope = currentScope

        List {
            if hostId.isEmpty {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "shield",
                        title: OrbitL10n.tr("No Host Selected"),
                        subtitle: OrbitL10n.tr("Pair or select a host to configure Guardian policy and rules.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "permissions_guardian", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            } else {
                if let err = errorText, !err.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }

                // 1. Guardian Policy (NO duplicate Default Permission Mode — exclusively in General H-55!)
                if let error = guardianLoadError, !error.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: error)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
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
        .orbitSubpageListStyle(palette)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await loadAll()
            }
        }
        .navigationTitle(OrbitL10n.tr("Permissions & Guardian"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scope) {
            cancelMutationTasks()
            scopeNonce &+= 1
            savingGuardian = false
            loading = false
            if loadedHostId != hostId {
                loadedHostId = hostId
                guardianSnapshot = (hostId == store.selectedHostId) ? store.guardianConfigSnapshot : nil
                rules = (hostId == store.selectedHostId) ? store.permissionRules : []
            }
            errorText = nil
            guardianLoadError = nil
            await loadAll()
        }
        .onDisappear {
            cancelMutationTasks()
            scopeNonce &+= 1
            loadGeneration &+= 1
            savingGuardian = false
            loading = false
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

    @MainActor
    private func cancelMutationTasks() {
        saveGuardianTask?.cancel()
        saveGuardianTask = nil
        deleteRuleTask?.cancel()
        deleteRuleTask = nil
    }

    private var guardianSection: some View {
        Section {
            if loading && guardianSnapshot == nil {
                OrbitSubpageLoadingRow()
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if let cfg = guardianSnapshot?.config {
                Toggle(OrbitL10n.tr("Enable Guardian"), isOn: Binding(
                    get: { cfg.enabled },
                    set: { val in
                        var next = cfg
                        next.enabled = val
                        saveGuardian(next)
                    }
                ))
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .tint(palette.direct)
                .disabled(savingGuardian)
                .orbitSubpageRowSurface(palette, focusKey: "permissions_guardian", activeFocusKey: focusKey, insets: Self.rowInsets)

                if cfg.enabled {
                    HStack(spacing: OrbitSpacing.sm) {
                        Text(OrbitL10n.tr("Max Auto-Approve Risk"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer(minLength: OrbitSpacing.xs)
                        HStack(spacing: OrbitSpacing.sm) {
                            riskChip(label: OrbitL10n.tr("guardian.riskLow", defaultValue: "Low"), level: .low, current: cfg.autoApproveMaxRisk) {
                                var next = cfg
                                next.autoApproveMaxRisk = .low
                                saveGuardian(next)
                            }
                            riskChip(label: OrbitL10n.tr("guardian.riskMedium", defaultValue: "Medium"), level: .medium, current: cfg.autoApproveMaxRisk) {
                                var next = cfg
                                next.autoApproveMaxRisk = .medium
                                saveGuardian(next)
                            }
                        }
                    }
                    .orbitSubpageRowSurface(
                        palette,
                        insets: EdgeInsets(top: OrbitSpacing.xs, leading: OrbitSpacing.lg, bottom: OrbitSpacing.xs, trailing: OrbitSpacing.lg)
                    )

                    Toggle(OrbitL10n.tr("Auto-Approve Read-Only Tools"), isOn: Binding(
                        get: { cfg.allowReadOnlyTools },
                        set: { val in
                            var next = cfg
                            next.allowReadOnlyTools = val
                            saveGuardian(next)
                        }
                    ))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .tint(palette.direct)
                    .disabled(savingGuardian)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    Toggle(OrbitL10n.tr("Auto-Approve Workspace Tests"), isOn: Binding(
                        get: { cfg.allowWorkspaceTests },
                        set: { val in
                            var next = cfg
                            next.allowWorkspaceTests = val
                            saveGuardian(next)
                        }
                    ))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .tint(palette.direct)
                    .disabled(savingGuardian)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    Toggle(OrbitL10n.tr("LLM Tier-2 Classifier"), isOn: Binding(
                        get: { cfg.llmTier2Enabled },
                        set: { val in
                            var next = cfg
                            next.llmTier2Enabled = val
                            saveGuardian(next)
                        }
                    ))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .tint(palette.direct)
                    .disabled(savingGuardian)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else {
                OrbitSubpageEmptyRow(
                    icon: "shield",
                    title: OrbitL10n.tr("Guardian Unavailable"),
                    subtitle: OrbitL10n.tr("Pull down to reload Guardian policy from this host.")
                )
                .orbitSubpageRowSurface(palette, focusKey: "permissions_guardian", activeFocusKey: focusKey, insets: Self.rowInsets)
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Guardian Policy"))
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
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(savingGuardian)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func recentAuditsSection(_ audits: [GuardianAuditEntry]) -> some View {
        Section {
            ForEach(audits, id: \.id) { audit in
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
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(color)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(color.opacity(0.14), in: Capsule())
                        .fixedSize()

                    VStack(alignment: .leading, spacing: 2) {
                        Text(audit.targetSummary.isEmpty ? audit.toolName : audit.targetSummary)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(audit.assessment.reason)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Recent Guardian Audits"))
        }
    }

    private var permissionRulesSection: some View {
        Section {
            if rules.isEmpty && !loading {
                OrbitSubpageEmptyRow(
                    icon: "list.bullet.rectangle",
                    title: OrbitL10n.tr("No Permission Rules"),
                    subtitle: OrbitL10n.tr("Add allow or deny rules for shell commands, file paths, or MCP tools.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if !rules.isEmpty {
                ForEach(rules, id: \.id) { rule in
                    let isAllow = rule.decision == .allow
                    let color = isAllow ? palette.direct : palette.danger
                    let scopeLabel = rule.scopeKind == .project ? OrbitL10n.tr("Project") : OrbitL10n.tr("Host")
                    HStack(spacing: OrbitSpacing.sm) {
                        Text(isAllow ? OrbitL10n.tr("Allow") : OrbitL10n.tr("Deny"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(color)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(color.opacity(0.14), in: Capsule())
                            .fixedSize()

                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.pattern)
                                .font(OrbitTypography.code(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(2)
                            Text(OrbitL10n.fmt(
                                "%@ · %@ · %llu hits",
                                toolKindLabel(rule.toolKind),
                                scopeLabel,
                                rule.matchCount
                            ))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            OrbitHaptics.trigger(.warning)
                            confirmDeleteRule = rule
                        } label: {
                            Image(systemName: "trash")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.danger)
                                .frame(width: 32, height: 32)
                                .background(palette.subtleFill, in: Circle())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(OrbitL10n.fmt("Delete \"%@\"", rule.pattern))
                    }
                    .orbitSubpageRowSurface(
                        palette,
                        insets: EdgeInsets(top: 8, leading: OrbitSpacing.lg, bottom: 8, trailing: OrbitSpacing.lg)
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            OrbitHaptics.trigger(.warning)
                            confirmDeleteRule = rule
                        } label: {
                            Label(OrbitL10n.tr("Delete"), systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            OrbitSubpageSectionHeader(
                title: OrbitL10n.tr("Permission Rules"),
                trailingTitle: OrbitL10n.tr("Add"),
                trailingSystemImage: "plus",
                trailingIsCapsule: true,
                trailingAccessibilityLabel: OrbitL10n.tr("Add Permission Rule"),
                trailingAction: {
                    OrbitHaptics.trigger(.selection)
                    isAddRulePresented = true
                }
            )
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
        saveGuardianTask?.cancel()
        saveGuardianTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    savingGuardian = false
                    saveGuardianTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.updateGuardianConfig(hostId: hid, config: config)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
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
        deleteRuleTask?.cancel()
        deleteRuleTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    deleteRuleTask = nil
                }
            }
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
    @State private var saveTask: Task<Void, Never>? = nil

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private func resolveProjectCwd(in cwds: [String]) -> String? {
        let clean = selectedProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, clean != "~", cwds.contains(clean) {
            return clean
        }
        if hostId == store.selectedHostId {
            let active = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if !active.isEmpty, active != "~" {
                return active
            }
        }
        return cwds.first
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
        let cwds = orbitCollectHostProjectCwds(store: store, hostId: hostId)
        let resolvedCwd = resolveProjectCwd(in: cwds)
        let canSubmitRule: Bool = {
            guard !saving, !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            if scopeKind == .project {
                return resolvedCwd != nil
            }
            return true
        }()

        NavigationStack {
            List {
                if let err = formError, !err.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }

                Section {
                    HStack {
                        Text(OrbitL10n.tr("Decision"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                        Picker(OrbitL10n.tr("Decision"), selection: $decision) {
                            Text(OrbitL10n.tr("Allow")).tag(PermissionRuleDecision.allow)
                            Text(OrbitL10n.tr("Deny")).tag(PermissionRuleDecision.deny)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 164)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    HStack {
                        Text(OrbitL10n.tr("Tool"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                        Picker(OrbitL10n.tr("Tool"), selection: $toolKind) {
                            Text(OrbitL10n.tr("Shell")).tag(PermissionRuleToolKind.shell)
                            Text(OrbitL10n.tr("File Write")).tag(PermissionRuleToolKind.fileWrite)
                            Text(OrbitL10n.tr("File Read")).tag(PermissionRuleToolKind.fileRead)
                            Text(OrbitL10n.tr("MCP Tool")).tag(PermissionRuleToolKind.mcpTool)
                            Text(OrbitL10n.tr("Network")).tag(PermissionRuleToolKind.network)
                            Text(OrbitL10n.tr("Any")).tag(PermissionRuleToolKind.any)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .tint(palette.fgPrimary)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    HStack {
                        Text(OrbitL10n.tr("Scope"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                        Picker(OrbitL10n.tr("Scope"), selection: $scopeKind) {
                            Text(OrbitL10n.tr("Host")).tag(PermissionRuleScopeKind.host)
                            Text(OrbitL10n.tr("Project")).tag(PermissionRuleScopeKind.project)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 164)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    if scopeKind == .project {
                        if let projectCwd = resolvedCwd {
                            HStack(spacing: OrbitSpacing.sm) {
                                Text(OrbitL10n.tr("Project"))
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgPrimary)
                                Spacer(minLength: OrbitSpacing.sm)
                                if cwds.count > 1 {
                                    Picker(OrbitL10n.tr("Project"), selection: Binding(
                                        get: { projectCwd },
                                        set: { selectedProjectCwd = $0 }
                                    )) {
                                        ForEach(cwds, id: \.self) { cwd in
                                            Text(OrbitFormatters.shortPath(cwd)).tag(cwd)
                                        }
                                    }
                                    .labelsHidden()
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
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                        } else {
                            Text(OrbitL10n.tr("No project directory is available on this host. Switch scope to Host or open a workspace first."))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.warning)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                        }
                    }

                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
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
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        Text(OrbitL10n.tr("Note (Optional)"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                        TextField(OrbitL10n.tr("Reason for this rule"), text: $note)
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(minHeight: 30)
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }
            .orbitSubpageListStyle(palette)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(OrbitL10n.tr("Add Permission Rule"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(OrbitL10n.tr("Cancel")) { dismiss() }
                        .foregroundStyle(palette.fgSecondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Save")) { saveRule(resolvedProjectCwd: resolvedCwd) }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                        .disabled(!canSubmitRule)
                }
            }
            .onAppear {
                if selectedProjectCwd.isEmpty, let initial = resolvedCwd {
                    selectedProjectCwd = initial
                }
            }
            .onDisappear {
                saveTask?.cancel()
                saveTask = nil
                saving = false
            }
        }
    }

    @MainActor
    private func saveRule(resolvedProjectCwd: String?) {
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
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.upsertPermissionRule(hostId: hid, rule: input)
            }
            guard !Task.isCancelled else { return }
            saving = false
            saveTask = nil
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

    private struct Scope: Equatable {
        let hostId: String
        let rootEpoch: UInt64
        let hostEpoch: UInt64
        let days: UInt32
    }

    @State private var selectedDays: UInt32 = 7
    @State private var breakdownKind: OrbitUsageBreakdownKind = .provider
    @State private var breakdownExpanded: Bool = false
    @State private var snapshot: FfiUsageInsightsSnapshot? = nil
    @State private var loading: Bool = false
    @State private var errorText: String? = nil
    @State private var scopeNonce: UInt64 = 0

    private static let defaultVisibleBreakdownRows = 5
    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)
    private static let quotaInsets = EdgeInsets(top: OrbitSpacing.md, leading: OrbitSpacing.lg, bottom: OrbitSpacing.md, trailing: OrbitSpacing.lg)

    private var currentScope: Scope {
        Scope(hostId: hostId, rootEpoch: rootEpoch, hostEpoch: store.hostSelectionEpoch, days: selectedDays)
    }

    private var quotas: [FfiProviderQuota] {
        guard !hostId.isEmpty else { return store.currentHostDetail?.quotas ?? [] }
        return store.hostDetailsByHostId[hostId]?.quotas
            ?? (hostId == store.selectedHostId ? store.currentHostDetail?.quotas : nil)
            ?? []
    }

    private var partitionedQuotas: OrbitPartitionedQuotasProjection {
        let quotaInputs: [OrbitQuotaSnapshotInput] = quotas.map { q in
            OrbitQuotaSnapshotInput(
                providerSlug: Self.providerSlug(q.provider),
                providerLabel: q.providerLabel,
                status: Self.mapQuotaStatus(q.status),
                accountSlotId: q.accountSlotId,
                accountLabel: q.accountLabel,
                windows: q.windows.map { w in
                    OrbitQuotaWindowInput(
                        label: w.label,
                        usedPercent: Double(w.usedPercent),
                        resetsAtRfc3339: w.resetsAtRfc3339,
                        unknown: w.unknown
                    )
                },
                creditsRemaining: q.creditsRemaining,
                error: q.error
            )
        }
        let forecastInputs: [OrbitQuotaForecastInput] = (snapshot?.forecasts ?? []).map { fc in
            OrbitQuotaForecastInput(
                providerSlug: fc.provider,
                accountSlotId: fc.accountSlotId,
                windowLabel: fc.windowLabel,
                burnRatePctPerHour: fc.burnRatePctPerHour,
                estimatedDepletionSecs: fc.estimatedDepletionSecs,
                likelyToExhaustBeforeReset: fc.likelyToExhaustBeforeReset
            )
        }
        return OrbitUsageQuotasLogic.projectQuotas(quotaInputs, forecasts: forecastInputs)
    }

    private var spendOverview: OrbitSpendOverviewProjection? {
        guard let snap = snapshot else { return nil }
        let totalTokens = snap.totalInputTokens &+ snap.totalOutputTokens &+ snap.totalCacheReadTokens &+ snap.totalCacheWriteTokens
        let dailyInputs = snap.daily.map { OrbitUsageDailyInput(costUsd: $0.costUsd, turns: $0.turns) }
        return OrbitUsageQuotasLogic.buildSpendOverview(
            totalCostUsd: snap.totalCostUsd,
            totalCacheSavingsUsd: snap.totalCacheSavingsUsd,
            totalTokens: totalTokens,
            totalTurns: snap.totalTurns,
            daily: dailyInputs,
            selectedDays: selectedDays,
            hasBreakdownItems: !snap.byModel.isEmpty || !snap.byProject.isEmpty
        )
    }

    private var breakdownRows: [OrbitUsageBreakdownRowProjection] {
        guard let snap = snapshot else { return [] }
        let models = snap.byModel.map { m in
            OrbitUsageModelInput(
                providerSlug: m.provider,
                model: m.model,
                totalTokens: m.inputTokens &+ m.outputTokens &+ m.cacheReadTokens &+ m.cacheWriteTokens,
                costUsd: m.costUsd,
                turns: m.turns
            )
        }
        let projects = snap.byProject.map { p in
            OrbitUsageProjectInput(
                workspaceCwd: p.workspaceCwd,
                totalTokens: p.totalTokens,
                costUsd: p.costUsd,
                turns: p.turns
            )
        }
        return OrbitUsageQuotasLogic.buildBreakdownRows(models: models, projects: projects, view: breakdownKind)
    }

    var body: some View {
        let scope = currentScope
        let projectedQuotas = partitionedQuotas
        let hasQuotas = !projectedQuotas.active.isEmpty || !projectedQuotas.errors.isEmpty
        let overview = spendOverview
        let allBreakdown = breakdownRows
        let visibleBreakdown = breakdownExpanded
            ? allBreakdown
            : Array(allBreakdown.prefix(Self.defaultVisibleBreakdownRows))
        let hiddenBreakdownCount = max(0, allBreakdown.count - Self.defaultVisibleBreakdownRows)
        let hasAnyBreakdownData = snapshot.map { !$0.byModel.isEmpty || !$0.byProject.isEmpty } ?? false

        List {
            if hostId.isEmpty {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "chart.bar",
                        title: OrbitL10n.tr("No Host Selected"),
                        subtitle: OrbitL10n.tr("Pair or select a host to inspect usage insights and quotas.")
                    )
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else {
                // Section 1: Subscription Quotas (top priority, deterministic multi-account order)
                if hasQuotas {
                    quotasSection(projectedQuotas)
                }

                // Section 2: Spend + 7D/30D period selector + Unified Breakdown
                Section {
                    Picker(OrbitL10n.tr("Usage Period"), selection: $selectedDays) {
                        Text(OrbitL10n.tr("7 Days")).tag(UInt32(7))
                        Text(OrbitL10n.tr("30 Days")).tag(UInt32(30))
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .onChange(of: selectedDays) { _ in
                        breakdownExpanded = false
                        OrbitHaptics.trigger(.selection)
                    }
                    .orbitSettingsFocusHighlight("usage_quotas", activeFocusKey: focusKey)
                    .orbitSubpageClearRow()

                    if loading && overview == nil {
                        OrbitSubpageLoadingRow()
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    } else if let err = errorText, !err.isEmpty {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    } else if let overview {
                        spendOverviewRow(overview)
                            .orbitSubpageRowSurface(palette, insets: Self.quotaInsets)

                        if hasAnyBreakdownData {
                            Picker(OrbitL10n.tr("Breakdown"), selection: $breakdownKind) {
                                Text(OrbitL10n.tr("Provider")).tag(OrbitUsageBreakdownKind.provider)
                                Text(OrbitL10n.tr("Model")).tag(OrbitUsageBreakdownKind.model)
                                Text(OrbitL10n.tr("Project")).tag(OrbitUsageBreakdownKind.project)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .onChange(of: breakdownKind) { _ in
                                breakdownExpanded = false
                                OrbitHaptics.trigger(.selection)
                            }
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                            ForEach(visibleBreakdown) { row in
                                breakdownRowView(row)
                                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                            }

                            if hiddenBreakdownCount > 0 {
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    breakdownExpanded.toggle()
                                } label: {
                                    HStack {
                                        Spacer()
                                        Text(
                                            breakdownExpanded
                                                ? OrbitL10n.tr("Show fewer")
                                                : OrbitL10n.fmt("Show %d more", hiddenBreakdownCount)
                                        )
                                        .font(OrbitTypography.meta(.medium))
                                        .foregroundStyle(palette.fgSecondary)
                                        Spacer()
                                    }
                                    .frame(minHeight: 32)
                                }
                                .buttonStyle(.plain)
                                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                            }
                        }
                    }
                } header: {
                    OrbitSubpageSectionHeader(title: OrbitL10n.tr("Spend"))
                } footer: {
                    if !hasQuotas && !loading {
                        Text(OrbitL10n.tr("No active subscription quotas on this host."))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await loadUsage()
            }
        }
        .navigationTitle(OrbitL10n.tr("Usage & Quotas"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scope) {
            scopeNonce &+= 1
            snapshot = nil
            breakdownExpanded = false
            errorText = nil
            loading = false
            await loadUsage()
        }
        .onDisappear {
            scopeNonce &+= 1
            loading = false
        }
    }

    private func quotasSection(_ projected: OrbitPartitionedQuotasProjection) -> some View {
        Section {
            ForEach(projected.active) { quota in
                quotaBlock(quota)
                    .orbitSubpageRowSurface(palette, insets: Self.quotaInsets)
            }
            ForEach(projected.errors) { errQuota in
                quotaErrorBlock(errQuota)
                    .orbitSubpageRowSurface(palette, insets: Self.quotaInsets)
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Subscription Quotas"))
        }
    }

    private func slotBadge(_ isDefault: Bool, _ slotId: String) -> some View {
        Text(isDefault ? OrbitL10n.tr("Default") : slotId)
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .fixedSize()
    }

    private func quotaBlock(_ quota: OrbitProviderQuotaProjection) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.md) {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitProviderIcon(provider: Self.providerKind(from: quota.providerSlug), size: 16)
                    .accessibilityHidden(true)
                Text(quota.providerLabel)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .fixedSize()
                if quota.showSlotBadge {
                    slotBadge(quota.isDefaultSlot, quota.slotBadgeText)
                }
                if let account = quota.accountLabel, !account.isEmpty {
                    Text(account)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: OrbitSpacing.xs)
                if let credits = quota.creditsText {
                    Text(credits)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .monospacedDigit()
                        .fixedSize()
                }
            }

            ForEach(quota.windowGroups) { group in
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    if let heading = group.groupHeading, !heading.isEmpty {
                        Text(heading)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                    ForEach(group.windows) { win in
                        quotaWindowBar(win)
                    }
                }
            }
        }
    }

    private func quotaErrorBlock(_ errQuota: OrbitQuotaErrorProjection) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitProviderIcon(provider: Self.providerKind(from: errQuota.providerSlug), size: 16)
                    .accessibilityHidden(true)
                Text(errQuota.providerLabel)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .fixedSize()
                if errQuota.showSlotBadge {
                    slotBadge(errQuota.isDefaultSlot, errQuota.slotBadgeText)
                }
                if let account = errQuota.accountLabel, !account.isEmpty {
                    Text(account)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: OrbitSpacing.xs)
            }
            Text(Self.localizedErrorSummary(errQuota.errorCategory))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.warning)
        }
        .accessibilityElement(children: .combine)
    }

    private func quotaWindowBar(_ window: OrbitQuotaWindowProjection) -> some View {
        let displayLabel = Self.localizedWindowLabel(window.kind, fallback: window.fallbackLabel)
        let textColor: Color = {
            if window.isUnknown { return palette.fgMuted }
            if window.remainingPercent <= 10 { return palette.danger }
            if window.remainingPercent <= 25 { return palette.warning }
            return palette.fgPrimary
        }()
        let barColor: Color = {
            if window.isUnknown { return palette.fgMuted }
            if window.remainingPercent <= 10 { return palette.danger }
            if window.remainingPercent <= 25 { return palette.warning }
            return palette.fgSecondary
        }()
        let percentText = window.isUnknown
            ? "—"
            : OrbitL10n.fmt("%d%% left", window.remainingPercentRounded)
        let resetText = OrbitFormatters.resetCountdown(rfc3339: window.resetsAtRfc3339)
        let paceText = window.paceDurationText.map { OrbitL10n.fmt("~%@ at current pace", $0) }
        let accessibilitySummary = [percentText, resetText, paceText]
            .compactMap { $0 }
            .joined(separator: ", ")

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: OrbitSpacing.sm) {
                Text(displayLabel)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2)
                Spacer(minLength: OrbitSpacing.xs)
                Text(percentText)
                    .font(OrbitTypography.code(.medium))
                    .foregroundStyle(textColor)
                    .monospacedDigit()
                    .fixedSize()
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.subtleFill)
                        .frame(height: 4)
                    if !window.isUnknown && window.remainingPercent > 0 {
                        Capsule()
                            .fill(barColor)
                            .frame(
                                width: max(4, geo.size.width * CGFloat(window.remainingPercent / 100.0)),
                                height: 4
                            )
                    }
                }
            }
            .frame(height: 4)
            .accessibilityHidden(true)

            if resetText != nil || paceText != nil {
                HStack(spacing: OrbitSpacing.xs) {
                    if let reset = resetText {
                        Text(reset)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    if resetText != nil && paceText != nil {
                        Text("·")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    if let pace = paceText {
                        if window.paceLikelyExhaust {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 6, height: 6)
                        }
                        Text(pace)
                            .font(OrbitTypography.meta(window.paceLikelyExhaust ? .medium : .regular))
                            .foregroundStyle(window.paceLikelyExhaust ? palette.warning : palette.fgMuted)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(displayLabel)
        .accessibilityValue(accessibilitySummary)
    }

    private func spendOverviewRow(_ overview: OrbitSpendOverviewProjection) -> some View {
        Group {
            if !overview.hasActivity {
                Text(OrbitL10n.tr("No recorded usage in this period."))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgMuted)
            } else {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.sm) {
                        Text(overview.totalCostText)
                            .font(.system(size: 22, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .monospacedDigit()
                        if let perDay = overview.perActiveDayText {
                            Text(OrbitL10n.fmt("%@/day", perDay))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()
                        }
                    }
                    HStack(spacing: OrbitSpacing.xs) {
                        Text("\(overview.totalTokensCompact) · \(turnsLabel(overview.totalTurns))")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                        if let saved = overview.cacheSavingsText {
                            Text("·")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                            Text(OrbitL10n.fmt("Saved %@", saved))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.direct)
                                .monospacedDigit()
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func breakdownRowView(_ row: OrbitUsageBreakdownRowProjection) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            if let slug = row.providerSlug {
                OrbitProviderIcon(provider: Self.providerKind(from: slug), size: 15)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "folder")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 15, height: 15)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(row.label)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: OrbitSpacing.xs)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.subtleFill)
                            .frame(width: 48, height: 3.5)
                        Capsule()
                            .fill(palette.fgSecondary)
                            .frame(width: max(row.barFraction > 0 ? 3.5 : 0, 48 * CGFloat(row.barFraction)), height: 3.5)
                    }
                    .accessibilityHidden(true)
                    Text(row.valueText)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .monospacedDigit()
                        .fixedSize()
                }
                HStack(spacing: OrbitSpacing.sm) {
                    Text("\(row.compactTokens) · \(turnsLabel(row.turns))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer(minLength: OrbitSpacing.xs)
                    Text(row.shareText)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .fixedSize()
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func turnsLabel(_ count: UInt32) -> String {
        count == 1
            ? OrbitL10n.fmt("%llu turn", UInt64(count))
            : OrbitL10n.fmt("%llu turns", UInt64(count))
    }

    private static func mapQuotaStatus(_ status: FfiQuotaProbeStatus) -> OrbitQuotaProbeStatusKind {
        switch status {
        case .ready: return .ready
        case .unauthenticated: return .unauthenticated
        case .unsupportedAuth: return .unsupportedAuth
        case .error: return .error
        }
    }

    private static func providerSlug(_ kind: FfiProviderKind) -> String {
        switch kind {
        case .claudeCode: return "claude_code"
        case .codex: return "codex"
        case .antigravity: return "antigravity"
        case .geminiCli: return "gemini_cli"
        case .openCode: return "open_code"
        case .cursorAgent: return "cursor_agent"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral_vibe"
        case .augment: return "augment"
        case .acp: return "acp"
        }
    }

    private static func providerKind(from slug: String) -> FfiProviderKind {
        switch slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude_code", "claude": return .claudeCode
        case "codex": return .codex
        case "antigravity", "agy": return .antigravity
        case "gemini_cli", "gemini": return .geminiCli
        case "open_code", "opencode": return .openCode
        case "cursor_agent", "cursor": return .cursorAgent
        case "copilot": return .copilot
        case "goose": return .goose
        case "pi": return .pi
        case "kimi": return .kimi
        case "cline": return .cline
        case "mistral_vibe": return .mistralVibe
        case "augment": return .augment
        default: return .acp
        }
    }

    private static func localizedWindowLabel(_ kind: OrbitQuotaWindowKind, fallback: String) -> String {
        switch kind {
        case .fiveHour: return OrbitL10n.tr("5-hour limit")
        case .weekly: return OrbitL10n.tr("Weekly limit")
        case .weeklyOpus: return OrbitL10n.tr("Opus weekly limit")
        case .rateLimit: return OrbitL10n.tr("Rate limit")
        case .custom: return fallback
        }
    }

    private static func localizedErrorSummary(_ category: OrbitQuotaErrorCategory) -> String {
        switch category {
        case .authExpired:
            return OrbitL10n.tr("Authentication expired — sign in again on this host.")
        case .rateLimited:
            return OrbitL10n.tr("Rate limited while checking quota.")
        case .timeout:
            return OrbitL10n.tr("Timed out checking quota.")
        case .busy:
            return OrbitL10n.tr("Another quota check is already running.")
        case .unavailable:
            return OrbitL10n.tr("Quota service temporarily unavailable.")
        case .generic:
            return OrbitL10n.tr("Unable to check quota right now.")
        }
    }

    @MainActor
    private func loadUsage() async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        let days = selectedDays
        loading = true
        defer {
            if scopeNonce == capturedNonce {
                loading = false
            }
        }
        errorText = nil

        _ = await store.runScopedCoreRpc(hostId: target) { core, hid in
            core.refreshQuotas(hostId: hid)
        }
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        let outcome = await store.fetchUsageInsights(hostId: target, days: days)
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        store.reloadHostDetail(target)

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
