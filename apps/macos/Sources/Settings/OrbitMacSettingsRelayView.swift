import AppKit
import Foundation
import SwiftUI

// MARK: - 2. Zero-Knowledge Noise E2EE Relay Settings (Per-Host + Fleet + SSH/Cloudflare Deploy + Live Test)

struct OrbitMacSettingsRelayView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let l10n = OrbitLocalizationState.shared

    @State private var relayUrlInput: String = ""
    @State private var fleetTokenInput: String = ""
    @State private var existingRelayFleetToken: String? = nil
    @State private var clearExistingFleetToken: Bool = false
    @State private var isRelayInputDirty: Bool = false
    @State private var lastSyncedHostRelayUrl: String? = nil

    @State private var isSavingRelay: Bool = false
    @State private var isTestingConnection: Bool = false
    @State private var testStatusMessage: String? = nil
    @State private var testStatusTone: OrbitSettingsBadgeTone = .info
    @State private var relayError: String? = nil

    // Provisioning (SSH & Cloudflare Tunnel)
    @State private var cfPublicHostname: String = ""
    @State private var cfTunnelToken: String = ""
    @State private var deployingSshAlias: String? = nil
    @State private var relaySshSearchQuery: String = ""
    @State private var showAllRelaySshHosts: Bool = false
    private enum PendingRelayDeploy: Identifiable {
        case ssh(FfiSshHostItem)
        case cloudflare(FfiSshHostItem)

        var id: String {
            switch self {
            case let .ssh(item): return "ssh:\(item.alias)"
            case let .cloudflare(item): return "cf:\(item.alias)"
            }
        }

        var alias: String {
            switch self {
            case let .ssh(item), let .cloudflare(item): return item.alias
            }
        }
    }

    @State private var showConfirmClearRelay: Bool = false
    @State private var showConfirmApplyFleet: Bool = false
    @State private var pendingRelayDeploy: PendingRelayDeploy? = nil

    private static let initialVisibleSshCount: Int = 12
    private static let stripFleetTokenRegex = try? NSRegularExpression(
        pattern: #"([?&])ft=[^&#]*(&?)"#,
        options: [.caseInsensitive]
    )

    private var effectiveHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: effectiveHostId, store: store)
    }

    private var effectiveHost: FfiHostCard? {
        OrbitSettingsHostScope.hostCard(for: effectiveHostId, store: store)
    }

    private var allFleetPubkeys: [String] {
        var seen = Set<String>()
        return store.fleet.hosts
            .map(\.daemonPubkeyB64)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var filteredSshHosts: [FfiSshHostItem] {
        let q = relaySshSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.sshHosts }
        return store.sshHosts.filter {
            $0.alias.lowercased().contains(q)
                || $0.hostName.lowercased().contains(q)
                || $0.displayTarget.lowercased().contains(q)
        }
    }

    private var visibleSshHosts: [FfiSshHostItem] {
        let filtered = filteredSshHosts
        let isSearching = !relaySshSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if showAllRelaySshHosts || isSearching || filtered.count <= Self.initialVisibleSshCount {
            return filtered
        }
        return Array(filtered.prefix(Self.initialVisibleSshCount))
    }

    var body: some View {
        let _ = l10n.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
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
                                    .font(.system(size: 12, design: .monospaced))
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
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                        }

                        TextField(
                            "wss://relay.example.com",
                            text: Binding(
                                get: { relayUrlInput },
                                set: { next in
                                    relayUrlInput = next
                                    isRelayInputDirty = true
                                }
                            )
                        )
                        .font(.system(size: 12, design: .monospaced))

                        HStack(spacing: 8) {
                            SecureField(
                                existingRelayFleetToken != nil && !clearExistingFleetToken
                                    ? OrbitL10n.tr("Fleet Token saved — enter a new token to rotate")
                                    : OrbitL10n.tr("Optional Fleet Token (appended as ?ft=…)"),
                                text: Binding(
                                    get: { fleetTokenInput },
                                    set: { next in
                                        fleetTokenInput = next
                                        isRelayInputDirty = true
                                        if !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            clearExistingFleetToken = false
                                        }
                                    }
                                )
                            )
                            .font(.system(size: 12, design: .monospaced))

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
                                        isRelayInputDirty = true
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
                    .orbitSettingsScrollAnchor("settings.advancedRelayTitle", highlightedId: highlightedSettingId)
                } else {
                    Section(OrbitL10n.tr("Relay Configuration")) {
                        Text(OrbitL10n.tr("Pair at least one host to configure Zero-Knowledge Noise E2EE Relay."))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }
                    .orbitSettingsScrollAnchor("settings.advancedRelayTitle", highlightedId: highlightedSettingId)
                }

                selfHostedRelayDeploymentSection
            }
            .formStyle(.grouped)
        }
        .onAppear {
            syncRelayInputsFromHost(force: true)
        }
        .onChange(of: effectiveHostId) { _, _ in
            syncRelayInputsFromHost(force: true)
            testStatusMessage = nil
        }
        .onChange(of: effectiveHost?.relayUrl) { _, nextUrl in
            if nextUrl != lastSyncedHostRelayUrl && (!isRelayInputDirty || relayUrlInput.isEmpty) {
                syncRelayInputsFromHost(force: true)
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Clear custom relay URL for this host?"),
            isPresented: $showConfirmClearRelay,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Clear Relay"), role: .destructive) {
                if let targetHostId = effectiveHostId {
                    Task { @MainActor in await clearHostRelay(hostId: targetHostId) }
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
        .confirmationDialog(
            pendingRelayDeploy.map { pending in
                switch pending {
                case let .ssh(ssh):
                    return OrbitL10n.fmt("Deploy SSH Relay on \"%@\" & Apply Fleet-Wide?", ssh.alias)
                case let .cloudflare(ssh):
                    return OrbitL10n.fmt("Deploy Cloudflare Tunnel Relay on \"%@\" & Apply Fleet-Wide?", ssh.alias)
                }
            } ?? OrbitL10n.tr("Deploy Relay Fleet-Wide?"),
            isPresented: Binding(
                get: { pendingRelayDeploy != nil },
                set: { if !$0 { pendingRelayDeploy = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pending = pendingRelayDeploy {
                Button(OrbitL10n.tr("Deploy & Apply to All Hosts"), role: .destructive) {
                    pendingRelayDeploy = nil
                    switch pending {
                    case let .ssh(ssh):
                        Task { @MainActor in await deploySshRelay(ssh: ssh) }
                    case let .cloudflare(ssh):
                        Task { @MainActor in await deployCloudflareRelay(ssh: ssh) }
                    }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingRelayDeploy = nil
            }
        } message: {
            Text(
                OrbitL10n.fmt(
                    "This provisions the relay service over SSH and updates the relay URL across all %d paired fleet hosts.",
                    store.fleet.hosts.count
                )
            )
        }
    }

    private var selfHostedRelayDeploymentSection: some View {
        Section(OrbitL10n.tr("Self-Hosted Relay Deployment (SSH & Cloudflare Tunnel)")) {
            Text(OrbitL10n.tr("Orbit Relay forwards Noise_NKpsk0 ciphertext without ever decrypting payloads. Deploy directly over SSH or expose via Cloudflare Tunnel:"))
                .font(.caption)
                .foregroundStyle(palette.fgMuted)

            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Cloudflare Hostname (optional)"), text: $cfPublicHostname)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                SecureField(OrbitL10n.tr("Cloudflare Tunnel Token (optional)"), text: $cfTunnelToken)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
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
                if store.sshHosts.count > 6 || !relaySshSearchQuery.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                        TextField(OrbitL10n.tr("Filter ~/.ssh/config deployment targets…"), text: $relaySshSearchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                        if !relaySshSearchQuery.isEmpty {
                            Button {
                                relaySshSearchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                let filtered = filteredSshHosts
                if filtered.isEmpty {
                    Text(OrbitL10n.tr("No SSH config hosts match your search."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                } else {
                    ForEach(visibleSshHosts, id: \.alias) { ssh in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ssh.alias).fontWeight(.medium)
                                Text(ssh.displayTarget)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            Spacer()
                            Button {
                                pendingRelayDeploy = .cloudflare(ssh)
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
                                pendingRelayDeploy = .ssh(ssh)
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

                    let isSearching = !relaySshSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if !isSearching && filtered.count > Self.initialVisibleSshCount {
                        HStack {
                            Button(
                                showAllRelaySshHosts
                                    ? OrbitL10n.tr("Show Less")
                                    : OrbitL10n.fmt("Show All (%d)", filtered.count)
                            ) {
                                withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                                    showAllRelaySshHosts.toggle()
                                }
                            }
                            .controlSize(.small)
                            Spacer()
                        }
                    }
                }
            }
        }
    }

    // MARK: URL Parsing & Actions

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

        var stripped = trimmed
        if let regex = Self.stripFleetTokenRegex {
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
        isRelayInputDirty = false
        lastSyncedHostRelayUrl = rawUrl
    }

    private func syncRelayInputsFromHost(force: Bool) {
        let hostUrl = effectiveHost?.relayUrl
        if force || !isRelayInputDirty {
            applyRelayUrlToInputs(hostUrl)
        }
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
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        let url = composedRelayUrl()
        guard !url.isEmpty else { return }
        isSavingRelay = true
        relayError = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSavingRelay = false
            }
        }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateHostRelay(hostId: capturedHostId, relayUrl: url)
            }
            await store.fleet.refreshOverview(core: core)
            guard isCurrentHost(capturedHostId) else { return }
            applyRelayUrlToInputs(url)
            store.showToast(OrbitL10n.tr("Saved Relay URL"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            relayError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func clearHostRelay(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isSavingRelay = true
        relayError = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSavingRelay = false
            }
        }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateHostRelay(hostId: capturedHostId, relayUrl: nil)
            }
            await store.fleet.refreshOverview(core: core)
            guard isCurrentHost(capturedHostId) else { return }
            applyRelayUrlToInputs(nil)
            store.showToast(OrbitL10n.tr("Cleared custom Relay URL"), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            relayError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func applyRelayToFleet() async {
        let capturedHostId = effectiveHostId
        let url = composedRelayUrl()
        guard !url.isEmpty else { return }
        isSavingRelay = true
        relayError = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isSavingRelay = false
            }
        }
        await store.applyRelayUrlToFleet(url)
        guard isCurrentHost(capturedHostId) else { return }
        applyRelayUrlToInputs(url)
    }

    private func testHostConnection(host: FfiHostCard) async {
        let capturedHostId = host.hostId
        guard let core = store.session?.core else { return }
        isTestingConnection = true
        testStatusMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isTestingConnection = false
            }
        }

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.connectHost(hostId: capturedHostId)
            core.refreshHost(hostId: capturedHostId)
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
        guard isCurrentHost(capturedHostId) else { return }
        if let updated = overview.hosts.first(where: { $0.hostId == capturedHostId }) {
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
        let capturedHostId = effectiveHostId
        guard let desktop = store.session?.desktop else { return }
        let pubkeys = allFleetPubkeys
        deployingSshAlias = "ssh:\(ssh.alias)"
        relayError = nil
        defer {
            if capturedHostId == nil || isCurrentHost(capturedHostId) {
                deployingSshAlias = nil
            }
        }
        do {
            let provisionedUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.provisionSshRelay(
                    alias: ssh.alias,
                    fallbackHostname: ssh.hostName,
                    relayPort: 7878,
                    allowedPubkeys: pubkeys
                )
            }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.applyRelayToAllHosts(rawRelayUrl: provisionedUrl)
            }
            await store.refreshFleetAndActiveStage()
            guard capturedHostId == nil || isCurrentHost(capturedHostId) else { return }
            applyRelayUrlToInputs(provisionedUrl)
            testStatusMessage = OrbitL10n.fmt(
                "Deployed & applied SSH relay: %@",
                OrbitSettingsPasteboard.redactRelayURL(provisionedUrl)
            )
            testStatusTone = .success
            store.showToast(OrbitL10n.tr("SSH Relay deployed to fleet"), style: .success)
        } catch {
            guard capturedHostId == nil || isCurrentHost(capturedHostId) else { return }
            relayError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deployCloudflareRelay(ssh: FfiSshHostItem) async {
        let capturedHostId = effectiveHostId
        guard let desktop = store.session?.desktop else { return }
        let pubkeys = allFleetPubkeys
        let hostname = cfPublicHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = cfTunnelToken.trimmingCharacters(in: .whitespacesAndNewlines)
        deployingSshAlias = "cf:\(ssh.alias)"
        relayError = nil
        defer {
            if capturedHostId == nil || isCurrentHost(capturedHostId) {
                deployingSshAlias = nil
            }
        }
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
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.applyRelayToAllHosts(rawRelayUrl: provisionedUrl)
            }
            await store.refreshFleetAndActiveStage()
            guard capturedHostId == nil || isCurrentHost(capturedHostId) else { return }
            cfTunnelToken = ""
            applyRelayUrlToInputs(provisionedUrl)
            testStatusMessage = OrbitL10n.fmt(
                "Deployed Cloudflare Tunnel relay: %@",
                OrbitSettingsPasteboard.redactRelayURL(provisionedUrl)
            )
            testStatusTone = .success
            store.showToast(OrbitL10n.tr("Cloudflare Tunnel Relay deployed"), style: .success)
        } catch {
            guard capturedHostId == nil || isCurrentHost(capturedHostId) else { return }
            relayError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
