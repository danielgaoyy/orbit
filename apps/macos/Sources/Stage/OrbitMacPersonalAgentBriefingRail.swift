import AppKit
import Observation
import SwiftUI

// MARK: - Personal Agent Activity Controller (Per-Host Backoff, Circuit Breaker & Subtree Filter)

@MainActor
@Observable
final class OrbitPersonalAgentActivityController {
    private struct HostBackoffState {
        var consecutiveFailures: Int = 0
        var nextAllowedAtMs: Int64 = 0
        var unsupported: Bool = false
        var hostEpoch: String = ""
    }

    private static let backoffScheduleMs: [Int64] = [5_000, 15_000, 60_000]
    private static let fetchLimit: UInt32 = 40

    private(set) var entriesByHost: [String: [FfiPersonalAgentActivityEntry]] = [:]
    private(set) var loadingByHost: [String: Bool] = [:]
    private(set) var errorByHost: [String: String] = [:]

    @ObservationIgnored
    private var backoffByHost: [String: HostBackoffState] = [:]
    @ObservationIgnored
    private var generationByHost: [String: UInt64] = [:]

    func entries(for hostId: String?) -> [FfiPersonalAgentActivityEntry] {
        guard let hostId, !hostId.isEmpty else { return [] }
        return entriesByHost[hostId] ?? []
    }

    func isLoading(for hostId: String?) -> Bool {
        guard let hostId, !hostId.isEmpty else { return false }
        return loadingByHost[hostId] ?? false
    }

    func errorMessage(for hostId: String?) -> String? {
        guard let hostId, !hostId.isEmpty else { return nil }
        return errorByHost[hostId]
    }

    func refresh(
        hostId: String,
        hostEpoch: String,
        core: OrbitMobileCore,
        force: Bool = false
    ) async {
        guard !hostId.isEmpty else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)

        var state = backoffByHost[hostId] ?? HostBackoffState()
        if state.hostEpoch != hostEpoch {
            state = HostBackoffState(hostEpoch: hostEpoch)
            backoffByHost[hostId] = state
        }

        if state.unsupported {
            loadingByHost[hostId] = false
            return
        }
        if !force && nowMs < state.nextAllowedAtMs {
            loadingByHost[hostId] = false
            return
        }

        let nextGen = (generationByHost[hostId] ?? 0) &+ 1
        generationByHost[hostId] = nextGen

        if (entriesByHost[hostId]?.isEmpty ?? true) {
            loadingByHost[hostId] = true
        }

        do {
            let fetched = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPersonalAgentActivity(
                    hostId: hostId,
                    limit: Self.fetchLimit,
                    sinceMs: nil
                )
            }
            guard !Task.isCancelled, generationByHost[hostId] == nextGen else { return }
            backoffByHost[hostId] = HostBackoffState(
                consecutiveFailures: 0,
                nextAllowedAtMs: 0,
                unsupported: false,
                hostEpoch: hostEpoch
            )
            entriesByHost[hostId] = fetched
            loadingByHost[hostId] = false
            errorByHost.removeValue(forKey: hostId)
        } catch is CancellationError {
            return
        } catch {
            guard generationByHost[hostId] == nextGen else { return }
            let message = error.localizedDescription
            let unsupported = Self.isUnsupportedActivityError(message)
            var updated = backoffByHost[hostId] ?? HostBackoffState(hostEpoch: hostEpoch)
            updated.hostEpoch = hostEpoch
            if unsupported {
                updated.unsupported = true
                errorByHost.removeValue(forKey: hostId)
            } else {
                updated.consecutiveFailures += 1
                let idx = min(max(0, updated.consecutiveFailures - 1), Self.backoffScheduleMs.count - 1)
                let delayMs = Self.backoffScheduleMs[idx]
                updated.nextAllowedAtMs = Int64(Date().timeIntervalSince1970 * 1_000) + delayMs
                errorByHost[hostId] = message
            }
            backoffByHost[hostId] = updated
            loadingByHost[hostId] = false
        }
    }

    static func hostEpoch(for detail: FfiHostDetail?) -> String {
        guard let host = detail?.host else { return "" }
        return "\(host.connectionState)|\(host.daemonVersion ?? "")|\(host.daemonProtocolVersion ?? 0)"
    }

    static func filterActivityForPersonalAgent(
        entries: [FfiPersonalAgentActivityEntry],
        briefing: FfiPersonalAgentBriefing?,
        personalAgent: FfiBriefingAgentRef?,
        sourceHostId: String?
    ) -> [FfiPersonalAgentActivityEntry] {
        guard !entries.isEmpty, let pa = personalAgent else { return [] }
        if let sourceHostId, !sourceHostId.isEmpty, sourceHostId != pa.hostId {
            return []
        }

        var scopedKeys: Set<String> = [OrbitPersonalAgentBriefingModel.workerKey(hostId: pa.hostId, agentId: pa.agentId)]
        var agentIds: Set<String> = [pa.agentId]

        func registerWorker(_ worker: FfiBriefingWorker) {
            scopedKeys.insert(OrbitPersonalAgentBriefingModel.workerKey(hostId: worker.hostId, agentId: worker.agentId))
            agentIds.insert(worker.agentId)
        }

        if let briefing {
            for mission in briefing.missions {
                registerWorker(mission.root)
                for worker in mission.workers {
                    registerWorker(worker)
                }
            }
            for decision in briefing.needsYou where decision.dispatchedByPersonalAgent {
                scopedKeys.insert(OrbitPersonalAgentBriefingModel.workerKey(hostId: decision.hostId, agentId: decision.agentId))
                agentIds.insert(decision.agentId)
            }
        }

        return entries.filter { entry in
            if entry.actor == "personal_agent" {
                return true
            }
            guard let aid = entry.agentId, !aid.isEmpty else {
                return false
            }
            if let hid = entry.hostId, !hid.isEmpty {
                return scopedKeys.contains(OrbitPersonalAgentBriefingModel.workerKey(hostId: hid, agentId: aid))
            }
            return agentIds.contains(aid)
        }
    }

    private static func isUnsupportedActivityError(_ message: String) -> Bool {
        let lower = message.lowercased()
        if lower.contains("unknown variant") {
            return lower.contains("list_personal_agent_activity")
                || lower.contains("wiremessage")
                || lower.contains("wire_message")
        }
        return lower.contains("unsupported") && lower.contains("activity")
    }
}

// MARK: - Personal Router JSON Schemas (Strict 1:1 Match with `orbit_protocol::router`)

private struct OrbitPersonalRouterConfigPayload: Codable, Sendable {
    var enabled: Bool
    var routerAgentId: String?
    var provider: String
    var acpAgentId: String?
    var model: String?
    var effort: String?
    var cwd: String?
    var scope: String
    var preReviewMode: String
    var shareHostHermesMemory: Bool
    var soulPromptOverride: String?
    var externalWebhookUrl: String?
    var hasExternalWebhookSecret: Bool

    enum CodingKeys: String, CodingKey {
        case enabled
        case routerAgentId = "router_agent_id"
        case provider
        case acpAgentId = "acp_agent_id"
        case model
        case effort
        case cwd
        case scope
        case preReviewMode = "pre_review_mode"
        case shareHostHermesMemory = "share_host_hermes_memory"
        case soulPromptOverride = "soul_prompt_override"
        case externalWebhookUrl = "external_webhook_url"
        case hasExternalWebhookSecret = "has_external_webhook_secret"
    }
}

private struct OrbitPersonalRouterStatusResponse: Decodable, Sendable {
    struct RouterAgentRef: Decodable, Sendable {
        let agentId: String?
        enum CodingKeys: String, CodingKey {
            case agentId = "agent_id"
        }
    }

    let config: OrbitPersonalRouterConfigPayload?
    let routerAgent: RouterAgentRef?

    enum CodingKeys: String, CodingKey {
        case config
        case routerAgent = "router_agent"
    }
}

// MARK: - Shared Mapping Helpers for Personal Agent Briefing

private enum OrbitBriefingBridgeHelpers {
    static func providerSlug(_ provider: ProviderKind) -> String {
        switch provider {
        case .antigravity: return "antigravity"
        case .codex: return "codex"
        case .claudeCode: return "claude_code"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini_cli"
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

    static func providerLabel(for slug: String, isHermes: Bool = false) -> String {
        switch slug {
        case "acp": return isHermes ? "Hermes" : "ACP"
        case "claude_code": return "Claude Code"
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        case "gemini_cli": return "Gemini CLI"
        case "opencode": return "OpenCode"
        case "cursor_agent": return "Cursor Agent"
        case "copilot": return "Copilot"
        case "goose": return "Goose"
        case "pi": return "Pi"
        case "kimi": return "Kimi"
        case "cline": return "Cline"
        case "mistral_vibe": return "Mistral Vibe"
        case "augment": return "Augment"
        default: return slug
        }
    }

    static func ffiProvider(for slug: String) -> FfiProviderKind {
        switch slug {
        case "antigravity": return .antigravity
        case "codex": return .codex
        case "claude_code": return .claudeCode
        case "opencode": return .openCode
        case "gemini_cli": return .geminiCli
        case "cursor_agent": return .cursorAgent
        case "copilot": return .copilot
        case "goose": return .goose
        case "pi": return .pi
        case "kimi": return .kimi
        case "cline": return .cline
        case "mistral_vibe": return .mistralVibe
        case "augment": return .augment
        case "acp": return .acp
        default: return .claudeCode
        }
    }

    static func workerStateSlug(_ state: FfiBriefingWorkerState) -> String {
        switch state {
        case .awaiting: return "awaiting"
        case .running: return "running"
        case .error: return "error"
        case .done: return "done"
        case .idle: return "idle"
        }
    }

    static func toDomainCapability(_ cap: RouterHostCapabilities) -> OrbitRouterHostCapability {
        OrbitRouterHostCapability(
            hostId: cap.hostId,
            hostName: cap.hostName,
            online: cap.online,
            recommendedScore: Int(cap.recommendedScore),
            hermesInstalled: cap.hermesInstalled,
            isLocal: cap.isLocal,
            availableProviders: cap.availableProviders.map(providerSlug),
            activeRouterAgentId: cap.activeRouterAgentId
        )
    }

    static func toLiveAgentRecord(hostId: String, card: FfiAgentCard) -> OrbitLiveBriefingAgentRecord {
        let statusState: String? = {
            guard let state = card.activityState else { return nil }
            switch state {
            case .idle: return "idle"
            case .initializing: return "initializing"
            case .thinking, .working: return "running"
            case .awaitingPermission: return "awaiting_permission"
            case .waitingForSubagent, .waitingForBackgroundTask, .waitingForTimer, .waitingForGoal:
                return "waiting"
            case .error: return "error"
            case .closed: return "closed"
            }
        }()

        let statusSource: String? = {
            if card.isBackgroundWaiting {
                return "waiting:background"
            }
            return nil
        }()

        return OrbitLiveBriefingAgentRecord(
            hostId: hostId,
            agentId: card.agentId,
            statusState: statusState,
            statusSource: statusSource,
            statusLabel: card.statusLabel,
            isRunning: card.isForegroundRunning || (card.isRunning && !card.isBackgroundWaiting),
            isAwaitingPermission: card.isAwaitingPermission,
            hasBackgroundTasks: card.hasBackgroundTasks,
            hasArmedTimers: card.hasArmedTimers,
            hasRunningSubagents: card.hasRunningSubagents,
            hasPendingAsyncWork: card.hasPendingAsyncWork,
            latestSeq: Int64(clamping: card.latestSeq),
            isArchived: card.archivedAtRfc3339 != nil
        )
    }

    static func toDomainWorker(_ worker: FfiBriefingWorker) -> OrbitBriefingWorkerRecord {
        OrbitBriefingWorkerRecord(
            hostId: worker.hostId,
            agentId: worker.agentId,
            title: worker.title,
            state: workerStateSlug(worker.state)
        )
    }

    static func buildLiveAgentsIndex(
        hostDetailsById: [String: FfiHostDetail]
    ) -> (
        liveByKey: [String: OrbitLiveBriefingAgentRecord],
        cardsByKey: [String: FfiAgentCard],
        archivedKeys: Set<String>
    ) {
        var liveByKey: [String: OrbitLiveBriefingAgentRecord] = [:]
        var cardsByKey: [String: FfiAgentCard] = [:]
        var archivedKeys: Set<String> = []
        for (hostId, detail) in hostDetailsById {
            for agent in detail.agents {
                let key = OrbitPersonalAgentBriefingModel.workerKey(hostId: hostId, agentId: agent.agentId)
                liveByKey[key] = toLiveAgentRecord(hostId: hostId, card: agent)
                cardsByKey[key] = agent
                if agent.archivedAtRfc3339 != nil {
                    archivedKeys.insert(key)
                }
            }
            for archived in detail.archivedAgents {
                let key = OrbitPersonalAgentBriefingModel.workerKey(hostId: hostId, agentId: archived.agentId)
                archivedKeys.insert(key)
            }
        }
        return (liveByKey, cardsByKey, archivedKeys)
    }

    static func monitorKindLabel(_ kind: FfiMonitorKind) -> String {
        switch kind {
        case let .commandStream(command, _, _):
            return "\(OrbitL10n.tr("Command")): \(command)"
        case let .logFileTail(path, _):
            return "\(OrbitL10n.tr("Log")): \(OrbitPathLogic.basename(path))"
        case let .httpHealth(url, _, _):
            return "HTTP: \(url)"
        }
    }
}

// MARK: - 1-Click Personal Agent Setup Card (`OrbitPersonalAgentSetupCard`)

public struct OrbitPersonalAgentSetupCard: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var discoveredHosts: [RouterHostCapabilities] = []
    @State private var selectedHostId: String = ""
    @State private var selectedProviderSlug: String = "acp"
    @State private var isDiscovering: Bool = true
    @State private var isActivating: Bool = false
    @State private var errorMessage: String? = nil

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenSettings = onOpenSettings
    }

    private var domainCapabilities: [OrbitRouterHostCapability] {
        discoveredHosts.map(OrbitBriefingBridgeHelpers.toDomainCapability)
    }

    private var recommendedCapability: OrbitRouterHostCapability? {
        OrbitPersonalAgentBriefingModel.selectRecommendedRouterHost(domainCapabilities)
    }

    private var activeTarget: RouterHostCapabilities? {
        if !selectedHostId.isEmpty,
           let matched = discoveredHosts.first(where: { $0.hostId == selectedHostId })
        {
            return matched
        }
        if let rec = recommendedCapability,
           let matched = discoveredHosts.first(where: { $0.hostId == rec.hostId })
        {
            return matched
        }
        return discoveredHosts.first
    }

    private var selectableProvidersForTarget: [(slug: String, label: String, isHermes: Bool)] {
        guard let target = activeTarget else {
            return [("claude_code", "Claude Code", false)]
        }
        var items: [(slug: String, label: String, isHermes: Bool)] = []
        if target.hermesInstalled {
            items.append(("acp", OrbitL10n.tr("Hermes (Recommended)"), true))
        }
        for provider in target.availableProviders {
            let slug = OrbitBriefingBridgeHelpers.providerSlug(provider)
            if slug == "acp" && target.hermesInstalled { continue }
            if !items.contains(where: { $0.slug == slug }) {
                items.append((slug, OrbitBriefingBridgeHelpers.providerLabel(for: slug), false))
            }
        }
        if items.isEmpty {
            items.append(("claude_code", "Claude Code", false))
        }
        return items
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let target = activeTarget
        let isRecommendedSelected = target?.hostId == recommendedCapability?.hostId

        VStack(alignment: .leading, spacing: 18) {
            // Hero Header
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(palette.subtleFill)
                        .frame(width: 40, height: 40)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Activate Personal Agent"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(
                        OrbitL10n.tr(
                            "Coordinate work across your fleet, pre-review routine approvals, and wake you only when a decision needs your judgment."
                        )
                    )
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Host Discovery / Selection Box
            if isDiscovering {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(OrbitL10n.tr("Discovering fleet hosts and agent capabilities…"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            } else if let target {
                VStack(alignment: .leading, spacing: 12) {
                    // Host Picker Row
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(OrbitL10n.tr("Router Host").uppercased())
                                .font(.system(size: 10.5, weight: .semibold))
                                .tracking(0.5)
                                .foregroundStyle(palette.fgMuted)
                            Spacer()
                            if isRecommendedSelected {
                                Text(OrbitL10n.tr("Recommended"))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.direct)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(palette.direct.opacity(0.12), in: Capsule())
                            }
                        }

                        if discoveredHosts.count > 1 {
                            Picker(OrbitL10n.tr("Router Host"), selection: $selectedHostId) {
                                ForEach(discoveredHosts, id: \.hostId) { host in
                                    HStack(spacing: 6) {
                                        Text(host.hostName)
                                        if !host.online {
                                            Text("(\(OrbitL10n.tr("Offline")))")
                                        }
                                    }
                                    .tag(host.hostId)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .onChange(of: selectedHostId) { _, _ in
                                syncDefaultProviderForSelectedHost()
                            }
                        } else {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(target.online ? palette.direct : palette.fgMuted)
                                    .frame(width: 7, height: 7)
                                Text(target.hostName)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                Spacer()
                                Text(target.online ? OrbitL10n.tr("Online") : OrbitL10n.tr("Offline"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(target.online ? palette.direct : palette.fgMuted)
                            }
                        }

                        // Capability chips
                        HStack(spacing: 6) {
                            capabilityChip(
                                target.isLocal ? OrbitL10n.tr("Local Mac") : OrbitL10n.tr("Always-On Remote"),
                                icon: target.isLocal ? "laptopcomputer" : "server.rack",
                                palette: palette
                            )
                            if target.hermesInstalled {
                                let versionSuffix = target.hermesVersion.map { " \($0)" } ?? ""
                                capabilityChip(
                                    "Hermes\(versionSuffix)",
                                    icon: "sparkles",
                                    accent: palette.direct,
                                    palette: palette
                                )
                            }
                            if target.hermesHasExistingMemory {
                                capabilityChip(
                                    OrbitL10n.tr("Memory Ready"),
                                    lucide: .brain,
                                    palette: palette
                                )
                            }
                        }

                        if let reason = target.recommendationReason?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !reason.isEmpty
                        {
                            Text(reason)
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }

                    OrbitMacHairline()

                    // Provider Picker Row
                    HStack(spacing: 10) {
                        Text(OrbitL10n.tr("Engine"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                        Picker(OrbitL10n.tr("Engine"), selection: $selectedProviderSlug) {
                            ForEach(selectableProvidersForTarget, id: \.slug) { item in
                                Text(item.label).tag(item.slug)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 220)
                    }
                }
                .padding(14)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.xmark")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("No online hosts available. Connect or pair a host in Settings first."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if let errorMessage, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.danger)
                        .padding(.top, 1)
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.danger.opacity(0.28), lineWidth: 0.5)
                )
            }

            // Primary 1-Click Activate + Secondary Settings
            VStack(spacing: 8) {
                Button {
                    Task { @MainActor in
                        await activatePersonalAgent()
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isActivating {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(
                            isActivating
                                ? OrbitL10n.tr("Activating Personal Agent…")
                                : (target.map { OrbitL10n.fmt("Launch Personal Agent on %@", $0.hostName) }
                                    ?? OrbitL10n.tr("Launch Personal Agent"))
                        )
                        .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        palette.primary.opacity((isDiscovering || isActivating || target?.online != true) ? 0.45 : 1.0),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isDiscovering || isActivating || target?.online != true)

                Button(action: onOpenSettings) {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11.5, weight: .medium))
                        Text(OrbitL10n.tr("Configure Advanced Router Settings"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(22)
        .frame(maxWidth: 460)
        .orbitLiquidGlassSurface(cornerRadius: 16, interactive: false)
        .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isDiscovering)
        .task(id: store.fleet.hosts.count) {
            await discoverHosts()
        }
    }

    @ViewBuilder
    private func capabilityChip(
        _ label: String,
        icon: String? = nil,
        lucide: OrbitLucideGlyph? = nil,
        accent: Color? = nil,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 4) {
            if let lucide {
                OrbitLucideIcon(lucide, size: 10.5)
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .medium))
            }
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(accent ?? palette.fgSecondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background((accent ?? palette.fgMuted).opacity(0.11), in: Capsule())
    }

    private func discoverHosts() async {
        guard let core = store.session?.core else {
            isDiscovering = false
            return
        }
        isDiscovering = true
        errorMessage = nil
        do {
            let hosts = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.discoverFleetRouterHosts()
            }
            guard !Task.isCancelled else { return }
            discoveredHosts = hosts
            if let rec = OrbitPersonalAgentBriefingModel.selectRecommendedRouterHost(
                hosts.map(OrbitBriefingBridgeHelpers.toDomainCapability)
            ) {
                if selectedHostId.isEmpty || !hosts.contains(where: { $0.hostId == selectedHostId }) {
                    selectedHostId = rec.hostId
                }
            } else if let first = hosts.first, selectedHostId.isEmpty {
                selectedHostId = first.hostId
            }
            syncDefaultProviderForSelectedHost()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        isDiscovering = false
    }

    private func syncDefaultProviderForSelectedHost() {
        guard let target = activeTarget else { return }
        if target.hermesInstalled {
            selectedProviderSlug = "acp"
        } else if let first = target.availableProviders.first {
            selectedProviderSlug = OrbitBriefingBridgeHelpers.providerSlug(first)
        } else {
            selectedProviderSlug = "claude_code"
        }
    }

    private func activatePersonalAgent() async {
        guard let target = activeTarget,
              target.online,
              !isActivating,
              let core = store.session?.core,
              let desktop = store.session?.desktop
        else {
            return
        }

        isActivating = true
        errorMessage = nil
        defer { isActivating = false }

        let targetHostId = target.hostId
        let chosenProvider = selectedProviderSlug
        let chosenAcpAgentId: String? = (chosenProvider == "acp") ? "hermes" : nil
        let hasExistingRouter = target.activeRouterAgentId != nil

        do {
            let existingConfig: OrbitPersonalRouterConfigPayload? = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                do {
                    let raw = try desktop.getPersonalRouterStatusJson(hostId: targetHostId)
                    guard let data = raw.data(using: .utf8) else {
                        if hasExistingRouter {
                            throw NSError(
                                domain: "OrbitPersonalAgent",
                                code: 1,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "Failed to decode existing Personal Router status response."
                                ]
                            )
                        }
                        return nil
                    }
                    let decoded = try JSONDecoder().decode(OrbitPersonalRouterStatusResponse.self, from: data)
                    if hasExistingRouter && decoded.config == nil {
                        throw NSError(
                            domain: "OrbitPersonalAgent",
                            code: 2,
                            userInfo: [
                                NSLocalizedDescriptionKey: "Existing Personal Router configuration was missing from host status response."
                            ]
                        )
                    }
                    return decoded.config
                } catch {
                    if hasExistingRouter {
                        throw error
                    }
                    return nil
                }
            }

            let configPayload = OrbitPersonalRouterConfigPayload(
                enabled: true,
                routerAgentId: existingConfig?.routerAgentId ?? target.activeRouterAgentId,
                provider: chosenProvider,
                acpAgentId: chosenAcpAgentId,
                model: (existingConfig?.provider == chosenProvider) ? existingConfig?.model : nil,
                effort: (existingConfig?.provider == chosenProvider) ? existingConfig?.effort : nil,
                cwd: existingConfig?.cwd,
                scope: existingConfig?.scope ?? "global_fleet",
                preReviewMode: existingConfig?.preReviewMode ?? "medium_risk_only",
                shareHostHermesMemory: existingConfig?.shareHostHermesMemory ?? true,
                soulPromptOverride: existingConfig?.soulPromptOverride,
                externalWebhookUrl: existingConfig?.externalWebhookUrl,
                hasExternalWebhookSecret: existingConfig?.hasExternalWebhookSecret ?? false
            )

            let encodedData = try JSONEncoder().encode(configPayload)
            guard let configJson = String(data: encodedData, encoding: .utf8) else {
                errorMessage = OrbitL10n.tr("Failed to encode Personal Router configuration")
                return
            }

            let responseJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.configurePersonalRouterJson(
                    hostId: targetHostId,
                    configJson: configJson,
                    externalWebhookSecret: nil,
                    activate: true
                )
            }

            var resolvedAgentId = target.activeRouterAgentId
            if let data = responseJson.data(using: .utf8) {
                do {
                    let decoded = try JSONDecoder().decode(OrbitPersonalRouterStatusResponse.self, from: data)
                    if let createdId = decoded.routerAgent?.agentId, !createdId.isEmpty {
                        resolvedAgentId = createdId
                    }
                } catch {
                    // Preserve fallback to `target.activeRouterAgentId` when older daemon response omits `router_agent`.
                }
            }

            let nowMs = UInt64(max(0, Int64(Date().timeIntervalSince1970 * 1_000)))
            let selection = FfiPrimaryRouterSelection(
                hostId: targetHostId,
                agentId: resolvedAgentId,
                updatedAtMs: nowMs
            )
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setPrimaryRouterSelection(selection: selection)
            }

            store.sidebarPrefs.primaryRouterHostId = targetHostId
            await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
            await store.fleet.refreshSidebar(core: core)
            await store.refreshPersonalAgentBriefing(openIfDiscovered: true)
            store.showToast(
                OrbitL10n.fmt("Personal Agent active on %@", target.hostName),
                style: .success
            )

            if let agentId = resolvedAgentId, !agentId.isEmpty {
                store.selectSession(hostId: targetHostId, agentId: agentId)
            } else if let ref = store.resolvedPersonalAgentRef {
                store.selectSession(hostId: ref.hostId, agentId: ref.agentId)
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

// MARK: - Dismissible "While you were away" Banner (`OrbitPersonalAgentAwayBanner`)

public struct OrbitPersonalAgentAwayBanner: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let activityEntries: [FfiPersonalAgentActivityEntry]
    public let onDismiss: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dismissedForVisitMs: UInt64? = nil

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        activityEntries: [FfiPersonalAgentActivityEntry] = [],
        onDismiss: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.activityEntries = activityEntries
        self.onDismiss = onDismiss
    }

    private var resolvedTargetHostId: String {
        store.resolvedPersonalAgentRef?.hostId
            ?? store.sidebarPrefs.primaryRouterHostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
            ?? "fleet"
    }

    private var effectiveLastVisitMs: UInt64 {
        let targetHost = resolvedTargetHostId
        if let perHost = store.sidebarPrefs.paLastVisitMsByHost[targetHost], perHost > 0 {
            return perHost
        }
        return store.sidebarPrefs.paLastVisitMs
    }

    private var summaryMetrics: (completed: Int, needsYou: Int, autoHandled: Int, shouldShow: Bool) {
        let briefing = store.personalAgentBriefing
        let lastVisitU64 = effectiveLastVisitMs
        let lastVisitMs = Int64(lastVisitU64)
        let sinceSummary = OrbitPersonalAgentBriefingModel.computeSinceLastVisitSummary(
            coreCompleted: Int(briefing?.sinceLastVisit.completed ?? 0),
            coreAutoHandled: Int(briefing?.sinceLastVisit.autoHandled ?? 0),
            filteredActivityTimestampsMs: activityEntries.map(\.timestampMs),
            previousVisitMs: lastVisitMs > 0 ? lastVisitMs : nil
        )
        let needsYou = Int(briefing?.counts.needsYou ?? 0)

        var recentCompletedFromLive = 0
        if lastVisitMs > 0, let briefing {
            for mission in briefing.missions {
                if mission.updatedAtMs > lastVisitMs && mission.state == .done {
                    recentCompletedFromLive += 1
                }
            }
        }
        let completed = max(sinceSummary.completed, recentCompletedFromLive)
        let hasRecentActivity = completed > 0 || sinceSummary.autoHandled > 0 || needsYou > 0
        let isDismissed = dismissedForVisitMs == lastVisitU64
        return (completed, needsYou, sinceSummary.autoHandled, hasRecentActivity && !isDismissed)
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let metrics = summaryMetrics

        if metrics.shouldShow {
            let targetHostId = resolvedTargetHostId

            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "clock.badge.checkmark")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(metrics.needsYou > 0 ? palette.warning : palette.direct)

                VStack(alignment: .leading, spacing: 2) {
                    Text(bannerSummaryLine(completed: metrics.completed, needsYou: metrics.needsYou, autoHandled: metrics.autoHandled))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                }

                Spacer(minLength: 6)

                OrbitMacPillButton(
                    title: OrbitL10n.tr("Mark Caught Up"),
                    systemImage: "checkmark"
                ) {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        store.recordPersonalAgentVisit(hostId: targetHostId)
                        dismissedForVisitMs = effectiveLastVisitMs
                        onDismiss?()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        (metrics.needsYou > 0 ? palette.warning : palette.borderDefault).opacity(0.45),
                        lineWidth: 0.5
                    )
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private func bannerSummaryLine(completed: Int, needsYou: Int, autoHandled: Int) -> String {
        var parts: [String] = []
        parts.append("\(completed) \(OrbitL10n.tr("completed"))")
        parts.append("\(needsYou) \(OrbitL10n.tr("need you"))")
        if autoHandled > 0 {
            parts.append("\(autoHandled) \(OrbitL10n.tr("auto-handled"))")
        }
        return "\(OrbitL10n.tr("While you were away")): \(parts.joined(separator: " · "))"
    }
}

// MARK: - 304pt Docked Personal Agent Briefing Rail (`OrbitMacPersonalAgentBriefingRail`)

public struct OrbitMacPersonalAgentBriefingRail: View {
    public static let railWidth: CGFloat = 304

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let onClose: (() -> Void)?
    public let onOpenSettings: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activityController = OrbitPersonalAgentActivityController()
    @State private var collapsedSections: Set<BriefingSectionID> = []
    @State private var showAllInProgress: Bool = false
    @State private var showAllCompleted: Bool = false
    @State private var showAllActivity: Bool = false
    @State private var expandedActivitySeqs: Set<UInt64> = []
    @State private var isApprovingLowRiskBatch: Bool = false
    @State private var isArchivingDoneBatch: Bool = false

    private enum BriefingSectionID: String, Hashable {
        case needsYou
        case inProgress
        case waiting
        case completed
        case handledForYou
        case hosts
    }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onClose: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.onClose = onClose
        self.onOpenSettings = onOpenSettings
    }

    private var activeActivityHostId: String? {
        store.resolvedPersonalAgentRef?.hostId
            ?? store.sidebarPrefs.primaryRouterHostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
    }

    private var activityTriggerSignature: String {
        let pa = store.resolvedPersonalAgentRef
        let detail = activeActivityHostId.flatMap { store.fleet.hostDetailsById[$0] }
        let paSeq: UInt64 = {
            guard let pa, let detail else { return 0 }
            return detail.agents.first(where: { $0.agentId == pa.agentId })?.latestSeq ?? 0
        }()
        let needsYouSig = (store.personalAgentBriefing?.needsYou ?? []).map(\.key).joined(separator: ",")
        let hostEpoch = OrbitPersonalAgentActivityController.hostEpoch(for: detail)
        return "\(activeActivityHostId ?? "")|\(hostEpoch)|\(paSeq)|\(needsYouSig)|\(store.fleet.hostDetailsById.count)"
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let briefing = store.personalAgentBriefing
        let paRef = briefing?.personalAgent

        let rawActivity = activityController.entries(for: activeActivityHostId)
        let filteredActivity = OrbitPersonalAgentActivityController.filterActivityForPersonalAgent(
            entries: rawActivity,
            briefing: briefing,
            personalAgent: paRef,
            sourceHostId: activeActivityHostId
        )

        let liveIndex = OrbitBriefingBridgeHelpers.buildLiveAgentsIndex(
            hostDetailsById: store.fleet.hostDetailsById
        )

        let domainMissions: [OrbitBriefingMissionRecord] = (briefing?.missions ?? []).map { mission in
            OrbitBriefingMissionRecord(
                root: OrbitBriefingBridgeHelpers.toDomainWorker(mission.root),
                workers: mission.workers.map(OrbitBriefingBridgeHelpers.toDomainWorker)
            )
        }
        let domainOtherActive: [OrbitBriefingWorkerRecord] = (briefing?.otherActive ?? []).map(
            OrbitBriefingBridgeHelpers.toDomainWorker
        )
        let domainNeedsYou: [OrbitBriefingDecisionRecord] = (briefing?.needsYou ?? []).map { decision in
            OrbitBriefingDecisionRecord(
                hostId: decision.hostId,
                agentId: decision.agentId,
                dispatchedByPersonalAgent: decision.dispatchedByPersonalAgent
            )
        }

        let partitioned = OrbitPersonalAgentBriefingModel.partitionBriefingWorkers(
            missions: domainMissions,
            otherActive: domainOtherActive,
            needsYou: domainNeedsYou,
            liveAgentsByKey: liveIndex.liveByKey,
            archivedKeys: liveIndex.archivedKeys
        )

        // Lookup table to recover rich FfiBriefingWorker metadata (provider, stepPreview, updatedAtMs)
        let workerMetaByKey: [String: FfiBriefingWorker] = {
            var map: [String: FfiBriefingWorker] = [:]
            if let briefing {
                for m in briefing.missions {
                    map[OrbitPersonalAgentBriefingModel.workerKey(hostId: m.root.hostId, agentId: m.root.agentId)] = m.root
                    for w in m.workers {
                        map[OrbitPersonalAgentBriefingModel.workerKey(hostId: w.hostId, agentId: w.agentId)] = w
                    }
                }
                for w in briefing.otherActive {
                    map[OrbitPersonalAgentBriefingModel.workerKey(hostId: w.hostId, agentId: w.agentId)] = w
                }
            }
            return map
        }()

        let decisions = briefing?.needsYou ?? []
        let lowRiskBatchByHost = computeLowRiskBatchByHost(decisions: decisions)
        let lowRiskBatchTotal = lowRiskBatchByHost.values.reduce(0) { $0 + $1.count }

        // Collision-free animal avatar assignment across all briefing decisions & workers
        // (exact parity with Tauri `personal-agent-briefing-rail.tsx` `characterByAgentKey`).
        let avatarsByAgentId: [String: OrbitSubagentAvatarAsset] = {
            var seeds: [String] = []
            seeds.reserveCapacity(decisions.count + workerMetaByKey.count)
            for decision in decisions {
                seeds.append(decision.agentId)
            }
            for worker in workerMetaByKey.values {
                seeds.append(worker.agentId)
            }
            return OrbitSubagentAvatarRoster.assign(seeds: seeds)
        }()

        let waitingItems = briefing?.waiting ?? []
        let activeMonitors: [(hostId: String, monitor: FfiMonitorWatchRecord)] = {
            var list: [(String, FfiMonitorWatchRecord)] = []
            for (hostId, detail) in store.fleet.hostDetailsById {
                for mon in detail.monitorWatches where mon.status == .active || mon.status == .paused {
                    list.append((hostId, mon))
                }
            }
            return list
        }()
        let nowSnapshotMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let hasLiveWaitingCountdown = waitingItems.contains { ($0.dueAtMs ?? 0) > nowSnapshotMs }

        let briefingHosts: [FfiBriefingHost] = {
            if let hosts = briefing?.hosts, !hosts.isEmpty {
                return hosts
            }
            return store.fleet.hosts.map { host in
                let online = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                return FfiBriefingHost(
                    hostId: host.hostId,
                    name: host.displayName,
                    online: online,
                    isPersonalAgentHost: host.hostId == paRef?.hostId
                )
            }
        }()

        VStack(spacing: 0) {
            // Rail Header
            HStack(spacing: 6) {
                Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("Briefing"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                if let counts = briefing?.counts {
                    if counts.needsYou > 0 {
                        Text("\(counts.needsYou)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(palette.warning.opacity(0.14), in: Capsule())
                    }
                }

                Spacer(minLength: 4)

                if let onOpenSettings {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Personal Agent Settings"))
                }

                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Close Briefing"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            OrbitMacHairline()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 10) {
                    // Section 1: Away Banner
                    OrbitPersonalAgentAwayBanner(
                        store: store,
                        preferences: preferences,
                        activityEntries: filteredActivity
                    )

                    // Section 2: Needs You (Safety-Gated Allow / Deny + PA Recommendation + Batch Low-Risk)
                    briefingSection(
                        id: .needsYou,
                        title: OrbitL10n.tr("Needs You"),
                        count: decisions.count,
                        accent: decisions.isEmpty ? nil : palette.warning,
                        palette: palette,
                        headerTrailing: {
                            if lowRiskBatchTotal > 0 {
                                Button {
                                    Task { @MainActor in
                                        await approveLowRiskBatch(lowRiskBatchByHost)
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if isApprovingLowRiskBatch {
                                            ProgressView().controlSize(.mini)
                                        }
                                        Text(OrbitL10n.fmt("Approve %d Low-Risk", lowRiskBatchTotal))
                                            .font(.system(size: 10.5, weight: .semibold))
                                    }
                                    .foregroundStyle(palette.direct)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(palette.direct.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(isApprovingLowRiskBatch)
                            }
                        }
                    ) {
                        if decisions.isEmpty {
                            quietEmptyRow(OrbitL10n.tr("Nothing needs your decision right now"), palette: palette)
                        } else {
                            VStack(spacing: 6) {
                                ForEach(decisions, id: \.key) { decision in
                                    OrbitBriefingDecisionCard(
                                        decision: decision,
                                        avatarAsset: avatarsByAgentId[decision.agentId],
                                        palette: palette,
                                        onApprove: { token in
                                            guard let reqId = decision.requestId, !reqId.isEmpty else { return }
                                            store.resolveApproval(
                                                hostId: decision.hostId,
                                                agentId: decision.agentId,
                                                requestId: reqId,
                                                decision: token
                                            )
                                        },
                                        onDeny: { token in
                                            guard let reqId = decision.requestId, !reqId.isEmpty else { return }
                                            store.resolveApproval(
                                                hostId: decision.hostId,
                                                agentId: decision.agentId,
                                                requestId: reqId,
                                                decision: token
                                            )
                                        },
                                        onOpen: {
                                            store.selectSession(hostId: decision.hostId, agentId: decision.agentId)
                                        }
                                    )
                                }
                            }
                        }
                    }

                    // Section 3: In Progress (Live-Reconciled Missions & Workers)
                    let allRunning = partitioned.runningMissionWorkers + partitioned.runningOtherWorkers
                    briefingSection(
                        id: .inProgress,
                        title: OrbitL10n.tr("In Progress"),
                        count: allRunning.count,
                        accent: allRunning.isEmpty ? nil : palette.direct,
                        palette: palette
                    ) {
                        if allRunning.isEmpty {
                            quietEmptyRow(OrbitL10n.tr("No active workers running"), palette: palette)
                        } else {
                            let visible = showAllInProgress ? allRunning : Array(allRunning.prefix(6))
                            VStack(spacing: 4) {
                                ForEach(visible) { item in
                                    let meta = workerMetaByKey[item.key]
                                    let card = liveIndex.cardsByKey[item.key]
                                    OrbitBriefingWorkerRow(
                                        item: item,
                                        avatarAsset: avatarsByAgentId[item.worker.agentId],
                                        provider: card?.provider ?? meta?.provider ?? .claudeCode,
                                        model: card?.model,
                                        stepPreview: meta?.stepPreview ?? card?.statusLabel ?? "",
                                        palette: palette,
                                        reduceMotion: reduceMotion,
                                        onOpen: {
                                            store.selectSession(
                                                hostId: item.worker.hostId,
                                                agentId: item.worker.agentId
                                            )
                                        },
                                        onArchive: nil,
                                        onHarvest: nil
                                    )
                                }
                                if allRunning.count > 6 {
                                    showMoreButton(
                                        expanded: showAllInProgress,
                                        hiddenCount: allRunning.count - 6,
                                        palette: palette
                                    ) {
                                        showAllInProgress.toggle()
                                    }
                                }
                            }
                        }
                    }

                    // Section 4: Waiting (Timers, Goals & Monitors with Gated 1s Countdown)
                    let waitingTotal = waitingItems.count + activeMonitors.count
                    if waitingTotal > 0 {
                        briefingSection(
                            id: .waiting,
                            title: OrbitL10n.tr("Waiting"),
                            count: waitingTotal,
                            accent: palette.accentSky,
                            palette: palette
                        ) {
                            if hasLiveWaitingCountdown && OrbitMacAppVisibilityState.shared.isVisible,
                               let maxDueAtMs = waitingItems.compactMap(\.dueAtMs).filter({ $0 > nowSnapshotMs }).max() {
                                let endDate = Date(timeIntervalSince1970: Double(maxDueAtMs) / 1_000.0).addingTimeInterval(1.0)
                                TimelineView(OrbitBoundedCountdownSchedule(endDate: endDate)) { context in
                                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                                    waitingListBody(
                                        waitingItems: waitingItems,
                                        activeMonitors: activeMonitors,
                                        nowMs: nowMs,
                                        palette: palette
                                    )
                                }
                            } else {
                                waitingListBody(
                                    waitingItems: waitingItems,
                                    activeMonitors: activeMonitors,
                                    nowMs: nowSnapshotMs,
                                    palette: palette
                                )
                            }
                        }
                    }

                    // Section 5: Completed (Lineage + Archive & Harvest / Reclaim)
                    if !partitioned.completedWorkers.isEmpty {
                        briefingSection(
                            id: .completed,
                            title: OrbitL10n.tr("Completed"),
                            count: partitioned.completedWorkers.count,
                            accent: nil,
                            palette: palette,
                            headerTrailing: {
                                if !partitioned.archivableCompletedWorkers.isEmpty {
                                    Button {
                                        Task { @MainActor in
                                            await archiveDoneBatch(
                                                workers: partitioned.archivableCompletedWorkers,
                                                cardsByKey: liveIndex.cardsByKey
                                            )
                                        }
                                    } label: {
                                        Text(OrbitL10n.tr("Archive Done"))
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isArchivingDoneBatch)
                                }
                            }
                        ) {
                            let visible = showAllCompleted
                                ? partitioned.completedWorkers
                                : Array(partitioned.completedWorkers.prefix(5))
                            VStack(spacing: 4) {
                                ForEach(visible) { item in
                                    let meta = workerMetaByKey[item.key]
                                    let card = liveIndex.cardsByKey[item.key]
                                    let isTopLevel = card?.parentAgentId == nil
                                    OrbitBriefingWorkerRow(
                                        item: item,
                                        avatarAsset: avatarsByAgentId[item.worker.agentId],
                                        provider: card?.provider ?? meta?.provider ?? .claudeCode,
                                        model: card?.model,
                                        stepPreview: meta?.stepPreview ?? "",
                                        palette: palette,
                                        reduceMotion: reduceMotion,
                                        onOpen: {
                                            store.selectSession(
                                                hostId: item.worker.hostId,
                                                agentId: item.worker.agentId
                                            )
                                        },
                                        onArchive: item.archivable ? {
                                            store.archiveConversation(
                                                hostId: item.worker.hostId,
                                                agentId: item.worker.agentId
                                            )
                                        } : nil,
                                        onHarvest: (item.archivable && isTopLevel) ? {
                                            store.reclaimConversation(
                                                hostId: item.worker.hostId,
                                                agentId: item.worker.agentId
                                            )
                                        } : nil
                                    )
                                }
                                if partitioned.completedWorkers.count > 5 {
                                    showMoreButton(
                                        expanded: showAllCompleted,
                                        hiddenCount: partitioned.completedWorkers.count - 5,
                                        palette: palette
                                    ) {
                                        showAllCompleted.toggle()
                                    }
                                }
                            }
                        }
                    }

                    // Section 6a: Handled For You (Chronological PA Autonomous Activity Feed)
                    briefingSection(
                        id: .handledForYou,
                        title: OrbitL10n.tr("Handled For You"),
                        count: filteredActivity.count,
                        accent: nil,
                        palette: palette
                    ) {
                        if activityController.isLoading(for: activeActivityHostId) && filteredActivity.isEmpty {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text(OrbitL10n.tr("Loading router activity…"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        } else if let activityError = activityController.errorMessage(for: activeActivityHostId),
                                  filteredActivity.isEmpty
                        {
                            HStack(spacing: 6) {
                                Text(activityError)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.danger)
                                    .lineLimit(2)
                                Spacer()
                                Button(OrbitL10n.tr("Retry")) {
                                    Task { @MainActor in
                                        await triggerActivityRefresh(force: true)
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        } else if filteredActivity.isEmpty {
                            quietEmptyRow(OrbitL10n.tr("No autonomous actions recorded yet"), palette: palette)
                        } else {
                            let visible = showAllActivity ? filteredActivity : Array(filteredActivity.prefix(5))
                            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                            VStack(spacing: 4) {
                                ForEach(visible, id: \.seq) { entry in
                                    OrbitBriefingActivityRow(
                                        entry: entry,
                                        nowMs: nowMs,
                                        isExpanded: expandedActivitySeqs.contains(entry.seq),
                                        palette: palette,
                                        onToggleExpand: {
                                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                                if expandedActivitySeqs.contains(entry.seq) {
                                                    expandedActivitySeqs.remove(entry.seq)
                                                } else {
                                                    expandedActivitySeqs.insert(entry.seq)
                                                }
                                            }
                                        },
                                        onOpenSession: {
                                            if let aid = entry.agentId, !aid.isEmpty {
                                                let hid = entry.hostId ?? activeActivityHostId ?? ""
                                                if !hid.isEmpty {
                                                    store.selectSession(hostId: hid, agentId: aid)
                                                }
                                            }
                                        }
                                    )
                                }
                                if filteredActivity.count > 5 {
                                    showMoreButton(
                                        expanded: showAllActivity,
                                        hiddenCount: filteredActivity.count - 5,
                                        palette: palette
                                    ) {
                                        showAllActivity.toggle()
                                    }
                                }
                            }
                        }
                    }

                    // Section 6b: Fleet Hosts Strip
                    if !briefingHosts.isEmpty {
                        briefingSection(
                            id: .hosts,
                            title: OrbitL10n.tr("Fleet Hosts"),
                            count: briefingHosts.count,
                            accent: nil,
                            palette: palette
                        ) {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 118), spacing: 6)],
                                alignment: .leading,
                                spacing: 6
                            ) {
                                ForEach(briefingHosts, id: \.hostId) { host in
                                    Button {
                                        onOpenSettings?()
                                    } label: {
                                        HStack(spacing: 5) {
                                            Circle()
                                                .fill(host.online ? palette.direct : palette.fgMuted)
                                                .frame(width: 6, height: 6)
                                            Text(host.name)
                                                .font(.system(size: 11, weight: host.isPersonalAgentHost ? .semibold : .medium))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                            if host.isPersonalAgentHost {
                                                Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                                                    .font(.system(size: 9.5, weight: .semibold))
                                                    .foregroundStyle(palette.direct)
                                            }
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(
                                            host.isPersonalAgentHost ? palette.direct.opacity(0.09) : palette.subtleFill,
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .strokeBorder(
                                                    host.isPersonalAgentHost ? palette.direct.opacity(0.30) : palette.hairline,
                                                    lineWidth: 0.5
                                                )
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .help(
                                        host.isPersonalAgentHost
                                            ? OrbitL10n.fmt("%@ · Personal Agent Host", host.name)
                                            : host.name
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
        }
        .frame(width: Self.railWidth)
        .orbitLiquidGlassSurface(cornerRadius: 14, interactive: false)
        .environment(\.orbitPalette, palette)
        .task(id: activityTriggerSignature) {
            await triggerActivityRefresh(force: false)
        }
    }

    @ViewBuilder
    private func waitingListBody(
        waitingItems: [FfiBriefingWaitItem],
        activeMonitors: [(hostId: String, monitor: FfiMonitorWatchRecord)],
        nowMs: Int64,
        palette: OrbitPalette
    ) -> some View {
        VStack(spacing: 5) {
            ForEach(waitingItems, id: \.key) { item in
                let liveTimer = resolveLiveTimer(for: item)
                let liveGoal = resolveLiveGoal(for: item)

                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: waitIconName(for: item.kind))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(item.kind == .timer ? palette.accentSky : palette.fgSecondary)
                        .frame(width: 14, height: 16)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(item.title.isEmpty ? item.agentId : item.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let dueAtMs = item.dueAtMs, dueAtMs > 0 {
                                let countdown = OrbitMacStageOverviewLogic.formatTimerCountdown(
                                    fireAtMs: UInt64(max(0, dueAtMs)),
                                    nowMs: nowMs
                                )
                                Text(countdown)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.accentSky)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(palette.accentSky.opacity(0.11), in: Capsule())
                            }
                        }
                        if !item.detail.isEmpty {
                            Text(item.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(2)
                        }

                        // Quick inline controls for live timers or goals
                        if let liveTimer {
                            HStack(spacing: 6) {
                                miniActionButton(OrbitL10n.tr("Fire Now"), icon: "play.fill", palette: palette) {
                                    Task { @MainActor in
                                        await store.fireConditionalTimerNow(
                                            hostId: item.hostId,
                                            timerId: liveTimer.timerId
                                        )
                                    }
                                }
                                miniActionButton(OrbitL10n.tr("Cancel"), icon: "xmark", tint: palette.danger, palette: palette) {
                                    Task { @MainActor in
                                        await store.cancelConditionalTimer(
                                            hostId: item.hostId,
                                            timerId: liveTimer.timerId
                                        )
                                    }
                                }
                            }
                            .padding(.top, 2)
                        } else if let liveGoal {
                            let isPaused = liveGoal.status == .paused
                            HStack(spacing: 6) {
                                miniActionButton(
                                    isPaused ? OrbitL10n.tr("Resume") : OrbitL10n.tr("Pause"),
                                    icon: isPaused ? "play.fill" : "pause.fill",
                                    palette: palette
                                ) {
                                    Task { @MainActor in
                                        await store.controlGoalRun(
                                            hostId: item.hostId,
                                            goalId: liveGoal.goalId,
                                            action: isPaused ? .resume : .pause
                                        )
                                    }
                                }
                                if !item.agentId.isEmpty {
                                    miniActionButton(OrbitL10n.tr("Open"), icon: "arrow.up.right", palette: palette) {
                                        store.selectSession(hostId: item.hostId, agentId: item.agentId)
                                    }
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture {
                    if !item.agentId.isEmpty {
                        store.selectSession(hostId: item.hostId, agentId: item.agentId)
                    }
                }
            }

            ForEach(activeMonitors, id: \.monitor.monitorId) { entry in
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.direct)
                        .frame(width: 14, height: 16)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.monitor.name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Text(OrbitBriefingBridgeHelpers.monitorKindLabel(entry.monitor.kind))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            miniActionButton(OrbitL10n.tr("Stop"), icon: "stop.fill", tint: palette.danger, palette: palette) {
                                Task { @MainActor in
                                    await stopMonitorWatch(hostId: entry.hostId, monitorId: entry.monitor.monitorId)
                                }
                            }
                            if !entry.monitor.agentId.isEmpty {
                                miniActionButton(OrbitL10n.tr("Open"), icon: "arrow.up.right", palette: palette) {
                                    store.selectSession(hostId: entry.hostId, agentId: entry.monitor.agentId)
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private func briefingSection<Content: View, Trailing: View>(
        id: BriefingSectionID,
        title: String,
        count: Int,
        accent: Color?,
        palette: OrbitPalette,
        @ViewBuilder headerTrailing: () -> Trailing = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        let isCollapsed = collapsedSections.contains(id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Button {
                    if isCollapsed {
                        collapsedSections.remove(id)
                    } else {
                        collapsedSections.insert(id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isCollapsed)
                            .frame(width: 10)
                        Text(title.uppercased())
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.55)
                            .foregroundStyle(accent ?? palette.fgMuted)
                        Text("\(count)")
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgFaint)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)
                headerTrailing()
            }
            .padding(.horizontal, 2)

            OrbitMacCollapsibleRegion(isExpanded: !isCollapsed) {
                content()
                    .padding(.top, 6)
            }
        }
    }

    @ViewBuilder
    private func quietEmptyRow(_ message: String, palette: OrbitPalette) -> some View {
        Text(message)
            .font(.system(size: 11.5))
            .foregroundStyle(palette.fgFaint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
    }

    @ViewBuilder
    private func showMoreButton(
        expanded: Bool,
        hiddenCount: Int,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(expanded ? OrbitL10n.tr("Show less") : OrbitL10n.fmt("Show %d more", hiddenCount))
                    .font(.system(size: 11, weight: .medium))
                Spacer()
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(palette.fgMuted)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func miniActionButton(
        _ title: String,
        icon: String,
        tint: Color? = nil,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(tint ?? palette.fgSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private func waitIconName(for kind: FfiBriefingWaitKind) -> String {
        switch kind {
        case .timer: return "alarm"
        case .goal: return "target"
        case .background: return "hourglass"
        }
    }

    private func resolveLiveTimer(for item: FfiBriefingWaitItem) -> FfiConditionalTimerRecord? {
        guard item.kind == .timer,
              let detail = store.fleet.hostDetailsById[item.hostId]
        else {
            return nil
        }
        return detail.conditionalTimers.first {
            "timer:\(item.hostId):\($0.timerId)" == item.key && $0.state == .armed
        } ?? detail.conditionalTimers.first {
            $0.agentId == item.agentId && $0.state == .armed
        }
    }

    private func resolveLiveGoal(for item: FfiBriefingWaitItem) -> FfiGoalRunRecord? {
        guard item.kind == .goal,
              let detail = store.fleet.hostDetailsById[item.hostId]
        else {
            return nil
        }
        return detail.goalRuns.first {
            "goal:\(item.hostId):\($0.goalId)" == item.key
                && ($0.status == .running || $0.status == .verifying || $0.status == .paused)
        } ?? detail.goalRuns.first {
            $0.agentId == item.agentId
                && ($0.status == .running || $0.status == .verifying || $0.status == .paused)
        }
    }

    private func computeLowRiskBatchByHost(
        decisions: [FfiBriefingDecision]
    ) -> [String: [FfiPermissionRequestId]] {
        var byHost: [String: [FfiPermissionRequestId]] = [:]
        for decision in decisions {
            guard decision.kind == .permission,
                  decision.batchEligible,
                  !decision.humanOnly,
                  let reqId = decision.requestId,
                  !reqId.isEmpty
            else {
                continue
            }
            let policy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
                permissionRequestId: reqId,
                isPlanApproval: false,
                humanOnly: decision.humanOnly,
                riskLevelString: decision.riskLevel
            )
            guard policy.permitsInlineApproval else { continue }
            let risk = (decision.riskLevel ?? "low").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard risk == "low" || risk.isEmpty else { continue }
            byHost[decision.hostId, default: []].append(
                FfiPermissionRequestId(agentId: decision.agentId, permissionRequestId: reqId)
            )
        }
        return byHost
    }

    private func approveLowRiskBatch(_ byHost: [String: [FfiPermissionRequestId]]) async {
        guard !isApprovingLowRiskBatch, !byHost.isEmpty else { return }
        isApprovingLowRiskBatch = true
        defer { isApprovingLowRiskBatch = false }
        for (hostId, items) in byHost where !items.isEmpty {
            await store.resolvePermissionsBatchSafe(hostId: hostId, items: items, decision: "allow")
        }
        await store.refreshPersonalAgentBriefing(openIfDiscovered: false)
    }

    private func archiveDoneBatch(
        workers: [OrbitPartitionedBriefingWorker],
        cardsByKey: [String: FfiAgentCard]
    ) async {
        guard !isArchivingDoneBatch, !workers.isEmpty else { return }
        isArchivingDoneBatch = true
        defer { isArchivingDoneBatch = false }
        for item in workers {
            let isTopLevel = cardsByKey[item.key]?.parentAgentId == nil
            if isTopLevel {
                store.reclaimConversation(hostId: item.worker.hostId, agentId: item.worker.agentId)
            } else {
                store.archiveConversation(hostId: item.worker.hostId, agentId: item.worker.agentId)
            }
        }
    }

    private func stopMonitorWatch(hostId: String, monitorId: String) async {
        guard let core = store.session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.stopMonitorWatch(hostId: hostId, monitorId: monitorId)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Stopped monitor watch"), style: .info)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func triggerActivityRefresh(force: Bool) async {
        guard let hostId = activeActivityHostId,
              !hostId.isEmpty,
              let core = store.session?.core
        else {
            return
        }
        let epoch = OrbitPersonalAgentActivityController.hostEpoch(for: store.fleet.hostDetailsById[hostId])
        await activityController.refresh(hostId: hostId, hostEpoch: epoch, core: core, force: force)
    }
}

// MARK: - Briefing Sub-Row Views

private struct OrbitBriefingDecisionCard: View {
    let decision: FfiBriefingDecision
    let avatarAsset: OrbitSubagentAvatarAsset?
    let palette: OrbitPalette
    let onApprove: (String) -> Void
    let onDeny: (String) -> Void
    let onOpen: () -> Void

    var body: some View {
        let isPlan = decision.kind == .plan
        let policy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
            permissionRequestId: decision.requestId,
            isPlanApproval: isPlan,
            humanOnly: decision.humanOnly,
            riskLevelString: decision.riskLevel
        )
        let canInlineApproveDeny: Bool = {
            guard decision.kind == .permission,
                  case .inlineApproveDeny = policy
            else {
                return false
            }
            return true
        }()
        let riskLower = (decision.riskLevel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isHighRisk = riskLower == "high" || riskLower == "critical"
        let elapsed = OrbitPersonalAgentBriefingModel.formatBriefingElapsed(
            timestampMs: decision.updatedAtMs,
            nowMs: Int64(Date().timeIntervalSince1970 * 1_000)
        )

        VStack(alignment: .leading, spacing: 6) {
            // Top Header
            HStack(alignment: .center, spacing: 7) {
                OrbitSubagentAvatarView(
                    seed: decision.agentId,
                    size: 20,
                    assetOverride: avatarAsset,
                    status: decision.kind == .error ? .failed : .awaitingPermission,
                    showStatusBadge: decision.kind == .error
                )
                Text(decision.agentTitle.isEmpty ? decision.agentId : decision.agentTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !elapsed.isEmpty {
                    Text(elapsed)
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgFaint)
                }
            }

            // Summary
            if !decision.summary.isEmpty {
                Text(decision.summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Risk / Human-Only / Kind Chips
            HStack(spacing: 5) {
                Text(kindBadgeLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())

                if !riskLower.isEmpty {
                    let riskColor: Color = isHighRisk ? palette.danger : (riskLower == "medium" ? palette.warning : palette.direct)
                    Text(riskLower.capitalized)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(riskColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(riskColor.opacity(0.12), in: Capsule())
                }

                if decision.humanOnly {
                    Text(OrbitL10n.tr("Human Only"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.warning.opacity(0.12), in: Capsule())
                }
            }

            // PA Router Recommendation Badge
            if let rec = decision.routerRecommendation {
                let recAllow = rec.decision.lowercased().contains("allow")
                let recColor = recAllow ? palette.direct : palette.danger
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(
                            recAllow
                                ? OrbitL10n.tr("PA recommends Allow")
                                : OrbitL10n.tr("PA recommends Deny")
                        )
                        .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(recColor)

                    if !rec.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(rec.reason)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(recColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(recColor.opacity(0.24), lineWidth: 0.5)
                )
            }

            // Safety-Gated Action Row
            HStack(spacing: 6) {
                if canInlineApproveDeny, case let .inlineApproveDeny(allowToken, denyToken) = policy {
                    Button {
                        onApprove(allowToken)
                    } label: {
                        Text(OrbitL10n.tr("Allow"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.onPrimary)
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(palette.primary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        onDeny(denyToken)
                    } label: {
                        Text(OrbitL10n.tr("Deny"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                            .background(palette.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    Button(action: onOpen) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Open Session"))
                } else {
                    Button(action: onOpen) {
                        HStack(spacing: 4) {
                            Image(systemName: "eye")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(OrbitL10n.tr("Open to Review"))
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(palette.fgPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
        .padding(9)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    (isHighRisk ? palette.danger : palette.warning).opacity(0.32),
                    lineWidth: 0.5
                )
        )
    }

    private var kindBadgeLabel: String {
        switch decision.kind {
        case .plan: return OrbitL10n.tr("Plan Review")
        case .permission: return OrbitL10n.tr("Permission")
        case .awaiting: return OrbitL10n.tr("Question")
        case .error: return OrbitL10n.tr("Error")
        }
    }
}

private struct OrbitBriefingWorkerRow: View {
    let item: OrbitPartitionedBriefingWorker
    let avatarAsset: OrbitSubagentAvatarAsset?
    let provider: FfiProviderKind
    let model: String?
    let stepPreview: String
    let palette: OrbitPalette
    let reduceMotion: Bool
    let onOpen: () -> Void
    let onArchive: (() -> Void)?
    let onHarvest: (() -> Void)?

    @State private var isHovered: Bool = false

    private var avatarStatus: OrbitSubagentAvatarStatus {
        switch item.status {
        case .running: return .running
        case .awaitingPermission: return .awaitingPermission
        case .completed: return .completed
        case .failed: return .failed
        case .canceled: return .canceled
        case .idle: return .idle
        }
    }

    var body: some View {
        let indent = CGFloat(min(item.indentLevel, 2)) * 12
        let avatarSize: CGFloat = item.indentLevel > 0 ? 20 : 24
        let status = avatarStatus

        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 8) {
                OrbitSubagentAvatarView(
                    seed: item.worker.agentId,
                    size: avatarSize,
                    assetOverride: avatarAsset,
                    status: status,
                    showStatusBadge: !status.isActive
                )

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(item.worker.title.isEmpty ? item.worker.agentId : item.worker.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        OrbitProviderIcon(provider: provider, size: 11)
                        if let lineage = item.lineage, !lineage.isEmpty {
                            Text(lineage)
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        } else if !stepPreview.isEmpty {
                            Text(stepPreview)
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        } else if let model, !model.isEmpty {
                            Text(model)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(palette.fgFaint)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 4)

                if onArchive != nil || onHarvest != nil {
                    HStack(spacing: 4) {
                        if let onHarvest {
                            Button(action: onHarvest) {
                                Image(systemName: "tray.and.arrow.down")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(palette.direct)
                                    .frame(width: 22, height: 22)
                                    .background(palette.direct.opacity(0.10), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Harvest to Workspace Board & Archive"))
                        }
                        if let onArchive {
                            Button(action: onArchive) {
                                Image(systemName: "archivebox")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 22, height: 22)
                                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Archive"))
                        }
                    }
                }
            }
        }
        .padding(.leading, 8 + indent)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background(
            isHovered ? palette.subtleFill : Color.clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: onOpen)
        .help(item.lineage ?? item.worker.title)
    }
}

private struct OrbitBriefingPulseDot: View {
    let color: Color
    let reduceMotion: Bool

    @State private var isPulsing: Bool = false

    private var shouldAnimate: Bool {
        !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
    }

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .fill(color.opacity(isPulsing ? 0.0 : 0.35))
                    .frame(width: isPulsing ? 12 : 6, height: isPulsing ? 12 : 6)
            }
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
        }
        .frame(width: 12, height: 12)
        .onAppear {
            syncAnimation(active: shouldAnimate)
        }
        .onChange(of: shouldAnimate) { _, active in
            syncAnimation(active: active)
        }
        .onDisappear {
            isPulsing = false
        }
    }

    private func syncAnimation(active: Bool) {
        if active {
            isPulsing = false
            withAnimation(.easeOut(duration: 1.3).repeatForever(autoreverses: false)) {
                isPulsing = true
            }
        } else {
            withAnimation(nil) {
                isPulsing = false
            }
        }
    }
}

private struct OrbitBriefingActivityRow: View {
    let entry: FfiPersonalAgentActivityEntry
    let nowMs: Int64
    let isExpanded: Bool
    let palette: OrbitPalette
    let onToggleExpand: () -> Void
    let onOpenSession: () -> Void

    var body: some View {
        let lowerDecision = entry.decision.lowercased()
        let decisionColor: Color = lowerDecision.contains("allow")
            ? palette.direct
            : (lowerDecision.contains("deny") ? palette.danger : palette.fgSecondary)
        let elapsed = OrbitPersonalAgentBriefingModel.formatBriefingElapsed(
            timestampMs: entry.timestampMs,
            nowMs: nowMs
        )

        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggleExpand) {
                HStack(alignment: .center, spacing: 6) {
                    Text(entry.decision.capitalized)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(decisionColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(decisionColor.opacity(0.11), in: Capsule())

                    Text(entry.summary.isEmpty ? entry.agentTitle : entry.summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if !elapsed.isEmpty {
                        Text(elapsed)
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            OrbitMacCollapsibleRegion(isExpanded: isExpanded) {
                VStack(alignment: .leading, spacing: 4) {
                    if !entry.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(entry.reason)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        Text(entry.agentTitle.isEmpty ? entry.actor : entry.agentTitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                        Spacer()
                        if let aid = entry.agentId, !aid.isEmpty {
                            Button(OrbitL10n.tr("Open"), action: onOpenSession)
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(palette.subtleFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct OrbitBoundedCountdownSchedule: TimelineSchedule {
    let endDate: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        let interval: TimeInterval = (mode == .lowFrequency) ? 60.0 : 1.0
        return Entries(startDate: startDate, endDate: endDate, interval: interval)
    }

    struct Entries: Sequence, IteratorProtocol {
        private var nextDate: Date
        private let endDate: Date
        private let interval: TimeInterval
        private var finished: Bool = false

        init(startDate: Date, endDate: Date, interval: TimeInterval) {
            self.nextDate = startDate
            self.endDate = endDate
            self.interval = interval
        }

        mutating func next() -> Date? {
            guard !finished else { return nil }
            let current = nextDate
            if current >= endDate {
                finished = true
                return current
            }
            nextDate = Swift.min(endDate, current.addingTimeInterval(interval))
            return current
        }
    }
}
