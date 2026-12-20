import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Fleet & Hosts Settings (Upgrade Preflight, 3-Tab Add Host, Host Cards, Pairing QR, Mesh CRUD, Diagnostics)

struct OrbitMacSettingsHostsView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0
    let onOpenArchived: () -> Void
    let onJumpToSection: (OrbitMacSettingsSection) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var addHostTab: OrbitAddHostTab = .pairingUri
    @State private var pairingUriInput: String = ""
    @State private var customSshAlias: String = ""
    @State private var customSshPortText: String = ""
    @State private var sshValidationError: String? = nil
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
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: effectiveHostId, store: store)
    }

    private var effectiveHost: FfiHostCard? {
        OrbitSettingsHostScope.hostCard(for: effectiveHostId, store: store)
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

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            Form {
                fleetUpgradeAndSidecarSection
                OrbitAddHostFormSection(
                    addHostTab: $addHostTab,
                    pairingUriInput: $pairingUriInput,
                    customSshAlias: $customSshAlias,
                    customSshPortText: $customSshPortText,
                    sshValidationError: $sshValidationError,
                    sshSearchQuery: $sshSearchQuery,
                    isPairingUri: isPairingUri,
                    isPairingLocal: isPairingLocal,
                    pairingSshAlias: pairingSshAlias,
                    hasDesktopBridge: store.session?.desktop != nil,
                    sshHosts: store.sshHosts,
                    filteredSshHosts: filteredSshHosts,
                    pairedSshAliases: pairedSshAliases,
                    highlightedSettingId: highlightedSettingId,
                    onPairWithUri: { Task { @MainActor in await pairWithUri() } },
                    onSubmitCustomSshPair: { Task { @MainActor in await submitCustomSshPair() } },
                    onPairSshConfigAlias: { alias, port in
                        Task { @MainActor in
                            _ = await pairViaSsh(alias: alias, port: port, isCustomForm: false)
                        }
                    },
                    onPairLocalMachine: { Task { @MainActor in await pairLocalMachine() } }
                )
                pairedFleetHostsSection
                OrbitConnectedHostMeshSection(
                    effectiveHost: effectiveHost,
                    scopedMeshPeers: scopedMeshPeers,
                    isLoadingMesh: isLoadingMesh,
                    isSyncingMesh: isSyncingMesh,
                    isAddingMeshPeer: isAddingMeshPeer,
                    meshError: $meshError,
                    newPeerLabel: $newPeerLabel,
                    newPeerUri: $newPeerUri,
                    newPeerSshAlias: $newPeerSshAlias,
                    editingPeerId: $editingPeerId,
                    editingPeerLabel: $editingPeerLabel,
                    highlightedSettingId: highlightedSettingId,
                    onSetMeshParticipate: { hid, enabled in
                        Task { @MainActor in await setMeshParticipate(hostId: hid, enabled: enabled) }
                    },
                    onSyncMeshPeers: { hid in
                        Task { @MainActor in await syncMeshPeers(targetHostId: hid) }
                    },
                    onAddMeshPeer: { hid in
                        Task { @MainActor in await addMeshPeer(toHostId: hid) }
                    },
                    onUpdateMeshPeer: { hid, peer, label, enabled in
                        Task { @MainActor in
                            await updateMeshPeer(hostId: hid, peer: peer, label: label, enabled: enabled)
                        }
                    },
                    onRemoveMeshPeer: { hid, registrationId in
                        Task { @MainActor in await removeMeshPeer(hostId: hid, registrationId: registrationId) }
                    }
                )
                OrbitArchivedThreadsSection(
                    archivedCount: store.cachedTotalArchivedCount,
                    highlightedSettingId: highlightedSettingId,
                    onOpenArchived: onOpenArchived
                )
            }
            .formStyle(.grouped)
        }
        .task(id: "\(isSettingsVisible)::\(effectiveHostId ?? "")::\(store.fleet.hostsVersion)") {
            guard isSettingsVisible else { return }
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
            .orbitSettingsScrollAnchor("settings.checkForUpdates", highlightedId: highlightedSettingId)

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

    // MARK: Paired Fleet Host Cards

    private var pairedFleetHostsSection: some View {
        let anchorHostId: String? = {
            if let eid = effectiveHostId, store.fleet.hosts.contains(where: { $0.hostId == eid }) {
                return eid
            }
            return store.fleet.hosts.first?.hostId
        }()

        return Section(OrbitL10n.fmt("Paired Fleet Hosts (%d)", store.fleet.hosts.count)) {
            if store.fleet.hosts.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text(OrbitL10n.tr("No paired hosts yet. Use Add Host above or sign in to Cloud Sync."))
                        .foregroundStyle(palette.fgMuted)
                        .orbitSettingsHighlight(
                            active: highlightedSettingId == "settings.mobilePairing"
                                || highlightedSettingId == "settings.fleetRemoveHost"
                                || highlightedSettingId == "securityOps.diagTitle"
                        )
                    Color.clear.frame(height: 0).id("settings.mobilePairing")
                    Color.clear.frame(height: 0).id("settings.fleetRemoveHost")
                    Color.clear.frame(height: 0).id("securityOps.diagTitle")
                }
            } else {
                ForEach(store.fleet.hosts, id: \.hostId) { host in
                    hostCardRow(host, isAnchorHost: host.hostId == anchorHostId)
                }
            }
        }
    }

    private func hostCardRow(_ host: FfiHostCard, isAnchorHost: Bool) -> some View {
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
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            if let ping = host.lastPingMs {
                                Text("\(ping) ms")
                                    .font(.system(size: 11, design: .monospaced))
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
                .orbitSettingsOptionalScrollAnchor(
                    isAnchorHost ? "settings.mobilePairing" : nil,
                    highlightedId: highlightedSettingId
                )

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
                .orbitSettingsOptionalScrollAnchor(
                    isAnchorHost ? "securityOps.diagTitle" : nil,
                    highlightedId: highlightedSettingId
                )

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
                .orbitSettingsOptionalScrollAnchor(
                    isAnchorHost ? "settings.fleetRemoveHost" : nil,
                    highlightedId: highlightedSettingId
                )
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: Validation & Async Actions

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

    static func validateOptionalSshPort(_ rawText: String) -> OrbitSshPortValidation {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .valid(nil)
        }
        guard let parsed = Int(trimmed),
              (1...65535).contains(parsed),
              let validPort = UInt16(exactly: parsed) else {
            return .invalid(OrbitL10n.tr("Invalid remote daemon port. Enter a port between 1 and 65535, or leave blank for default 6868."))
        }
        return .valid(validPort)
    }

    private func submitCustomSshPair() async {
        let alias = customSshAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty else { return }

        switch Self.validateOptionalSshPort(customSshPortText) {
        case let .invalid(validationMessage):
            sshValidationError = validationMessage
            return
        case let .valid(validPort):
            sshValidationError = nil
            let succeeded = await pairViaSsh(alias: alias, port: validPort, isCustomForm: true)
            if succeeded {
                customSshAlias = ""
                customSshPortText = ""
            }
        }
    }

    @discardableResult
    private func pairViaSsh(alias: String, port: UInt16?, isCustomForm: Bool) async -> Bool {
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlias.isEmpty, let desktop = store.session?.desktop else { return false }
        pairingSshAlias = trimmedAlias
        hostsError = nil
        if isCustomForm {
            sshValidationError = nil
        }
        defer { pairingSshAlias = nil }

        do {
            let card = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.pairSshHost(alias: trimmedAlias, remotePort: port)
            }
            await store.refreshFleetAndActiveStage()
            store.showToast("\(OrbitL10n.tr("Paired")) \(card.displayName)", style: .success)
            return true
        } catch {
            if isCustomForm {
                sshValidationError = error.localizedDescription
            } else {
                hostsError = error.localizedDescription
            }
            store.showToast(error.localizedDescription, style: .error)
            return false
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
            renamingHostId = nil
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

            guard let destURL = await OrbitSettingsFilePanel.chooseSaveDestination(
                title: OrbitL10n.tr("Export Diagnostic Bundle"),
                defaultFilename: "orbit-diagnostics-\(targetHostId).json",
                allowedContentTypes: [.json]
            ) else {
                return
            }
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
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        let uri = newPeerUri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else { return }
        let label = newPeerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = newPeerSshAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        isAddingMeshPeer = true
        meshError = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isAddingMeshPeer = false
            }
        }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.addConnectedHost(
                    hostId: capturedHostId,
                    label: label.isEmpty ? nil : label,
                    pairingUri: uri,
                    sshAlias: alias.isEmpty ? nil : alias,
                    remoteDaemonPort: nil
                )
            }
            await loadMeshSnapshot()
            guard isCurrentHost(capturedHostId) else { return }
            newPeerLabel = ""
            newPeerUri = ""
            newPeerSshAlias = ""
            store.showToast(OrbitL10n.tr("Added connected mesh peer"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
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
}
