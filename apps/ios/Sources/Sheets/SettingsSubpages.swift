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

private func isValidWebSocketEndpoint(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
          let components = URLComponents(string: trimmed),
          let scheme = components.scheme?.lowercased(),
          scheme == "ws" || scheme == "wss",
          let host = components.host,
          !host.isEmpty else {
        return false
    }
    return true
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
                            let trimmed = fleetRelayDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard isValidWebSocketEndpoint(trimmed) else {
                                relayErrorMessage = OrbitL10n.tr("Enter a valid ws:// or wss:// relay URL with a host.")
                                relayStatusMessage = nil
                                OrbitHaptics.trigger(.warning)
                                return
                            }
                            OrbitHaptics.trigger(.action)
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
    @State private var initialRouteMode: FfiHostRouteMode = .auto
    @State private var routeModeExplicitlyChanged = false
    @State private var customDirectEndpoint = ""
    @State private var relayUrl = ""
    @State private var connectionErrorText: String? = nil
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
        initialRouteMode = host.routeMode
        routeModeExplicitlyChanged = false
        selectedRouteMode = (host.routeMode == .sshTunnel) ? .auto : host.routeMode
        customDirectEndpoint = host.customDirectEndpoint ?? ""
        relayUrl = host.relayUrl ?? ""
        connectionErrorText = nil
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
            .onChange(of: host.meshParticipate) { _, confirmed in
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

                    Picker(
                        OrbitL10n.tr("Route Mode"),
                        selection: Binding(
                            get: { selectedRouteMode },
                            set: { nextMode in
                                guard nextMode != selectedRouteMode || !routeModeExplicitlyChanged else { return }
                                selectedRouteMode = nextMode
                                routeModeExplicitlyChanged = true
                                OrbitHaptics.trigger(.selection)
                            }
                        )
                    ) {
                        ForEach(selectableRouteModes, id: \.self) { mode in
                            Text(OrbitL10n.tr(OrbitFormatters.routeModeLabel(mode))).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if initialRouteMode == .sshTunnel && !routeModeExplicitlyChanged {
                        Text(OrbitL10n.tr("SSH Tunnel mode is active and will be preserved unless you choose another route above."))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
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
                    if let err = connectionErrorText, !err.isEmpty {
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Button {
                        let cleanDirect = customDirectEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanRelay = relayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanDirect.isEmpty && !isValidWebSocketEndpoint(cleanDirect) {
                            connectionErrorText = OrbitL10n.tr("Direct endpoint must be a valid ws:// or wss:// URL with a host.")
                            OrbitHaptics.trigger(.warning)
                            return
                        }
                        if !cleanRelay.isEmpty && !isValidWebSocketEndpoint(cleanRelay) {
                            connectionErrorText = OrbitL10n.tr("Relay URL must be a valid ws:// or wss:// URL with a host.")
                            OrbitHaptics.trigger(.warning)
                            return
                        }
                        connectionErrorText = nil
                        let effectiveRouteMode = (!routeModeExplicitlyChanged && initialRouteMode == .sshTunnel)
                            ? .sshTunnel
                            : selectedRouteMode
                        OrbitHaptics.trigger(.success)
                        store.saveHostConfig(
                            hostId: host.hostId,
                            customName: customHostName,
                            routeMode: effectiveRouteMode,
                            customDirectEndpoint: cleanDirect,
                            relayUrl: cleanRelay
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
                            let cleanRelay = relayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard isValidWebSocketEndpoint(cleanRelay) else {
                                connectionErrorText = OrbitL10n.tr("Relay URL must be a valid ws:// or wss:// URL with a host.")
                                OrbitHaptics.trigger(.warning)
                                return
                            }
                            connectionErrorText = nil
                            OrbitHaptics.trigger(.action)
                            store.applyRelayToFleet(cleanRelay)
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
