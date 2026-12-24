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

struct OrbitPersonalRouterConfigPayload: Codable, Sendable {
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

struct OrbitPersonalRouterStatusResponse: Decodable, Sendable {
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

enum OrbitBriefingBridgeHelpers {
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
        case .dsh: return "dsh"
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
        case "dsh", "deepseek": return "DSH"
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
        case "dsh", "deepseek": return .dsh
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
