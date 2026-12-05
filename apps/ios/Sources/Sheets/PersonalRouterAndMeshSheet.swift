import SwiftUI

/// Minimal Fleet Mesh compatibility sheet kept for `AdaptiveWorkspaceShell` references.
/// Per H-54, standalone Personal Agent Router configuration has been retired from Settings;
/// per-host Fleet Mesh participation is configured under `Settings → Hosts → Host Detail`.
struct PersonalRouterAndMeshSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @State private var pendingMeshPeerStates: [String: Bool] = [:]
    @State private var peerRequests: [String: UUID] = [:]
    @State private var peerTasks: [String: Task<Void, Never>] = [:]

    private var activeHostId: String {
        store.selectedHostId ?? store.hosts.first?.hostId ?? ""
    }

    private func compactPeerLabels(
        for peers: [ConnectedHostSummary],
        pairedHosts: [FfiHostCard]
    ) -> [String: String] {
        guard !peers.isEmpty else { return [:] }
        let hostsById = Dictionary(
            pairedHosts.map { ($0.hostId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let inputs = peers.map { peer in
            let matchedHost = peer.hostId.flatMap { hostsById[$0] }
            let trimmedLabel = peer.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = !trimmedLabel.isEmpty ? trimmedLabel : (matchedHost?.displayName ?? "")
            let trimmedHostname = peer.hostname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hostname = !trimmedHostname.isEmpty
                ? trimmedHostname
                : (matchedHost?.hostname.isEmpty == false ? (matchedHost?.hostname ?? "") : peer.registrationId)
            let primaryEndpoint = OrbitEndpointLogic.sanitizeDirectEndpoints(peer.directEndpoints).first
                ?? peer.relayUrl
            return OrbitHostLabelInput(
                hostId: peer.registrationId,
                displayName: displayName,
                hostname: hostname,
                fallbackEndpoint: primaryEndpoint
            )
        }
        return OrbitHostLabelLogic.disambiguatedLabels(for: inputs)
    }

    var body: some View {
        let hosts = store.hosts
        let currentHostId = activeHostId
        let currentHost = hosts.first(where: { $0.hostId == currentHostId })
        let currentHostLabel = currentHost.map { OrbitFormatters.compactHostLabel(for: $0, in: hosts) }
        let peers = store.fleetMeshSnapshot[currentHostId] ?? []
        let peerLabels = compactPeerLabels(for: peers, pairedHosts: hosts)

        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(title: OrbitL10n.tr("Fleet Mesh"))
                            .accessibilityAddTraits(.isHeader)
                        HStack(alignment: .top, spacing: OrbitSpacing.md) {
                            Image(systemName: "network")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(palette.accentSky)
                                .padding(.top, 2)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("Managed per Host"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(OrbitL10n.tr("Configure Fleet Mesh participation and pairing per machine in Settings → Hosts."))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(OrbitSpacing.lg)
                        .orbitGroupedInsetCard()
                    }

                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(title: OrbitL10n.tr("Mesh Peers"))
                            .accessibilityAddTraits(.isHeader)
                        if peers.isEmpty {
                            if #available(iOS 17.0, *) {
                                ContentUnavailableView(
                                    OrbitL10n.tr("No mesh peers registered"),
                                    systemImage: "point.3.connected.trianglepath.dotted",
                                    description: Text(OrbitL10n.tr("Enable Fleet Mesh participation on a host in Settings → Hosts to connect peers."))
                                )
                                .padding(.vertical, OrbitSpacing.md)
                                .frame(maxWidth: .infinity)
                                .orbitGroupedInsetCard()
                            } else {
                                OrbitSettingsEmptyCard(
                                    icon: "point.3.connected.trianglepath.dotted",
                                    title: OrbitL10n.tr("No mesh peers registered"),
                                    subtitle: OrbitL10n.tr("Enable Fleet Mesh participation on a host in Settings → Hosts to connect peers.")
                                )
                            }
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(peers.enumerated()), id: \.element.registrationId) { idx, peer in
                                    if idx > 0 { OrbitHairline().padding(.leading, 40) }
                                    let peerLabel = peerLabels[peer.registrationId]
                                        ?? OrbitHostLabelLogic.compactLabel(
                                            displayName: peer.label,
                                            hostname: peer.hostname ?? peer.registrationId
                                        )
                                    meshPeerRow(peer, hostId: currentHostId, peerLabel: peerLabel)
                                }
                            }
                            .orbitGroupedInsetCard()
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, OrbitSpacing.md)
                .padding(.bottom, OrbitSpacing.xxl)
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Fleet Mesh"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if hosts.count > 1, let hostLabel = currentHostLabel, !hostLabel.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Text(hostLabel)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.primary)
                }
            }
            .refreshable {
                await OrbitSettingsRefreshHelper.settle {
                    store.refreshRouterAndMesh()
                }
            }
            .onAppear {
                store.refreshRouterAndMesh()
            }
            .onChange(of: activeHostId) { _ in
                cancelAllPeerTasks()
                pendingMeshPeerStates.removeAll()
                peerRequests.removeAll()
                store.refreshRouterAndMesh()
            }
            .onChange(of: store.hostSelectionEpoch) { _ in
                cancelAllPeerTasks()
                pendingMeshPeerStates.removeAll()
                peerRequests.removeAll()
            }
            .onDisappear {
                cancelAllPeerTasks()
            }
        }
    }

    private func meshPeerRow(
        _ peer: ConnectedHostSummary,
        hostId: String,
        peerLabel: String
    ) -> some View {
        let statusLabel = meshStatusLabel(peer.status)
        let subtitle = peer.lastError
            ?? peer.directEndpoints.first
            ?? peer.relayUrl
            ?? statusLabel

        return Toggle(isOn: Binding(
            get: { pendingMeshPeerStates[peer.registrationId] ?? peer.enabled },
            set: { enabled in
                OrbitHaptics.trigger(.selection)
                togglePeer(hostId: hostId, registrationId: peer.registrationId, enabled: enabled)
            }
        )) {
            HStack(spacing: OrbitSpacing.md) {
                Circle()
                    .fill(meshStatusColor(peer.status))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(peerLabel)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(subtitle)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(peer.lastError != nil ? palette.danger : palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .tint(palette.direct)
        .disabled(peerRequests[peer.registrationId] != nil)
        .accessibilityLabel("\(peerLabel), \(statusLabel)")
        .accessibilityHint(peer.lastError ?? "")
        .onChange(of: peer.enabled) { confirmed in
            if pendingMeshPeerStates[peer.registrationId] == confirmed {
                pendingMeshPeerStates.removeValue(forKey: peer.registrationId)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.md)
        .frame(minHeight: OrbitSpacing.hitTarget)
    }

    private func cancelAllPeerTasks() {
        for task in peerTasks.values {
            task.cancel()
        }
        peerTasks.removeAll()
    }

    private func togglePeer(hostId: String, registrationId: String, enabled: Bool) {
        guard !hostId.isEmpty, hostId == activeHostId, peerRequests[registrationId] == nil else { return }
        let request = UUID()
        let previous = pendingMeshPeerStates[registrationId]
        let hostEpoch = store.hostSelectionEpoch
        pendingMeshPeerStates[registrationId] = enabled
        peerRequests[registrationId] = request
        peerTasks[registrationId]?.cancel()

        peerTasks[registrationId] = Task { @MainActor in
            let ok = await store.updateFleetMeshPeerWithOutcome(
                hostId: hostId, registrationId: registrationId, enabled: enabled
            )
            guard !Task.isCancelled,
                  activeHostId == hostId,
                  store.hostSelectionEpoch == hostEpoch,
                  peerRequests[registrationId] == request else { return }
            peerRequests[registrationId] = nil
            peerTasks[registrationId] = nil
            let latestPeers = store.fleetMeshSnapshot[hostId] ?? []
            if !ok {
                pendingMeshPeerStates[registrationId] = previous
                store.showToast(store.lastError ?? OrbitL10n.tr("Failed to update mesh peer"), isWarning: true)
                OrbitHaptics.trigger(.warning)
            } else if latestPeers.first(where: { $0.registrationId == registrationId })?.enabled == enabled {
                pendingMeshPeerStates[registrationId] = nil
            }
        }
    }

    private func meshStatusLabel(_ status: ConnectedHostStatus) -> String {
        switch status {
        case .online: return OrbitL10n.tr("Online")
        case .connecting: return OrbitL10n.tr("Connecting")
        case .error: return OrbitL10n.tr("Error")
        case .disabled: return OrbitL10n.tr("Disabled")
        }
    }

    private func meshStatusColor(_ status: ConnectedHostStatus) -> Color {
        switch status {
        case .online: return palette.direct
        case .connecting: return palette.warning
        case .error: return palette.danger
        case .disabled: return palette.fgMuted
        }
    }
}
