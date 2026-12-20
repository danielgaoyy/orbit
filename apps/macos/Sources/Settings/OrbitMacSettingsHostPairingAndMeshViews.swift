import Foundation
import SwiftUI

enum OrbitAddHostTab: String, CaseIterable, Identifiable {
    case pairingUri
    case sshDeploy
    case localDaemon
    var id: String { rawValue }
}

enum OrbitSshPortValidation: Equatable, Sendable {
    case valid(UInt16?)
    case invalid(String)
}

struct OrbitHostIdSheetBox: Identifiable {
    let id: String
}

// MARK: - 3-Tab Add Host Form Section

struct OrbitAddHostFormSection: View {
    @Binding var addHostTab: OrbitAddHostTab
    @Binding var pairingUriInput: String
    @Binding var customSshAlias: String
    @Binding var customSshPortText: String
    @Binding var sshValidationError: String?
    @Binding var sshSearchQuery: String
    let isPairingUri: Bool
    let isPairingLocal: Bool
    let pairingSshAlias: String?
    let hasDesktopBridge: Bool
    let sshHosts: [FfiSshHostItem]
    let filteredSshHosts: [FfiSshHostItem]
    let pairedSshAliases: Set<String>
    let highlightedSettingId: String?
    let onPairWithUri: () -> Void
    let onSubmitCustomSshPair: () -> Void
    let onPairSshConfigAlias: (String, UInt16?) -> Void
    let onPairLocalMachine: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared
    @State private var pendingRemovePeer: (hostId: String, peer: ConnectedHostSummary)? = nil

    var body: some View {
        let _ = l10n.revision

        Section(OrbitL10n.tr("Add Host")) {
            Picker(OrbitL10n.tr("Connection Method"), selection: $addHostTab) {
                Text(OrbitL10n.tr("Pairing URI")).tag(OrbitAddHostTab.pairingUri)
                Text(OrbitL10n.tr("SSH Auto-Deploy")).tag(OrbitAddHostTab.sshDeploy)
                Text(OrbitL10n.tr("Local Daemon")).tag(OrbitAddHostTab.localDaemon)
            }
            .pickerStyle(.segmented)

            switch addHostTab {
            case .pairingUri:
                VStack(alignment: .leading, spacing: 8) {
                    Text(OrbitL10n.tr("Paste an `orbit://pair/…` URI from `orbit pair` or another paired device."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                    HStack(spacing: 8) {
                        SecureField("orbit://pair/…", text: $pairingUriInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                        Button(action: onPairWithUri) {
                            if isPairingUri {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(OrbitL10n.tr("Pair Host"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isPairingUri || pairingUriInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

            case .sshDeploy:
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField(OrbitL10n.tr("SSH alias or user@host"), text: $customSshAlias)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .onChange(of: customSshAlias) { _, _ in
                                sshValidationError = nil
                            }
                        TextField(OrbitL10n.tr("Port (opt)"), text: $customSshPortText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 86)
                            .onChange(of: customSshPortText) { _, _ in
                                sshValidationError = nil
                            }
                        Button(action: onSubmitCustomSshPair) {
                            let trimmedAlias = customSshAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                            if pairingSshAlias == trimmedAlias, pairingSshAlias != nil {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(OrbitL10n.tr("Deploy & Pair"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(pairingSshAlias != nil || customSshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let sshValidationError {
                        OrbitSettingsFeedbackBanner(message: sshValidationError, tone: .danger) {
                            self.sshValidationError = nil
                        }
                    }

                    if !sshHosts.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                            TextField(OrbitL10n.tr("Filter ~/.ssh/config aliases…"), text: $sshSearchQuery)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                        ForEach(filteredSshHosts, id: \.alias) { ssh in
                            let alreadyPaired = pairedSshAliases.contains(ssh.alias.lowercased())
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(ssh.alias).fontWeight(.medium)
                                        if alreadyPaired {
                                            OrbitSettingsStatusBadge(text: OrbitL10n.tr("Paired"), tone: .success)
                                        }
                                    }
                                    Text(ssh.displayTarget)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                Spacer()
                                Button {
                                    onPairSshConfigAlias(ssh.alias, ssh.port)
                                } label: {
                                    if pairingSshAlias == ssh.alias {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Text(alreadyPaired ? OrbitL10n.tr("Re-pair") : OrbitL10n.tr("Pair"))
                                    }
                                }
                                .controlSize(.small)
                                .disabled(pairingSshAlias != nil)
                            }
                        }
                    } else {
                        Text(OrbitL10n.tr("No aliases found in ~/.ssh/config. Enter any SSH host above to auto-deploy `orbit daemon`."))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }
                }

            case .localDaemon:
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Pair This Mac's Local Daemon"))
                            .fontWeight(.medium)
                        Text(OrbitL10n.tr("Automatically starts the bundled `orbit daemon` on 127.0.0.1:6868 and pairs this Mac."))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }
                    Spacer()
                    Button(action: onPairLocalMachine) {
                        if isPairingLocal {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(OrbitL10n.tr("Pair Local Host"), systemImage: "laptopcomputer")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isPairingLocal || !hasDesktopBridge)
                }
            }
        }
        .orbitSettingsScrollAnchor("settings.fleetConnectHost", highlightedId: highlightedSettingId)
    }
}

// MARK: - Connected Host Mesh CRUD Section

struct OrbitConnectedHostMeshSection: View {
    let effectiveHost: FfiHostCard?
    let scopedMeshPeers: [ConnectedHostSummary]
    let isLoadingMesh: Bool
    let isSyncingMesh: Bool
    let isAddingMeshPeer: Bool
    @Binding var meshError: String?
    @Binding var newPeerLabel: String
    @Binding var newPeerUri: String
    @Binding var newPeerSshAlias: String
    @Binding var editingPeerId: String?
    @Binding var editingPeerLabel: String
    let highlightedSettingId: String?
    let onSetMeshParticipate: (String, Bool) -> Void
    let onSyncMeshPeers: (String) -> Void
    let onAddMeshPeer: (String) -> Void
    let onUpdateMeshPeer: (String, ConnectedHostSummary, String?, Bool?) -> Void
    let onRemoveMeshPeer: (String, String) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared
    @State private var pendingRemovePeer: (hostId: String, peer: ConnectedHostSummary)? = nil

    var body: some View {
        let _ = l10n.revision

        Section(OrbitL10n.tr("Connected Host Mesh")) {
            if let meshError {
                OrbitSettingsFeedbackBanner(message: meshError, tone: .danger) {
                    self.meshError = nil
                }
            }

            if let host = effectiveHost {
                Toggle(
                    OrbitL10n.fmt("Participate in Fleet Mesh (%@)", host.displayName),
                    isOn: Binding(
                        get: { host.meshParticipate },
                        set: { enabled in onSetMeshParticipate(host.hostId, enabled) }
                    )
                )

                HStack(spacing: 8) {
                    Text(OrbitL10n.fmt("%d registered peer(s) on %@", scopedMeshPeers.count, host.displayName))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Button {
                        onSyncMeshPeers(host.hostId)
                    } label: {
                        if isSyncingMesh {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label(OrbitL10n.tr("Sync Fleet Peers"), systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .controlSize(.small)
                    .disabled(isSyncingMesh || !OrbitSettingsHostBadge.isOnline(host))
                }

                if isLoadingMesh && scopedMeshPeers.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Loading mesh peers…")).font(.caption).foregroundStyle(palette.fgMuted)
                    }
                } else {
                    ForEach(scopedMeshPeers, id: \.registrationId) { peer in
                        meshPeerRow(peer, hostId: host.hostId)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(OrbitL10n.tr("Add Connected Mesh Peer"))
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(palette.fgSecondary)
                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("Label (opt)"), text: $newPeerLabel)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                        SecureField("orbit://pair/…", text: $newPeerUri)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                        TextField(OrbitL10n.tr("SSH alias"), text: $newPeerSshAlias)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                        Button {
                            onAddMeshPeer(host.hostId)
                        } label: {
                            if isAddingMeshPeer {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(OrbitL10n.tr("Add Peer"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(isAddingMeshPeer || newPeerUri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.top, 4)
            } else {
                Text(OrbitL10n.tr("Pair at least one host to configure Connected Host Mesh peers."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .orbitSettingsScrollAnchor("settings.agentMesh", highlightedId: highlightedSettingId)
        .confirmationDialog(
            OrbitL10n.tr("Remove Connected Mesh Peer?"),
            isPresented: Binding(
                get: { pendingRemovePeer != nil },
                set: { if !$0 { pendingRemovePeer = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = pendingRemovePeer {
                Button(OrbitL10n.tr("Remove Peer"), role: .destructive) {
                    pendingRemovePeer = nil
                    onRemoveMeshPeer(target.hostId, target.peer.registrationId)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingRemovePeer = nil
            }
        } message: {
            if let target = pendingRemovePeer {
                let peerName = target.peer.label.isEmpty
                    ? (target.peer.hostname ?? target.peer.registrationId)
                    : target.peer.label
                Text(
                    OrbitL10n.fmt(
                        "Remove \"%@\" from this host's Connected Host Mesh? You can re-add it later with its pairing URI.",
                        peerName
                    )
                )
            }
        }
    }

    private func meshPeerRow(_ peer: ConnectedHostSummary, hostId: String) -> some View {
        let isEditing = editingPeerId == peer.registrationId
        return HStack(spacing: 8) {
            Circle()
                .fill(meshPeerStatusColor(peer.status))
                .frame(width: 7, height: 7)

            if isEditing {
                TextField(peer.label, text: $editingPeerLabel)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                Button(OrbitL10n.tr("Save")) {
                    onUpdateMeshPeer(hostId, peer, editingPeerLabel, nil)
                    editingPeerId = nil
                }
                .controlSize(.small)
                Button(OrbitL10n.tr("Cancel")) {
                    editingPeerId = nil
                }
                .controlSize(.small)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(peer.label.isEmpty ? (peer.hostname ?? peer.registrationId) : peer.label)
                            .fontWeight(.medium)
                        OrbitSettingsStatusBadge(
                            text: meshPeerStatusLabel(peer.status),
                            tone: meshPeerStatusTone(peer.status)
                        )
                        if let ver = peer.daemonVersion, !ver.isEmpty {
                            Text("v\(ver)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    if let err = peer.lastError, !err.isEmpty {
                        Text(err).font(.caption2).foregroundStyle(palette.danger).lineLimit(1)
                    } else if !peer.availableProviders.isEmpty {
                        Text(peer.availableProviders.map { String(describing: $0) }.joined(separator: ", "))
                            .font(.caption2)
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                }
            }

            Spacer()

            Toggle(
                "",
                isOn: Binding(
                    get: { peer.enabled },
                    set: { enabled in onUpdateMeshPeer(hostId, peer, nil, enabled) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)

            if !isEditing {
                Button {
                    editingPeerId = peer.registrationId
                    editingPeerLabel = peer.label
                } label: {
                    Image(systemName: "pencil")
                }
                .controlSize(.small)
            }

            Button(role: .destructive) {
                pendingRemovePeer = (hostId, peer)
            } label: {
                Image(systemName: "trash")
            }
            .controlSize(.small)
        }
    }

    private func meshPeerStatusColor(_ status: ConnectedHostStatus) -> Color {
        switch status {
        case .online: return palette.direct
        case .connecting: return palette.warning
        case .error: return palette.danger
        case .disabled: return palette.fgFaint
        }
    }

    private func meshPeerStatusTone(_ status: ConnectedHostStatus) -> OrbitSettingsBadgeTone {
        switch status {
        case .online: return .success
        case .connecting: return .warning
        case .error: return .danger
        case .disabled: return .neutral
        }
    }

    private func meshPeerStatusLabel(_ status: ConnectedHostStatus) -> String {
        switch status {
        case .online: return OrbitL10n.tr("Online")
        case .connecting: return OrbitL10n.tr("Connecting")
        case .error: return OrbitL10n.tr("Error")
        case .disabled: return OrbitL10n.tr("Disabled")
        }
    }
}

// MARK: - Archived Conversations Entrypoint Section

struct OrbitArchivedThreadsSection: View {
    let archivedCount: Int
    let highlightedSettingId: String?
    let onOpenArchived: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared
    @State private var pendingRemovePeer: (hostId: String, peer: ConnectedHostSummary)? = nil

    var body: some View {
        let _ = l10n.revision

        Section(OrbitL10n.tr("Archived Conversations")) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Archived Threads Manager"))
                        .fontWeight(.medium)
                    Text(
                        OrbitL10n.fmt(
                            "%d archived conversation(s) across paired hosts",
                            archivedCount
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button(OrbitL10n.tr("Open Archived Conversations…"), action: onOpenArchived)
                    .controlSize(.small)
            }
        }
        .orbitSettingsScrollAnchor("dataOps.archive", highlightedId: highlightedSettingId)
    }
}
