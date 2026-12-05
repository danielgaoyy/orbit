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

    private var activeHostId: String {
        store.selectedHostId ?? store.hosts.first?.hostId ?? ""
    }

    private var meshPeers: [ConnectedHostSummary] {
        store.fleetMeshSnapshot[activeHostId] ?? []
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitSettingsSectionHeader(title: OrbitL10n.tr("Fleet Mesh"))
                        HStack(alignment: .top, spacing: OrbitSpacing.md) {
                            Image(systemName: "network")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(palette.accentSky)
                                .padding(.top, 2)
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
                        if meshPeers.isEmpty {
                            OrbitSettingsEmptyCard(
                                icon: "point.3.connected.trianglepath.dotted",
                                title: OrbitL10n.tr("No mesh peers registered"),
                                subtitle: OrbitL10n.tr("Enable Fleet Mesh participation on a host in Settings → Hosts to connect peers.")
                            )
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(meshPeers.enumerated()), id: \.element.registrationId) { idx, peer in
                                    if idx > 0 { OrbitHairline().padding(.leading, 40) }
                                    meshPeerRow(peer)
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
                pendingMeshPeerStates.removeAll()
                peerRequests.removeAll()
                store.refreshRouterAndMesh()
            }
            .onChange(of: store.hostSelectionEpoch) { _ in
                pendingMeshPeerStates.removeAll()
                peerRequests.removeAll()
            }
        }
    }

    private func meshPeerRow(_ peer: ConnectedHostSummary) -> some View {
        let hostId = activeHostId
        return HStack(spacing: OrbitSpacing.md) {
            Circle()
                .fill(meshStatusColor(peer.status))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text(peer.label.isEmpty ? (peer.hostname ?? peer.registrationId) : peer.label)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Text(peer.lastError ?? peer.directEndpoints.first ?? peer.relayUrl ?? "\(peer.status)")
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(peer.lastError != nil ? palette.danger : palette.fgMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Toggle("", isOn: Binding(
                get: { pendingMeshPeerStates[peer.registrationId] ?? peer.enabled },
                set: { enabled in
                    togglePeer(hostId: hostId, registrationId: peer.registrationId, enabled: enabled)
                }
            ))
            .labelsHidden()
            .tint(palette.direct)
            .disabled(peerRequests[peer.registrationId] != nil)
            .onChange(of: peer.enabled) { confirmed in
                if pendingMeshPeerStates[peer.registrationId] == confirmed {
                    pendingMeshPeerStates.removeValue(forKey: peer.registrationId)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 11)
    }

    private func togglePeer(hostId: String, registrationId: String, enabled: Bool) {
        guard !hostId.isEmpty, hostId == activeHostId, peerRequests[registrationId] == nil else { return }
        let request = UUID()
        let previous = pendingMeshPeerStates[registrationId]
        let hostEpoch = store.hostSelectionEpoch
        pendingMeshPeerStates[registrationId] = enabled
        peerRequests[registrationId] = request

        Task { @MainActor in
            let ok = await store.updateFleetMeshPeerWithOutcome(
                hostId: hostId, registrationId: registrationId, enabled: enabled
            )
            guard activeHostId == hostId, store.hostSelectionEpoch == hostEpoch,
                  peerRequests[registrationId] == request else { return }
            peerRequests[registrationId] = nil
            if !ok {
                pendingMeshPeerStates[registrationId] = previous
                store.showToast(store.lastError ?? OrbitL10n.tr("Failed to update mesh peer"), isWarning: true)
                OrbitHaptics.trigger(.warning)
            } else if meshPeers.first(where: { $0.registrationId == registrationId })?.enabled == enabled {
                pendingMeshPeerStates[registrationId] = nil
            }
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
