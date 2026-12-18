import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Fleet & Hosts Settings (Upgrade Preflight, 3-Tab Add Host, Host Cards, Pairing QR, Mesh CRUD, Diagnostics)

struct OrbitMacSettingsHostsView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    let onOpenArchived: () -> Void
    let onJumpToSection: (OrbitMacSettingsSection) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    private enum AddHostTab: String, CaseIterable, Identifiable {
        case pairingUri
        case sshDeploy
        case localDaemon
        var id: String { rawValue }
    }

    @State private var addHostTab: AddHostTab = .pairingUri
    @State private var pairingUriInput: String = ""
    @State private var customSshAlias: String = ""
    @State private var customSshPortText: String = ""
    @State private var sshSearchQuery: String = ""
    @State private var isPairingUri: Bool = false
    @State private var isPairingLocal: Bool = false
    @State private var pairingSshAlias: String? = nil

    // Host card actions
    @State private var renamingHostId: String? = nil
    @State private var renameDraft: String = ""
    @State private var pairingQrHostId: String? = nil
    @State private var pendingRemoveHost: FfiHostCard? = nil
    @State private var upgradingSingleHostId: String? = nil
    @State private var exportingDiagHostId: String? = nil
    @State private var hostsError: String? = nil

    // Connected Host Mesh state
    @State private var meshPeersByHost: [String: [ConnectedHostSummary]] = [:]
    @State private var isLoadingMesh: Bool = false
    @State private var isSyncingMesh: Bool = false
    @State private var meshError: String? = nil
    @State private var newPeerLabel: String = ""
    @State private var newPeerUri: String = ""
    @State private var newPeerSshAlias: String = ""
    @State private var isAddingMeshPeer: Bool = false
    @State private var editingPeerId: String? = nil
    @State private var editingPeerLabel: String = ""

    private var effectiveHostId: String? {
        hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
    }

    private var effectiveHost: FfiHostCard? {
        guard let id = effectiveHostId else { return nil }
        return store.fleet.hosts.first(where: { $0.hostId == id })
    }

    private var scopedMeshPeers: [ConnectedHostSummary] {
        guard let id = effectiveHostId else { return [] }
        return meshPeersByHost[id] ?? []
    }

    private var pairedSshAliases: Set<String> {
        Set(store.fleet.hosts.compactMap { $0.sshAlias?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    }

    private var filteredSshHosts: [FfiSshHostItem] {
        let q = sshSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.sshHosts }
        return store.sshHosts.filter {
            $0.alias.lowercased().contains(q)
                || $0.hostName.lowercased().contains(q)
                || $0.displayTarget.lowercased().contains(q)
        }
    }

    var body: some View {
        let _ = l10n.revision

        Form {
            fleetUpgradeAndSidecarSection
            addHostSection
            pairedFleetHostsSection
            connectedHostMeshSection
            archivedThreadsSection
        }
        .formStyle(.grouped)
        .task(id: "\(effectiveHostId ?? "")::\(store.fleet.hostsVersion)") {
            await loadMeshSnapshot()
        }
        .sheet(
            item: Binding(
                get: { pairingQrHostId.map { OrbitHostIdSheetBox(id: $0) } },
                set: { pairingQrHostId = $0?.id }
            )
        ) { box in
            OrbitMacPairingQrSheet(
                store: store,
                hostId: box.id,
                onDismiss: { pairingQrHostId = nil }
            )
        }
        .confirmationDialog(
            OrbitL10n.fmt("Remove host \"%@\"?", pendingRemoveHost?.displayName ?? ""),
            isPresented: Binding(
                get: { pendingRemoveHost != nil },
                set: { if !$0 { pendingRemoveHost = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Remove Host"), role: .destructive) {
                if let target = pendingRemoveHost {
                    pendingRemoveHost = nil
                    Task { @MainActor in await removeHost(target) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingRemoveHost = nil
            }
        } message: {
            Text(OrbitL10n.tr("This removes the paired host credentials from this Mac. Running agents on the remote daemon are not terminated."))
        }
    }

    // MARK: Fleet Upgrade Preflight & Local Daemon Sidecar

    private var fleetUpgradeAndSidecarSection: some View {
        Section(OrbitL10n.tr("Fleet Upgrades & Local Daemon")) {
            if let hostsError {
                OrbitSettingsFeedbackBanner(message: hostsError, tone: .danger) {
                    self.hostsError = nil
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(OrbitL10n.tr("Remote-First Fleet Upgrade"))
                            .fontWeight(.medium)
                        OrbitSettingsStatusBadge(
                            text: updaterStatusBadgeText,
                            tone: updaterStatusBadgeTone
                        )
                    }
                    Text(OrbitL10n.tr("Upgrades all online remote daemons (wire + automatic SSH fallback) before updating this Mac."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button {
                    Task { @MainActor in await store.runRemoteFirstFleetUpgradePreflight() }
                } label: {
                    Label(OrbitL10n.tr("Upgrade Fleet"), systemImage: "arrow.up.circle")
                }
                .controlSize(.small)
                .disabled(!store.updater.canCheckForUpdates || store.fleet.hosts.isEmpty)
            }

            LabeledContent(OrbitL10n.tr("Local Sidecar Sync"), value: store.localDaemonSyncResult?.status ?? OrbitL10n.tr("Pending"))
            LabeledContent(OrbitL10n.tr("Local Daemon Version"), value: store.localDaemonSyncResult?.daemonVersion ?? "—")
            HStack {
                LabeledContent(OrbitL10n.tr("Binary Source"), value: store.localDaemonSyncResult?.source ?? "—")
                Button(OrbitL10n.tr("Restart Local Daemon")) {
                    Task { @MainActor in await store.restartLocalDaemon() }
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: 3-Tab Add Host Form

    private var addHostSection: some View {
        Section(OrbitL10n.tr("Add Host")) {
            Picker(OrbitL10n.tr("Connection Method"), selection: $addHostTab) {
                Text(OrbitL10n.tr("Pairing URI")).tag(AddHostTab.pairingUri)
                Text(OrbitL10n.tr("SSH Auto-Deploy")).tag(AddHostTab.sshDeploy)
                Text(OrbitL10n.tr("Local Daemon")).tag(AddHostTab.localDaemon)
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
                        Button {
                            Task { @MainActor in await pairWithUri() }
                        } label: {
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
                        TextField(OrbitL10n.tr("Port (opt)"), text: $customSshPortText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 82)
                        Button {
                            let alias = customSshAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                            let port = UInt16(customSshPortText.trimmingCharacters(in: .whitespacesAndNewlines))
                            Task { @MainActor in await pairViaSsh(alias: alias, port: port) }
                        } label: {
                            if pairingSshAlias == customSshAlias.trimmingCharacters(in: .whitespacesAndNewlines),
                               pairingSshAlias != nil {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(OrbitL10n.tr("Deploy & Pair"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(pairingSshAlias != nil || customSshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !store.sshHosts.isEmpty {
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
                                    Task { @MainActor in await pairViaSsh(alias: ssh.alias, port: ssh.port) }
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
                    Button {
                        Task { @MainActor in await pairLocalMachine() }
                    } label: {
                        if isPairingLocal {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(OrbitL10n.tr("Pair Local Host"), systemImage: "laptopcomputer")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isPairingLocal || store.session?.desktop == nil)
                }
            }
        }
    }

    // MARK: Paired Fleet Host Cards

    private var pairedFleetHostsSection: some View {
        Section(OrbitL10n.fmt("Paired Fleet Hosts (%d)", store.fleet.hosts.count)) {
            if store.fleet.hosts.isEmpty {
                Text(OrbitL10n.tr("No paired hosts yet. Use Add Host above or sign in to Cloud Sync."))
                    .foregroundStyle(palette.fgMuted)
            } else {
                ForEach(store.fleet.hosts, id: \.hostId) { host in
                    hostCardRow(host)
                }
            }
        }
    }

    private func hostCardRow(_ host: FfiHostCard) -> some View {
        let isRenaming = renamingHostId == host.hostId
        let isUpgrading = upgradingSingleHostId == host.hostId || store.updater.upgradingHostIds.contains(host.hostId)
        let isExportingDiag = exportingDiagHostId == host.hostId
        let isOnline = OrbitSettingsHostBadge.isOnline(host)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                OrbitSettingsHostStatusDot(state: host.connectionState, size: 8)

                if isRenaming {
                    TextField(host.hostname, text: $renameDraft)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                        .onSubmit {
                            Task { @MainActor in await commitRename(host: host) }
                        }
                    Button(OrbitL10n.tr("Save")) {
                        Task { @MainActor in await commitRename(host: host) }
                    }
                    .controlSize(.small)
                    Button(OrbitL10n.tr("Cancel")) {
                        renamingHostId = nil
                    }
                    .controlSize(.small)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(host.displayName).fontWeight(.semibold)
                            OrbitSettingsStatusBadge(
                                text: OrbitSettingsHostBadge.transportLabel(for: host),
                                tone: OrbitSettingsHostBadge.transportTone(for: host)
                            )
                            if let ver = host.daemonVersion, !ver.isEmpty {
                                Text("v\(ver)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            if let ping = host.lastPingMs {
                                Text("\(ping) ms")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                        }
                        Text("\(host.hostname) · \(host.agentCount) \(OrbitL10n.tr("sessions")) · \(host.workspaceCount) \(OrbitL10n.tr("workspaces"))")
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }
                }

                Spacer()

                if !isRenaming {
                    Button {
                        renamingHostId = host.hostId
                        renameDraft = host.customName ?? host.displayName
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .controlSize(.small)
                    .help(OrbitL10n.tr("Rename host"))
                }
            }

            if let lastErr = host.lastError, !lastErr.isEmpty, !isOnline {
                Text(lastErr)
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                Picker(
                    OrbitL10n.tr("Route"),
                    selection: Binding(
                        get: { host.routeMode },
                        set: { mode in
                            Task { @MainActor in await updateHostRouteMode(host: host, mode: mode) }
                        }
                    )
                ) {
                    Text(OrbitL10n.tr("Auto")).tag(FfiHostRouteMode.auto)
                    Text(OrbitL10n.tr("Direct")).tag(FfiHostRouteMode.directOnly)
                    Text(OrbitL10n.tr("Relay")).tag(FfiHostRouteMode.relayOnly)
                    if host.sshAlias != nil {
                        Text(OrbitL10n.tr("SSH Tunnel")).tag(FfiHostRouteMode.sshTunnel)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 112)

                Button {
                    pairingQrHostId = host.hostId
                } label: {
                    Label(OrbitL10n.tr("Pairing QR"), systemImage: "qrcode")
                }
                .controlSize(.small)

                Button {
                    store.reconnectHost(hostId: host.hostId)
                    store.showToast(OrbitL10n.fmt("Reconnecting %@…", host.displayName), style: .info)
                } label: {
                    Label(OrbitL10n.tr("Reconnect"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)

                Button {
                    Task { @MainActor in await upgradeSingleHost(host) }
                } label: {
                    if isUpgrading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label(
                            host.isLocal ? OrbitL10n.tr("Restart") : OrbitL10n.tr("Upgrade"),
                            systemImage: "arrow.up.circle"
                        )
                    }
                }
                .controlSize(.small)
                .disabled(isUpgrading)

                Button {
                    Task { @MainActor in await exportDiagnosticBundle(for: host) }
                } label: {
                    if isExportingDiag {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label(OrbitL10n.tr("Diagnostics"), systemImage: "doc.zipper")
                    }
                }
                .controlSize(.small)
                .disabled(!isOnline || isExportingDiag)

                Spacer()

                Button {
                    store.ui.settingsHostId = host.hostId
                    onJumpToSection(.relay)
                } label: {
                    Image(systemName: "network")
                }
                .controlSize(.small)
                .help(OrbitL10n.tr("Configure Relay & Noise E2EE"))

                Button(role: .destructive) {
                    pendingRemoveHost = host
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .help(OrbitL10n.tr("Remove Host"))
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: Connected Host Mesh CRUD

    private var connectedHostMeshSection: some View {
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
                        set: { enabled in
                            Task { @MainActor in await setMeshParticipate(hostId: host.hostId, enabled: enabled) }
                        }
                    )
                )

                HStack(spacing: 8) {
                    Text(OrbitL10n.fmt("%d registered peer(s) on %@", scopedMeshPeers.count, host.displayName))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Button {
                        Task { @MainActor in await syncMeshPeers(targetHostId: host.hostId) }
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
                            .font(.system(size: 11.5, design: .monospaced))
                        TextField(OrbitL10n.tr("SSH alias"), text: $newPeerSshAlias)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                        Button {
                            Task { @MainActor in await addMeshPeer(toHostId: host.hostId) }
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
                    Task { @MainActor in
                        await updateMeshPeer(hostId: hostId, peer: peer, label: editingPeerLabel, enabled: nil)
                        editingPeerId = nil
                    }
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
                    set: { enabled in
                        Task { @MainActor in
                            await updateMeshPeer(hostId: hostId, peer: peer, label: nil, enabled: enabled)
                        }
                    }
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
                Task { @MainActor in await removeMeshPeer(hostId: hostId, registrationId: peer.registrationId) }
            } label: {
                Image(systemName: "trash")
            }
            .controlSize(.small)
        }
    }

    // MARK: Archived Conversations Entrypoint

    private var archivedThreadsSection: some View {
        Section(OrbitL10n.tr("Archived Conversations")) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Archived Threads Manager"))
                        .fontWeight(.medium)
                    Text(
                        OrbitL10n.fmt(
                            "%d archived conversation(s) across paired hosts",
                            store.cachedTotalArchivedCount
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button(OrbitL10n.tr("Open Archived Conversations…")) {
                    onOpenArchived()
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: Async Actions

    private var updaterStatusBadgeText: String {
        switch store.updater.status {
        case .idle: return OrbitL10n.tr("Ready")
        case .checking: return OrbitL10n.tr("Checking…")
        case let .upgradingRemoteFleet(_, done, total): return "\(done)/\(total)"
        case let .pausedWithFailures(ids, _): return "\(ids.count) \(OrbitL10n.tr("Failed"))"
        case .readyToRelaunch: return OrbitL10n.tr("Update Ready")
        case .upToDate: return OrbitL10n.tr("Up to Date")
        case .unavailable: return OrbitL10n.tr("Dev Build")
        case .failed: return OrbitL10n.tr("Error")
        }
    }

    private var updaterStatusBadgeTone: OrbitSettingsBadgeTone {
        switch store.updater.status {
        case .upToDate, .readyToRelaunch: return .success
        case .checking, .upgradingRemoteFleet: return .info
        case .pausedWithFailures: return .warning
        case .failed: return .danger
        case .idle, .unavailable: return .neutral
        }
    }

    private func pairWithUri() async {
        guard let core = store.session?.core else { return }
        let uri = pairingUriInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else { return }
        isPairingUri = true
        hostsError = nil
        defer { isPairingUri = false }
        do {
            let card = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.pairHost(pairingUri: uri)
            }
            pairingUriInput = ""
            await store.refreshFleetAndActiveStage()
            store.showToast(OrbitL10n.fmt("Paired %@", card.displayName), style: .success)
        } catch {
            hostsError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func pairViaSsh(alias: String, port: UInt16?) async {
        guard !alias.isEmpty else { return }
        pairingSshAlias = alias
        hostsError = nil
        defer { pairingSshAlias = nil }
        await store.pairSshHost(alias: alias, remotePort: port)
        customSshAlias = ""
        customSshPortText = ""
    }

    private func pairLocalMachine() async {
        guard let desktop = store.session?.desktop else { return }
        isPairingLocal = true
        hostsError = nil
        defer { isPairingLocal = false }
        do {
            let card = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.pairLocalHost()
            }
            await store.refreshFleetAndActiveStage()
            store.showToast(OrbitL10n.fmt("Paired local host %@", card.displayName), style: .success)
        } catch {
            hostsError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func commitRename(host: FfiHostCard) async {
        guard let core = store.session?.core else { return }
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingHostId = nil
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateHostConfig(
                    hostId: host.hostId,
                    customName: trimmed.isEmpty ? nil : trimmed,
                    routeMode: nil,
                    sshAlias: nil,
                    remoteDaemonPort: nil,
                    customDirectEndpoint: nil,
                    relayUrl: nil,
                    reconnect: false
                )
            }
            await store.fleet.refreshOverview(core: core)
            store.showToast(OrbitL10n.tr("Renamed host"), style: .success)
        } catch {
            hostsError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func updateHostRouteMode(host: FfiHostCard, mode: FfiHostRouteMode) async {
        guard let core = store.session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateHostConfig(
                    hostId: host.hostId,
                    customName: nil,
                    routeMode: mode,
                    sshAlias: nil,
                    remoteDaemonPort: nil,
                    customDirectEndpoint: nil,
                    relayUrl: nil,
                    reconnect: true
                )
            }
            await store.fleet.refreshOverview(core: core)
            store.showToast(OrbitL10n.tr("Updated host route mode"), style: .success)
        } catch {
            hostsError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upgradeSingleHost(_ host: FfiHostCard) async {
        if host.isLocal {
            await store.restartLocalDaemon()
            return
        }
        guard let core = store.session?.core else { return }
        let targetHostId = host.hostId
        let targetVersion = store.updater.availableUpdateVersion
        let explicitPort: UInt16? = host.remoteDaemonPort > 0 ? host.remoteDaemonPort : nil
        upgradingSingleHostId = targetHostId
        hostsError = nil
        defer { upgradingSingleHostId = nil }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.upgradeHostDaemonOverWire(hostId: targetHostId, targetVersion: targetVersion)
            }
            await store.fleet.refreshOverview(core: core)
            store.showToast(OrbitL10n.fmt("Triggered daemon upgrade on %@", host.displayName), style: .success)
        } catch let wireError {
            if let alias = host.sshAlias?.trimmingCharacters(in: .whitespacesAndNewlines),
               !alias.isEmpty,
               let desktop = store.session?.desktop {
                do {
                    let sshRes = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.upgradeRemoteDaemonOverSsh(
                            alias: alias,
                            explicitPort: explicitPort
                        )
                    }
                    await store.fleet.refreshOverview(core: core)
                    store.showToast(sshRes.summary, style: .success)
                } catch {
                    let combined = OrbitMacFleetUpgradePlanner.formatWireAndSshFallbackError(
                        wireError: wireError.localizedDescription,
                        sshError: error.localizedDescription
                    )
                    hostsError = combined
                    store.showToast(combined, style: .error)
                }
            } else {
                hostsError = wireError.localizedDescription
                store.showToast(wireError.localizedDescription, style: .error)
            }
        }
    }

    private func exportDiagnosticBundle(for host: FfiHostCard) async {
        guard let desktop = store.session?.desktop else { return }
        let targetHostId = host.hostId
        exportingDiagHostId = targetHostId
        hostsError = nil
        defer { exportingDiagHostId = nil }
        do {
            let prettyData: Data = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                let rawJson = try desktop.exportDiagnosticBundleJson(hostId: targetHostId)
                if let raw = rawJson.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: raw),
                   let formatted = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                    return formatted
                }
                return Data(rawJson.utf8)
            }

            let panel = NSSavePanel()
            panel.title = OrbitL10n.tr("Export Diagnostic Bundle")
            panel.nameFieldStringValue = "orbit-diagnostics-\(targetHostId).json"
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                panel.directoryURL = downloads
            }
            let response = panel.runModal()
            guard response == .OK, let destURL = panel.url else { return }
            try await OrbitSettingsSecureExport.writePrivateFile(data: prettyData, to: destURL)
            store.showToast(
                OrbitL10n.fmt("Exported diagnostics to %@", destURL.lastPathComponent),
                style: .success,
                actionLabel: OrbitL10n.tr("Reveal in Finder"),
                actionKind: .revealInFinder(destURL.path),
                durationSeconds: 6.0
            )
        } catch {
            hostsError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func removeHost(_ host: FfiHostCard) async {
        guard let core = store.session?.core else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.removeHost(hostId: host.hostId)
            }
            if store.ui.settingsHostId == host.hostId {
                store.ui.settingsHostId = nil
            }
            await store.refreshFleetAndActiveStage()
            store.showToast(OrbitL10n.fmt("Removed host %@", host.displayName), style: .info)
        } catch {
            hostsError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func loadMeshSnapshot() async {
        guard let core = store.session?.core else { return }
        isLoadingMesh = true
        defer { isLoadingMesh = false }
        do {
            let snapshot = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.getFleetMeshSnapshot()
            }
            meshPeersByHost = snapshot
            meshError = nil
        } catch {
            meshError = error.localizedDescription
        }
    }

    private func setMeshParticipate(hostId: String, enabled: Bool) async {
        guard let core = store.session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setHostMeshParticipate(hostId: hostId, participate: enabled)
            }
            await store.fleet.refreshOverview(core: core)
        } catch {
            meshError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func syncMeshPeers(targetHostId: String) async {
        guard let desktop = store.session?.desktop else { return }
        isSyncingMesh = true
        meshError = nil
        defer { isSyncingMesh = false }
        let syncedCount = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            desktop.syncFleetConnectedHosts(targetHostId: targetHostId)
        }
        await loadMeshSnapshot()
        store.showToast(OrbitL10n.fmt("Synced %d mesh peer(s)", Int(syncedCount)), style: .success)
    }

    private func addMeshPeer(toHostId hostId: String) async {
        guard let desktop = store.session?.desktop else { return }
        let uri = newPeerUri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else { return }
        let label = newPeerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = newPeerSshAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        isAddingMeshPeer = true
        meshError = nil
        defer { isAddingMeshPeer = false }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.addConnectedHost(
                    hostId: hostId,
                    label: label.isEmpty ? nil : label,
                    pairingUri: uri,
                    sshAlias: alias.isEmpty ? nil : alias,
                    remoteDaemonPort: nil
                )
            }
            newPeerLabel = ""
            newPeerUri = ""
            newPeerSshAlias = ""
            await loadMeshSnapshot()
            store.showToast(OrbitL10n.tr("Added connected mesh peer"), style: .success)
        } catch {
            meshError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func updateMeshPeer(
        hostId: String,
        peer: ConnectedHostSummary,
        label: String?,
        enabled: Bool?
    ) async {
        guard let core = store.session?.core else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateMeshPeer(
                    hostId: hostId,
                    registrationId: peer.registrationId,
                    label: label?.trimmingCharacters(in: .whitespacesAndNewlines),
                    enabled: enabled
                )
            }
            await loadMeshSnapshot()
        } catch {
            meshError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func removeMeshPeer(hostId: String, registrationId: String) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.removeConnectedHost(hostId: hostId, registrationId: registrationId)
            }
            await loadMeshSnapshot()
            store.showToast(OrbitL10n.tr("Removed mesh peer"), style: .info)
        } catch {
            meshError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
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

private struct OrbitHostIdSheetBox: Identifiable {
    let id: String
}

// MARK: - 2. Zero-Knowledge Noise E2EE Relay Settings (Per-Host + Fleet + SSH/Cloudflare Deploy + Live Test)

struct OrbitMacSettingsRelayView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var relayUrlInput: String = ""
    @State private var fleetTokenInput: String = ""
    @State private var existingRelayFleetToken: String? = nil
    @State private var clearExistingFleetToken: Bool = false
    @State private var isSavingRelay: Bool = false
    @State private var isTestingConnection: Bool = false
    @State private var testStatusMessage: String? = nil
    @State private var testStatusTone: OrbitSettingsBadgeTone = .info
    @State private var relayError: String? = nil

    // Provisioning (SSH & Cloudflare Tunnel)
    @State private var cfPublicHostname: String = ""
    @State private var cfTunnelToken: String = ""
    @State private var deployingSshAlias: String? = nil
    @State private var showConfirmClearRelay: Bool = false
    @State private var showConfirmApplyFleet: Bool = false

    private var effectiveHostId: String? {
        hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
    }

    private var effectiveHost: FfiHostCard? {
        guard let id = effectiveHostId else { return nil }
        return store.fleet.hosts.first(where: { $0.hostId == id })
    }

    private var allFleetPubkeys: [String] {
        var seen = Set<String>()
        return store.fleet.hosts
            .map(\.daemonPubkeyB64)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    var body: some View {
        let _ = l10n.revision

        Form {
            if let relayError {
                Section {
                    OrbitSettingsFeedbackBanner(message: relayError, tone: .danger) {
                        self.relayError = nil
                    }
                }
            }

            if let host = effectiveHost {
                Section(OrbitL10n.tr("Noise_NKpsk0 E2EE Host Identity")) {
                    HStack {
                        LabeledContent(OrbitL10n.tr("Host"), value: host.displayName)
                        OrbitSettingsStatusBadge(
                            text: OrbitSettingsHostBadge.transportLabel(for: host),
                            tone: OrbitSettingsHostBadge.transportTone(for: host)
                        )
                    }

                    HStack {
                        LabeledContent(OrbitL10n.tr("Host ID")) {
                            Text(host.hostId)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .textSelection(.enabled)
                        }
                        Button {
                            OrbitSettingsPasteboard.copy(host.hostId)
                            store.showToast(OrbitL10n.tr("Copied Host ID"), style: .success)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .controlSize(.small)
                    }

                    HStack {
                        LabeledContent(OrbitL10n.tr("Noise Public Key")) {
                            Text(host.daemonPubkeyB64)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Button {
                            OrbitSettingsPasteboard.copy(host.daemonPubkeyB64)
                            store.showToast(OrbitL10n.tr("Copied Noise E2EE public key"), style: .success)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .controlSize(.small)
                    }

                    LabeledContent(
                        OrbitL10n.tr("Direct Endpoints"),
                        value: host.directEndpoints.isEmpty ? "—" : host.directEndpoints.joined(separator: ", ")
                    )
                }

                Section(OrbitL10n.tr("Per-Host & Fleet Relay Endpoint")) {
                    if let activeRelay = host.relayUrl, !activeRelay.isEmpty {
                        LabeledContent(OrbitL10n.tr("Active Relay")) {
                            Text(OrbitSettingsPasteboard.redactRelayURL(activeRelay))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                        }
                    }

                    TextField("wss://relay.example.com", text: $relayUrlInput)
                        .font(.system(size: 12, design: .monospaced))

                    HStack(spacing: 8) {
                        SecureField(
                            existingRelayFleetToken != nil && !clearExistingFleetToken
                                ? OrbitL10n.tr("Fleet Token saved — enter a new token to rotate")
                                : OrbitL10n.tr("Optional Fleet Token (appended as ?ft=…)"),
                            text: $fleetTokenInput
                        )
                        .font(.system(size: 12, design: .monospaced))
                        .onChange(of: fleetTokenInput) { _, next in
                            if !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                clearExistingFleetToken = false
                            }
                        }

                        if existingRelayFleetToken != nil,
                           fleetTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            if clearExistingFleetToken {
                                OrbitSettingsStatusBadge(text: OrbitL10n.tr("Will Clear"), tone: .warning)
                                Button(OrbitL10n.tr("Keep")) {
                                    clearExistingFleetToken = false
                                }
                                .controlSize(.small)
                            } else {
                                OrbitSettingsStatusBadge(text: OrbitL10n.tr("Saved"), tone: .success)
                                Button(OrbitL10n.tr("Clear Token")) {
                                    clearExistingFleetToken = true
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Button {
                            Task { @MainActor in await saveHostRelay(hostId: host.hostId) }
                        } label: {
                            if isSavingRelay {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(OrbitL10n.tr("Save to Host"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isSavingRelay || relayUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if store.fleet.hosts.count > 1 {
                            Button(OrbitL10n.tr("Apply to Fleet")) {
                                showConfirmApplyFleet = true
                            }
                            .controlSize(.small)
                            .disabled(isSavingRelay || relayUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if host.relayUrl != nil {
                            Button(OrbitL10n.tr("Clear Relay"), role: .destructive) {
                                showConfirmClearRelay = true
                            }
                            .controlSize(.small)
                            .disabled(isSavingRelay)
                        }

                        Spacer()

                        Button {
                            Task { @MainActor in await testHostConnection(host: host) }
                        } label: {
                            if isTestingConnection {
                                ProgressView().controlSize(.mini)
                            } else {
                                Label(OrbitL10n.tr("Test Connection"), systemImage: "bolt.horizontal")
                            }
                        }
                        .controlSize(.small)
                        .disabled(isTestingConnection)
                    }

                    if let testStatusMessage {
                        OrbitSettingsFeedbackBanner(message: testStatusMessage, tone: testStatusTone) {
                            self.testStatusMessage = nil
                        }
                    }
                }
            } else {
                Section(OrbitL10n.tr("Relay Configuration")) {
                    Text(OrbitL10n.tr("Pair at least one host to configure Zero-Knowledge Noise E2EE Relay."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
            }

            Section(OrbitL10n.tr("Self-Hosted Relay Deployment (SSH & Cloudflare Tunnel)")) {
                Text(OrbitL10n.tr("Orbit Relay forwards Noise_NKpsk0 ciphertext without ever decrypting payloads. Deploy directly over SSH or expose via Cloudflare Tunnel:"))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)

                HStack(spacing: 8) {
                    TextField(OrbitL10n.tr("Cloudflare Hostname (optional)"), text: $cfPublicHostname)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                    SecureField(OrbitL10n.tr("Cloudflare Tunnel Token (optional)"), text: $cfTunnelToken)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }

                if store.sshHosts.isEmpty {
                    let pubkeySnippet = effectiveHost?.daemonPubkeyB64 ?? "<DAEMON_PUBKEY_B64>"
                    let cmd = "orbit relay --listen 0.0.0.0:7878 --allow-pubkey \(pubkeySnippet)"
                    HStack {
                        Text(cmd)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                        Spacer()
                        Button {
                            OrbitSettingsPasteboard.copy(cmd)
                            store.showToast(OrbitL10n.tr("Copied self-hosted relay command"), style: .success)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .controlSize(.small)
                    }
                } else {
                    ForEach(store.sshHosts.prefix(12), id: \.alias) { ssh in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ssh.alias).fontWeight(.medium)
                                Text(ssh.displayTarget)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            Spacer()
                            Button {
                                Task { @MainActor in await deployCloudflareRelay(ssh: ssh) }
                            } label: {
                                if deployingSshAlias == "cf:\(ssh.alias)" {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Label(OrbitL10n.tr("Cloudflare"), systemImage: "cloud")
                                }
                            }
                            .controlSize(.small)
                            .disabled(deployingSshAlias != nil)

                            Button {
                                Task { @MainActor in await deploySshRelay(ssh: ssh) }
                            } label: {
                                if deployingSshAlias == "ssh:\(ssh.alias)" {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Label(OrbitL10n.tr("Deploy SSH"), systemImage: "antenna.radiowaves.left.and.right")
                                }
                            }
                            .controlSize(.small)
                            .disabled(deployingSshAlias != nil)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            syncRelayInputsFromHost()
        }
        .onChange(of: effectiveHostId) { _, _ in
            syncRelayInputsFromHost()
            testStatusMessage = nil
        }
        .confirmationDialog(
            OrbitL10n.tr("Clear custom relay URL for this host?"),
            isPresented: $showConfirmClearRelay,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Clear Relay"), role: .destructive) {
                if let hostId = effectiveHostId {
                    Task { @MainActor in await clearHostRelay(hostId: hostId) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            OrbitL10n.fmt("Apply this relay URL to all %d paired hosts?", store.fleet.hosts.count),
            isPresented: $showConfirmApplyFleet,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Apply to All Hosts"), role: .destructive) {
                Task { @MainActor in await applyRelayToFleet() }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        }
    }

    private static func splitRelayURLAndFleetToken(_ raw: String) -> (cleanUrl: String, fleetToken: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", nil) }

        if var components = URLComponents(string: trimmed) {
            var extractedToken: String? = nil
            var remainingItems: [URLQueryItem] = []
            if let items = components.queryItems {
                for item in items {
                    if item.name.caseInsensitiveCompare("ft") == .orderedSame {
                        if let value = item.value, !value.isEmpty {
                            extractedToken = value
                        }
                    } else {
                        remainingItems.append(item)
                    }
                }
            }
            components.queryItems = remainingItems.isEmpty ? nil : remainingItems
            return (components.string ?? trimmed, extractedToken)
        }

        // Fallback if malformed URL: strip any plaintext `ft=` parameter before displaying in TextField.
        var stripped = trimmed
        if let regex = try? NSRegularExpression(pattern: #"([?&])ft=[^&#]*(&?)"#, options: [.caseInsensitive]) {
            let nsRange = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
            stripped = regex.stringByReplacingMatches(in: stripped, options: [], range: nsRange, withTemplate: "$1")
            if stripped.hasSuffix("?") || stripped.hasSuffix("&") {
                stripped.removeLast()
            }
        }
        return (stripped, nil)
    }

    private static func composeRelayURL(baseUrl: String, fleetToken: String?) -> String {
        let trimmedBase = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty else { return "" }

        let trimmedToken = fleetToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveToken = (trimmedToken?.isEmpty == false) ? trimmedToken : nil

        if var components = URLComponents(string: trimmedBase) {
            var preservedEncoded = (components.percentEncodedQueryItems ?? []).filter {
                $0.name.caseInsensitiveCompare("ft") != .orderedSame
            }
            if let token = effectiveToken {
                var allowed = CharacterSet.urlQueryAllowed
                allowed.remove(charactersIn: "&=+#")
                let encodedToken = token.addingPercentEncoding(withAllowedCharacters: allowed) ?? token
                preservedEncoded.append(URLQueryItem(name: "ft", value: encodedToken))
            }
            components.percentEncodedQueryItems = preservedEncoded.isEmpty ? nil : preservedEncoded
            return components.string ?? trimmedBase
        }

        guard let token = effectiveToken else { return trimmedBase }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        let encodedToken = token.addingPercentEncoding(withAllowedCharacters: allowed) ?? token
        let sep = trimmedBase.contains("?") ? "&" : "?"
        return "\(trimmedBase)\(sep)ft=\(encodedToken)"
    }

    private func applyRelayUrlToInputs(_ rawUrl: String?) {
        let parsed = Self.splitRelayURLAndFleetToken(rawUrl ?? "")
        relayUrlInput = parsed.cleanUrl
        existingRelayFleetToken = parsed.fleetToken
        fleetTokenInput = ""
        clearExistingFleetToken = false
    }

    private func syncRelayInputsFromHost() {
        applyRelayUrlToInputs(effectiveHost?.relayUrl)
    }

    private func composedRelayUrl() -> String {
        let rawBase = relayUrlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawBase.isEmpty else { return "" }

        let typedToken = fleetTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedBase = Self.splitRelayURLAndFleetToken(rawBase)

        let effectiveToken: String?
        if !typedToken.isEmpty {
            effectiveToken = typedToken
        } else if let inlineToken = parsedBase.fleetToken, !inlineToken.isEmpty {
            effectiveToken = inlineToken
        } else if clearExistingFleetToken {
            effectiveToken = nil
        } else {
            effectiveToken = existingRelayFleetToken
        }

        return Self.composeRelayURL(baseUrl: parsedBase.cleanUrl, fleetToken: effectiveToken)
    }

    private func saveHostRelay(hostId: String) async {
        guard let core = store.session?.core else { return }
        let url = composedRelayUrl()
        guard !url.isEmpty else { return }
        isSavingRelay = true
        relayError = nil
        defer { isSavingRelay = false }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateHostRelay(hostId: hostId, relayUrl: url)
            }
            applyRelayUrlToInputs(url)
            await store.fleet.refreshOverview(core: core)
            store.showToast(OrbitL10n.tr("Saved Relay URL"), style: .success)
        } catch {
            relayError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func clearHostRelay(hostId: String) async {
        guard let core = store.session?.core else { return }
        isSavingRelay = true
        relayError = nil
        defer { isSavingRelay = false }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateHostRelay(hostId: hostId, relayUrl: nil)
            }
            applyRelayUrlToInputs(nil)
            await store.fleet.refreshOverview(core: core)
            store.showToast(OrbitL10n.tr("Cleared custom Relay URL"), style: .info)
        } catch {
            relayError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func applyRelayToFleet() async {
        let url = composedRelayUrl()
        guard !url.isEmpty else { return }
        isSavingRelay = true
        relayError = nil
        defer { isSavingRelay = false }
        await store.applyRelayUrlToFleet(url)
        applyRelayUrlToInputs(url)
    }

    private func testHostConnection(host: FfiHostCard) async {
        guard let core = store.session?.core else { return }
        isTestingConnection = true
        testStatusMessage = nil
        defer { isTestingConnection = false }

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.connectHost(hostId: host.hostId)
            core.refreshHost(hostId: host.hostId)
        }
        do {
            try await Task.sleep(nanoseconds: 1_200_000_000)
        } catch {
            return
        }
        let overview = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.fleetOverview()
        }
        store.fleet.applyOverview(overview)
        if let updated = overview.hosts.first(where: { $0.hostId == host.hostId }) {
            let label = OrbitSettingsHostBadge.transportLabel(for: updated)
            if OrbitSettingsHostBadge.isOnline(updated) {
                let pingPart = updated.lastPingMs.map { " · \($0) ms" } ?? ""
                testStatusMessage = "\(OrbitL10n.tr("Connection verified")): \(label)\(pingPart)"
                testStatusTone = .success
            } else {
                let errDetail = updated.lastError ?? OrbitL10n.tr("Host did not respond yet")
                testStatusMessage = "\(label): \(errDetail)"
                testStatusTone = .warning
            }
        }
    }

    private func deploySshRelay(ssh: FfiSshHostItem) async {
        guard let desktop = store.session?.desktop else { return }
        let pubkeys = allFleetPubkeys
        deployingSshAlias = "ssh:\(ssh.alias)"
        relayError = nil
        defer { deployingSshAlias = nil }
        do {
            let provisionedUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.provisionSshRelay(
                    alias: ssh.alias,
                    fallbackHostname: ssh.hostName,
                    relayPort: 7878,
                    allowedPubkeys: pubkeys
                )
            }
            applyRelayUrlToInputs(provisionedUrl)
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.applyRelayToAllHosts(rawRelayUrl: provisionedUrl)
            }
            await store.refreshFleetAndActiveStage()
            testStatusMessage = OrbitL10n.fmt(
                "Deployed & applied SSH relay: %@",
                OrbitSettingsPasteboard.redactRelayURL(provisionedUrl)
            )
            testStatusTone = .success
            store.showToast(OrbitL10n.tr("SSH Relay deployed to fleet"), style: .success)
        } catch {
            relayError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deployCloudflareRelay(ssh: FfiSshHostItem) async {
        guard let desktop = store.session?.desktop else { return }
        let pubkeys = allFleetPubkeys
        let hostname = cfPublicHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = cfTunnelToken.trimmingCharacters(in: .whitespacesAndNewlines)
        deployingSshAlias = "cf:\(ssh.alias)"
        relayError = nil
        defer { deployingSshAlias = nil }
        do {
            let provisionedUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.provisionCloudflareTunnelRelay(
                    alias: ssh.alias,
                    relayPort: 7878,
                    allowedPubkeys: pubkeys,
                    publicHostname: hostname.isEmpty ? nil : hostname,
                    tunnelToken: token.isEmpty ? nil : token
                )
            }
            cfTunnelToken = ""
            applyRelayUrlToInputs(provisionedUrl)
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.applyRelayToAllHosts(rawRelayUrl: provisionedUrl)
            }
            await store.refreshFleetAndActiveStage()
            testStatusMessage = OrbitL10n.fmt(
                "Deployed Cloudflare Tunnel relay: %@",
                OrbitSettingsPasteboard.redactRelayURL(provisionedUrl)
            )
            testStatusTone = .success
            store.showToast(OrbitL10n.tr("Cloudflare Tunnel Relay deployed"), style: .success)
        } catch {
            relayError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

// MARK: - 3. Cloud Sync Settings (OAuth Device-Code Flow, E2EE Vault, Device-Link QR, Auto-Sync & Sign Out)

struct OrbitMacSettingsCloudSyncView: View {
    @Bindable var store: OrbitMacAppStore

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    // Active OAuth Device-Code Flow state
    @State private var activeAuthFlow: FfiCloudAuthFlowStart? = nil
    @State private var authFlowExpiresAt: Date? = nil
    @State private var authRemainingSeconds: Int = 0
    @State private var authPollTask: Task<Void, Never>? = nil
    @State private var authCountdownTask: Task<Void, Never>? = nil
    @State private var isStartingAuth: Bool = false

    // Server URL & Device-Link Import
    @State private var serverUrlInput: String = ""
    @State private var showServerUrlEditor: Bool = false
    @State private var deviceLinkInput: String = ""
    @State private var showDeviceLinkImport: Bool = false
    @State private var isImportingDeviceLink: Bool = false

    // Vault Unlock / Create
    @State private var passphraseInput: String = ""
    @State private var confirmPassphraseInput: String = ""
    @State private var generatedRecoveryKey: String? = nil
    @State private var isUnlockingVault: Bool = false

    // Ready state operations
    @State private var isSyncingNow: Bool = false
    @State private var lastSyncSummary: FfiCloudSyncResult? = nil
    @State private var exportedDeviceLinkUri: String? = nil
    @State private var isExportingDeviceLink: Bool = false
    @State private var showManualPassphraseSheet: Bool = false
    @State private var manualPassphraseDraft: String = ""
    @State private var manualPassphraseConfirm: String = ""
    @State private var isUpdatingManualPassphrase: Bool = false
    @State private var showSignOutSheet: Bool = false
    @State private var clearLocalHostsOnSignOut: Bool = false
    @State private var isSigningOut: Bool = false

    @State private var cloudError: String? = nil

    private var status: FfiCloudSyncStatus? {
        store.cloudSyncStatus
    }

    private var state: FfiCloudSyncState {
        status?.state ?? .signedOut
    }

    var body: some View {
        let _ = l10n.revision

        Form {
            if let displayError = cloudError ?? status?.lastError, !displayError.isEmpty {
                Section {
                    OrbitSettingsFeedbackBanner(message: displayError, tone: .danger) {
                        cloudError = nil
                    }
                }
            }

            switch state {
            case .signedOut:
                signedOutSections
            case .locked:
                lockedVaultSections
            case .ready, .syncing, .error:
                readyVaultSections
            }
        }
        .formStyle(.grouped)
        .task {
            await refreshCloudStatus()
            if serverUrlInput.isEmpty, let override = status?.serverUrlOverride {
                serverUrlInput = override
            }
        }
        .onDisappear {
            cancelAuthFlowTasks()
            manualPassphraseDraft = ""
            manualPassphraseConfirm = ""
        }
        .sheet(
            item: Binding(
                get: { exportedDeviceLinkUri.map { OrbitDeviceLinkQrBox(uri: $0) } },
                set: { exportedDeviceLinkUri = $0?.uri }
            )
        ) { box in
            deviceLinkQrSheet(uri: box.uri)
        }
        .sheet(isPresented: $showManualPassphraseSheet) {
            manualPassphraseSetupSheet
        }
        .sheet(isPresented: $showSignOutSheet) {
            signOutConfirmationSheet
        }
    }

    // MARK: State 1 — Signed Out (OAuth Device-Code Flow + Device-Link Import + Server URL)

    @ViewBuilder
    private var signedOutSections: some View {
        Section(OrbitL10n.tr("Zero-Knowledge Cloud Sync")) {
            if let flow = activeAuthFlow {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(
                            OrbitL10n.fmt(
                                "Waiting for %@ verification…",
                                flow.provider == .google ? "Google" : "GitHub"
                            )
                        )
                        .fontWeight(.semibold)
                        Spacer()
                        OrbitSettingsStatusBadge(
                            text: formattedCountdown(authRemainingSeconds),
                            tone: authRemainingSeconds < 60 ? .warning : .info
                        )
                    }

                    HStack(spacing: 8) {
                        Text(OrbitL10n.tr("Session Code"))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                        Text(flow.flowId)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        Spacer()
                        Button {
                            OrbitSettingsPasteboard.copy(flow.flowId)
                            store.showToast(OrbitL10n.tr("Copied session code"), style: .success)
                        } label: {
                            Label(OrbitL10n.tr("Copy Code"), systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                    }

                    Text(flow.authorizeUrl)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 8) {
                        Button {
                            if let url = OrbitSettingsURLGuard.validatedWebURL(flow.authorizeUrl) {
                                NSWorkspace.shared.open(url)
                            } else {
                                cloudError = OrbitL10n.tr("Blocked unsafe verification URL (only http/https URLs without credentials are allowed).")
                            }
                        } label: {
                            Label(OrbitL10n.tr("Open Verification URL"), systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button {
                            OrbitSettingsPasteboard.copy(flow.authorizeUrl)
                            store.showToast(OrbitL10n.tr("Copied verification URL"), style: .success)
                        } label: {
                            Text(OrbitL10n.tr("Copy URL"))
                        }
                        .controlSize(.small)

                        Spacer()

                        Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                            cancelAuthFlow()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(OrbitL10n.tr("Sync paired hosts, workspaces, and preferences across devices with client-side end-to-end encryption. Orbit Cloud never sees your vault key or pairing secrets."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)

                    if status?.serverConfigured == false {
                        TextField("https://orbit-cloud-sync.your-domain.workers.dev", text: $serverUrlInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { @MainActor in await startOAuthFlow(provider: .github) }
                        } label: {
                            if isStartingAuth {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(OrbitL10n.tr("Continue with GitHub"), systemImage: "person.badge.key")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isStartingAuth || (status?.serverConfigured == false && serverUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))

                        Button {
                            Task { @MainActor in await startOAuthFlow(provider: .google) }
                        } label: {
                            Label(OrbitL10n.tr("Continue with Google"), systemImage: "globe")
                        }
                        .disabled(isStartingAuth || (status?.serverConfigured == false && serverUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    }
                }
            }
        }

        Section(OrbitL10n.tr("Link From an Already Signed-In Device")) {
            DisclosureGroup(OrbitL10n.tr("Import Device-Link URI (`orbit://…`)"), isExpanded: $showDeviceLinkImport) {
                HStack(spacing: 8) {
                    SecureField("orbit://sync-link/…", text: $deviceLinkInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button {
                        Task { @MainActor in await importDeviceLink() }
                    } label: {
                        if isImportingDeviceLink {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(OrbitL10n.tr("Link Device"))
                        }
                    }
                    .controlSize(.small)
                    .disabled(isImportingDeviceLink || deviceLinkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 4)
            }
        }

        serverUrlSection
    }

    // MARK: State 2 — Locked / Create E2EE Vault

    @ViewBuilder
    private var lockedVaultSections: some View {
        let isExistingVault = status?.remoteVaultExists == true
        let trimmedPass = passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedConfirm = confirmPassphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSubmit: Bool = {
            if isExistingVault || generatedRecoveryKey != nil {
                return !trimmedPass.isEmpty
            }
            return trimmedPass.count >= 6 && trimmedPass == trimmedConfirm
        }()

        Section(isExistingVault ? OrbitL10n.tr("Unlock Zero-Knowledge E2EE Vault") : OrbitL10n.tr("Create Zero-Knowledge E2EE Vault")) {
            if let login = status?.accountLogin, !login.isEmpty {
                LabeledContent(OrbitL10n.tr("Signed In As"), value: login)
            }

            Text(
                isExistingVault
                    ? OrbitL10n.tr("Enter your E2EE vault passphrase or recovery key to decrypt synced hosts and preferences.")
                    : OrbitL10n.tr("Create a passphrase or generate a recovery key. This key encrypts your vault locally before upload.")
            )
            .font(.caption)
            .foregroundStyle(palette.fgMuted)

            SecureField(
                isExistingVault ? OrbitL10n.tr("Vault Passphrase or Recovery Key") : OrbitL10n.tr("New Vault Passphrase (min 6 chars)"),
                text: $passphraseInput
            )
            .textFieldStyle(.roundedBorder)

            if !isExistingVault && generatedRecoveryKey == nil {
                SecureField(OrbitL10n.tr("Confirm Vault Passphrase"), text: $confirmPassphraseInput)
                    .textFieldStyle(.roundedBorder)
                if !trimmedConfirm.isEmpty && trimmedConfirm != trimmedPass {
                    Text(OrbitL10n.tr("Passphrases do not match."))
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                }
            }

            if let recovery = generatedRecoveryKey {
                HStack(spacing: 8) {
                    Text(recovery)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Button {
                        OrbitSettingsPasteboard.copy(recovery)
                        store.showToast(OrbitL10n.tr("Copied Recovery Key — save it in your password manager"), style: .success)
                    } label: {
                        Label(OrbitL10n.tr("Copy Key"), systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await unlockVaultWithPassphrase() }
                } label: {
                    if isUnlockingVault {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(isExistingVault ? OrbitL10n.tr("Unlock Vault") : OrbitL10n.tr("Create & Encrypt Vault"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isUnlockingVault || !canSubmit)

                if !isExistingVault {
                    Button {
                        Task { @MainActor in await generateRecoveryKeyForVault() }
                    } label: {
                        Label(OrbitL10n.tr("Generate Recovery Key"), systemImage: "key.fill")
                    }
                    .controlSize(.small)
                }

                Spacer()

                Button(OrbitL10n.tr("Sign Out"), role: .destructive) {
                    showSignOutSheet = true
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: State 3 — Ready / Syncing / Error

    @ViewBuilder
    private var readyVaultSections: some View {
        Section(OrbitL10n.tr("Zero-Knowledge Cloud Vault")) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.icloud.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(state == .error ? palette.danger : palette.direct)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(status?.accountLogin ?? status?.accountName ?? "Orbit Cloud")
                            .fontWeight(.semibold)
                        if let authProv = status?.authProvider, !authProv.isEmpty {
                            OrbitSettingsStatusBadge(text: authProv.capitalized, tone: .info)
                        }
                        OrbitSettingsStatusBadge(
                            text: cloudStateLabel(state),
                            tone: state == .error ? .danger : .success
                        )
                    }
                    Text(
                        "\(OrbitL10n.tr("Last synced")): \(formattedTimestamp(status?.lastSyncedAtMs))"
                    )
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button {
                    Task { @MainActor in await syncNow() }
                } label: {
                    if isSyncingNow || state == .syncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(OrbitL10n.tr("Sync Now"), systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isSyncingNow || state == .syncing)
            }

            LabeledContent(OrbitL10n.tr("Synced Hosts"), value: "\(status?.syncedHostCount ?? 0)")
            LabeledContent(OrbitL10n.tr("Synced Projects"), value: "\(status?.syncedProjectCount ?? 0)")
            LabeledContent(OrbitL10n.tr("Vault Revision"), value: "rev \(status?.lastVaultRevision ?? 0)")

            if let summary = lastSyncSummary {
                OrbitSettingsFeedbackBanner(
                    message: OrbitL10n.fmt(
                        "Synced rev %llu (+%d hosts, %d updated, +%d projects)",
                        summary.vaultRevision,
                        Int(summary.hostsAdded),
                        Int(summary.hostsUpdated),
                        Int(summary.projectsAdded)
                    ),
                    tone: .success
                ) {
                    lastSyncSummary = nil
                }
            }

            Toggle(
                OrbitL10n.tr("Auto-Sync Vault Changes"),
                isOn: Binding(
                    get: { status?.autoSyncEnabled ?? true },
                    set: { enabled in
                        Task { @MainActor in await setAutoSync(enabled) }
                    }
                )
            )
        }

        Section(OrbitL10n.tr("Link Another Device & Recovery")) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Link Device via QR Code"))
                        .fontWeight(.medium)
                    Text(OrbitL10n.tr("Scan on iOS, HarmonyOS, or another Mac to sign in and transfer your E2EE vault key securely."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button {
                    Task { @MainActor in await exportDeviceLinkQr() }
                } label: {
                    if isExportingDeviceLink {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(OrbitL10n.tr("Show Device-Link QR"), systemImage: "qrcode")
                    }
                }
                .controlSize(.small)
                .disabled(isExportingDeviceLink)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Vault Unlock Mode"))
                        .fontWeight(.medium)
                    Text(
                        status?.instantUnlockEnabled == true
                            ? OrbitL10n.tr("Instant Unlock active (key protected in Keychain)")
                            : OrbitL10n.tr("Manual Passphrase required on new devices")
                    )
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                if status?.instantUnlockEnabled == true {
                    Button(OrbitL10n.tr("Require Manual Passphrase…")) {
                        openManualPassphraseSetup()
                    }
                    .controlSize(.small)
                } else {
                    Button(OrbitL10n.tr("Enable Instant Unlock")) {
                        Task { @MainActor in await setManualPassphraseMode(requireManual: false) }
                    }
                    .controlSize(.small)
                }
            }
        }

        serverUrlSection

        Section(OrbitL10n.tr("Account")) {
            HStack {
                Text(OrbitL10n.tr("Sign out of Orbit Cloud Sync on this Mac"))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button(OrbitL10n.tr("Sign Out…"), role: .destructive) {
                    clearLocalHostsOnSignOut = false
                    showSignOutSheet = true
                }
                .controlSize(.small)
            }
        }
    }

    private var serverUrlSection: some View {
        Section(OrbitL10n.tr("Self-Hosted Sync Server")) {
            DisclosureGroup(
                status?.effectiveServerUrl ?? OrbitL10n.tr("Default Orbit Cloud"),
                isExpanded: $showServerUrlEditor
            ) {
                HStack(spacing: 8) {
                    TextField("https://sync.example.com", text: $serverUrlInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button(OrbitL10n.tr("Save")) {
                        Task { @MainActor in await saveServerUrl(serverUrlInput) }
                    }
                    .controlSize(.small)
                    if status?.serverUrlOverride != nil {
                        Button(OrbitL10n.tr("Reset")) {
                            serverUrlInput = ""
                            Task { @MainActor in await saveServerUrl(nil) }
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: Sheets (Device-Link QR, Manual Passphrase, Sign Out)

    private func deviceLinkQrSheet(uri: String) -> some View {
        VStack(spacing: 16) {
            HStack {
                Label(OrbitL10n.tr("Device-Link QR Code"), systemImage: "qrcode")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(OrbitL10n.tr("Done")) {
                    exportedDeviceLinkUri = nil
                }
                .keyboardShortcut(.cancelAction)
            }

            OrbitQRCodeView(payload: uri, size: 220, correctionLevel: "M", quietZone: 14, cornerRadius: 14)

            Text(OrbitL10n.tr("Scan this code from another Orbit device to transfer your Cloud Sync session and E2EE vault key. Keep this code private."))
                .font(.caption)
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            HStack(spacing: 8) {
                Button {
                    OrbitSettingsPasteboard.copy(uri)
                    store.showToast(OrbitL10n.tr("Copied Device-Link URI"), style: .success)
                } label: {
                    Label(OrbitL10n.tr("Copy Device-Link URI"), systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    private var manualPassphraseSetupSheet: some View {
        let trimmed = manualPassphraseDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = trimmed.count >= 6 && trimmed == manualPassphraseConfirm.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Set Manual Vault Passphrase / Recovery Key"))
                .font(.system(size: 15, weight: .semibold))
            Text(OrbitL10n.tr("Save this passphrase in your password manager. Losing it permanently locks future devices out of your encrypted cloud vault."))
                .font(.caption)
                .foregroundStyle(palette.fgMuted)

            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Passphrase / Recovery Key"), text: $manualPassphraseDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                Button {
                    OrbitSettingsPasteboard.copy(manualPassphraseDraft)
                    store.showToast(OrbitL10n.tr("Copied Recovery Key"), style: .success)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .disabled(trimmed.isEmpty)
            }

            TextField(OrbitL10n.tr("Confirm Passphrase"), text: $manualPassphraseConfirm)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))

            HStack {
                Button(OrbitL10n.tr("Generate New Key")) {
                    Task { @MainActor in await populateGeneratedManualPassphrase() }
                }
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    manualPassphraseDraft = ""
                    manualPassphraseConfirm = ""
                    showManualPassphraseSheet = false
                }
                Button(OrbitL10n.tr("Enable Manual Passphrase")) {
                    Task { @MainActor in await submitManualPassphrase(trimmed) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!valid || isUpdatingManualPassphrase)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onDisappear {
            manualPassphraseDraft = ""
            manualPassphraseConfirm = ""
        }
    }

    private var signOutConfirmationSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Sign Out of Cloud Sync"))
                .font(.system(size: 15, weight: .semibold))
            Text(OrbitL10n.tr("Your encrypted remote vault remains intact. You can sign back in on this Mac at any time."))
                .font(.caption)
                .foregroundStyle(palette.fgMuted)

            Toggle(OrbitL10n.tr("Also remove synced hosts from this Mac"), isOn: $clearLocalHostsOnSignOut)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    showSignOutSheet = false
                }
                .keyboardShortcut(.cancelAction)
                Button(OrbitL10n.tr("Sign Out"), role: .destructive) {
                    Task { @MainActor in await performSignOut() }
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.danger)
                .disabled(isSigningOut)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    // MARK: Async Cloud Sync FFI Operations

    private func refreshCloudStatus() async {
        guard let core = store.session?.core else { return }
        let fetched = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.cloudSyncStatus()
        }
        store.cloudSyncStatus = fetched
    }

    private func startOAuthFlow(provider: FfiCloudAuthProvider) async {
        guard let core = store.session?.core else { return }
        let overrideUrl = serverUrlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverOverride: String? = overrideUrl.isEmpty ? nil : overrideUrl
        isStartingAuth = true
        cloudError = nil
        defer { isStartingAuth = false }

        do {
            let flow = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncStartAuthFlow(provider: provider, serverUrlOverride: serverOverride)
            }
            activeAuthFlow = flow
            let expiresAt = Date().addingTimeInterval(TimeInterval(flow.expiresInSecs))
            authFlowExpiresAt = expiresAt
            authRemainingSeconds = Int(flow.expiresInSecs)
            if let url = OrbitSettingsURLGuard.validatedWebURL(flow.authorizeUrl) {
                NSWorkspace.shared.open(url)
            } else {
                cloudError = OrbitL10n.tr("Blocked unsafe verification URL (only http/https URLs without credentials are allowed).")
            }
            startAuthCountdownAndPolling(flow: flow, serverOverride: serverOverride)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func startAuthCountdownAndPolling(flow: FfiCloudAuthFlowStart, serverOverride: String?) {
        cancelAuthFlowTasks()
        authCountdownTask = Task { @MainActor in
            while !Task.isCancelled {
                if let exp = authFlowExpiresAt {
                    authRemainingSeconds = max(0, Int(exp.timeIntervalSinceNow.rounded(.up)))
                    if authRemainingSeconds == 0 {
                        cancelAuthFlow()
                        cloudError = OrbitL10n.tr("Sign-in session expired. Please try again.")
                        return
                    }
                }
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
            }
        }

        authPollTask = Task { @MainActor in
            guard let core = store.session?.core else { return }
            var intervalSecs = max(UInt64(2), flow.intervalSecs)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: intervalSecs * 1_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, activeAuthFlow?.flowId == flow.flowId else { return }
                do {
                    let poll = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.cloudSyncPollAuthFlow(
                            flowId: flow.flowId,
                            pollSecret: flow.pollSecret,
                            serverUrlOverride: serverOverride
                        )
                    }
                    switch poll.status {
                    case .pending:
                        if let nextInt = poll.intervalSecs, nextInt > 0 {
                            intervalSecs = max(UInt64(2), nextInt)
                        }
                    case .slowDown:
                        intervalSecs = min(UInt64(30), (poll.intervalSecs ?? intervalSecs) + 5)
                    case .authorized:
                        cancelAuthFlowTasks()
                        activeAuthFlow = nil
                        if let nextStatus = poll.syncStatus {
                            store.cloudSyncStatus = nextStatus
                        } else {
                            await refreshCloudStatus()
                        }
                        await store.refreshFleetAndActiveStage()
                        store.showToast(OrbitL10n.tr("Signed in to Orbit Cloud Sync"), style: .success)
                        return
                    case .expired:
                        cancelAuthFlow()
                        cloudError = poll.error ?? OrbitL10n.tr("Sign-in session expired.")
                        return
                    case .denied:
                        cancelAuthFlow()
                        cloudError = poll.error ?? OrbitL10n.tr("Sign-in was denied.")
                        return
                    }
                } catch {
                    cloudError = error.localizedDescription
                    cancelAuthFlow()
                    return
                }
            }
        }
    }

    private func cancelAuthFlow() {
        cancelAuthFlowTasks()
        activeAuthFlow = nil
        authFlowExpiresAt = nil
        authRemainingSeconds = 0
    }

    private func cancelAuthFlowTasks() {
        authPollTask?.cancel()
        authPollTask = nil
        authCountdownTask?.cancel()
        authCountdownTask = nil
    }

    private func importDeviceLink() async {
        guard let core = store.session?.core else { return }
        let uri = deviceLinkInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else { return }
        isImportingDeviceLink = true
        cloudError = nil
        defer { isImportingDeviceLink = false }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncImportDeviceLinkUri(uri: uri)
            }
            lastSyncSummary = result
            deviceLinkInput = ""
            showDeviceLinkImport = false
            await refreshCloudStatus()
            await store.refreshFleetAndActiveStage()
            store.showToast(OrbitL10n.tr("Device linked & vault synced"), style: .success)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func generateRecoveryKeyForVault() async {
        guard let core = store.session?.core else { return }
        let key = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.cloudSyncGeneratePassphrase()
        }
        generatedRecoveryKey = key
        passphraseInput = key
        confirmPassphraseInput = key
    }

    private func unlockVaultWithPassphrase() async {
        guard let core = store.session?.core else { return }
        let pass = passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pass.isEmpty else { return }
        isUnlockingVault = true
        cloudError = nil
        defer { isUnlockingVault = false }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncUnlockWithPassphrase(passphrase: pass)
            }
            lastSyncSummary = result
            passphraseInput = ""
            confirmPassphraseInput = ""
            generatedRecoveryKey = nil
            await refreshCloudStatus()
            await store.refreshFleetAndActiveStage()
            store.showToast(OrbitL10n.tr("E2EE Cloud Vault unlocked"), style: .success)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func syncNow() async {
        guard let core = store.session?.core else { return }
        isSyncingNow = true
        cloudError = nil
        defer { isSyncingNow = false }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncNow()
            }
            lastSyncSummary = result
            await refreshCloudStatus()
            await store.refreshFleetAndActiveStage()
            store.showToast(OrbitL10n.tr("Cloud Sync completed"), style: .success)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func setAutoSync(_ enabled: Bool) async {
        guard let core = store.session?.core else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncSetAutoSync(enabled: enabled)
            }
            store.cloudSyncStatus = updated
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func exportDeviceLinkQr() async {
        guard let core = store.session?.core else { return }
        isExportingDeviceLink = true
        cloudError = nil
        defer { isExportingDeviceLink = false }
        do {
            let uri = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncExportDeviceLinkUri()
            }
            exportedDeviceLinkUri = uri
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func openManualPassphraseSetup() {
        manualPassphraseDraft = ""
        manualPassphraseConfirm = ""
        showManualPassphraseSheet = true
        Task { @MainActor in await populateGeneratedManualPassphrase() }
    }

    private func populateGeneratedManualPassphrase() async {
        guard let core = store.session?.core else { return }
        let key = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.cloudSyncGeneratePassphrase()
        }
        guard showManualPassphraseSheet else { return }
        manualPassphraseDraft = key
        manualPassphraseConfirm = key
    }

    private func submitManualPassphrase(_ passphrase: String) async {
        guard let core = store.session?.core else { return }
        isUpdatingManualPassphrase = true
        cloudError = nil
        defer { isUpdatingManualPassphrase = false }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncEnableManualPassphrase(passphrase: passphrase)
            }
            store.cloudSyncStatus = updated
            manualPassphraseDraft = ""
            manualPassphraseConfirm = ""
            showManualPassphraseSheet = false
            store.showToast(OrbitL10n.tr("Enabled manual vault passphrase"), style: .success)
        } catch {
            cloudError = error.localizedDescription
        }
    }

    private func setManualPassphraseMode(requireManual: Bool) async {
        guard let core = store.session?.core else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncSetManualPassphraseMode(requireManual: requireManual)
            }
            store.cloudSyncStatus = updated
            store.showToast(OrbitL10n.tr("Updated vault unlock mode"), style: .success)
        } catch {
            cloudError = error.localizedDescription
        }
    }

    private func saveServerUrl(_ raw: String?) async {
        guard let core = store.session?.core else { return }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed?.isEmpty == false) ? trimmed : nil
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncSetServerUrl(serverUrl: effective)
            }
            store.cloudSyncStatus = updated
            showServerUrlEditor = false
            store.showToast(OrbitL10n.tr("Updated Cloud Sync server URL"), style: .success)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func performSignOut() async {
        guard let core = store.session?.core else { return }
        isSigningOut = true
        cloudError = nil
        let clearHosts = clearLocalHostsOnSignOut
        defer { isSigningOut = false }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cloudSyncLogout(clearLocalHosts: clearHosts)
            }
            store.cloudSyncStatus = updated
            lastSyncSummary = nil
            showSignOutSheet = false
            if clearHosts {
                await store.refreshFleetAndActiveStage()
            }
            store.showToast(OrbitL10n.tr("Signed out of Cloud Sync"), style: .info)
        } catch {
            cloudError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func cloudStateLabel(_ state: FfiCloudSyncState) -> String {
        switch state {
        case .signedOut: return OrbitL10n.tr("Signed Out")
        case .locked: return OrbitL10n.tr("Locked")
        case .ready: return OrbitL10n.tr("Synced")
        case .syncing: return OrbitL10n.tr("Syncing…")
        case .error: return OrbitL10n.tr("Error")
        }
    }

    private func formattedCountdown(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    private func formattedTimestamp(_ ms: Int64?) -> String {
        guard let ms, ms > 0 else { return OrbitL10n.tr("Never") }
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        return DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .short)
    }
}

private struct OrbitDeviceLinkQrBox: Identifiable {
    var id: String { uri }
    let uri: String
}
