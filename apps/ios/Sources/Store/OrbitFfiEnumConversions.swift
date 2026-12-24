import Foundation

// MARK: - Core Enum Conversions (Ffi* <-> M2-Core Protocol Enums)

extension FfiProviderKind {
    public var coreProviderKind: ProviderKind {
        switch self {
        case .antigravity: return .antigravity
        case .codex: return .codex
        case .claudeCode: return .claudeCode
        case .openCode: return .openCode
        case .geminiCli: return .geminiCli
        case .cursorAgent: return .cursorAgent
        case .copilot: return .copilot
        case .goose: return .goose
        case .pi: return .pi
        case .kimi: return .kimi
        case .cline: return .cline
        case .mistralVibe: return .mistralVibe
        case .augment: return .augment
        case .dsh: return .dsh
        case .acp: return .acp
        }
    }
}

extension ProviderKind {
    public var ffiProviderKind: FfiProviderKind {
        switch self {
        case .antigravity: return .antigravity
        case .codex: return .codex
        case .claudeCode: return .claudeCode
        case .openCode: return .openCode
        case .geminiCli: return .geminiCli
        case .cursorAgent: return .cursorAgent
        case .copilot: return .copilot
        case .goose: return .goose
        case .pi: return .pi
        case .kimi: return .kimi
        case .cline: return .cline
        case .mistralVibe: return .mistralVibe
        case .augment: return .augment
        case .dsh: return .dsh
        case .acp: return .acp
        }
    }
}

extension FfiSessionMode {
    public var coreSessionMode: SessionMode {
        switch self {
        case .default: return .default
        case .auto: return .auto
        case .plan: return .plan
        case .acceptEdits: return .acceptEdits
        case .fullAccess: return .fullAccess
        case let .custom(name): return .custom(name)
        }
    }
}

extension FfiReasoningEffort {
    public var coreReasoningEffort: ReasoningEffort {
        switch self {
        case .off: return .off
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        case .max: return .max
        case .ultra: return .ultra
        }
    }
}

extension FfiPushPreferences {
    public var asPushPreferences: PushPreferences {
        PushPreferences(
            enabled: enabled,
            notifyPermissionRequired: notifyPermissionRequired,
            notifyTurnCompleted: notifyTurnCompleted,
            notifyAgentError: notifyAgentError,
            notifyGoalFinished: notifyGoalFinished,
            notifyTimerFired: notifyTimerFired,
            includeMessagePreview: includeMessagePreview,
            quietHoursEnabled: quietHoursEnabled,
            quietStartHour: quietStartHour,
            quietEndHour: quietEndHour,
            pushGatewayUrl: pushGatewayUrl,
            hasGatewayAuthToken: hasGatewayAuthToken
        )
    }
}

// MARK: - Global Overview Pending Decision Item

public struct OrbitGlobalPendingDecision: Identifiable, Equatable, Sendable {
    public let id: String
    public let hostId: String
    public let hostName: String
    public let agentId: String
    public let agentTitle: String
    public let requestId: String
    public let title: String
    public let commandOrPath: String
    public let toolName: String?
    public let argumentsJson: String?
    public let allowedDecisions: [String]
    public let isPlanApproval: Bool
    public let isQuestion: Bool
    public let riskLevel: OrbitPermissionRiskLevel

    public var isSafeForBatchAllow: Bool {
        !isQuestion && !isPlanApproval && (riskLevel == .low || riskLevel == .medium)
            && OrbitBatchApprovalLogic.permitsSingleAllowDecision(allowedDecisions)
    }
}

struct OrbitDecisionSessionKey: Hashable, Sendable {
    let hostId: String
    let agentId: String
}

struct OrbitDecisionTarget: Equatable, Sendable {
    struct Version: Equatable, Sendable {
        let updatedAtRfc3339: String
        let isAwaitingPermission: Bool
    }
    let version: Version
    let hostName: String
    let title: String
}

struct OrbitBackgroundDecisionEntry: Sendable {
    let target: OrbitDecisionTarget
    let items: [OrbitGlobalPendingDecision]

    func withUpdatedLabels(_ next: OrbitDecisionTarget) -> Self {
        guard next != target else { return self }
        return Self(target: next, items: items.map { item in
            OrbitGlobalPendingDecision(
                id: item.id, hostId: item.hostId, hostName: next.hostName, agentId: item.agentId,
                agentTitle: next.title, requestId: item.requestId, title: item.title, commandOrPath: item.commandOrPath,
                toolName: item.toolName, argumentsJson: item.argumentsJson, allowedDecisions: item.allowedDecisions,
                isPlanApproval: item.isPlanApproval, isQuestion: item.isQuestion, riskLevel: item.riskLevel
            )
        })
    }
}

// UniFFI emits these conformances on Swift 6 and newer. These snapshots are
// value-only records, including the nested fields carried between queues.
#if compiler(<6)
extension FfiFleetSidebar: @unchecked Sendable {}
extension FfiFleetSidebarRequest: @unchecked Sendable {}
extension FfiHostCard: @unchecked Sendable {}
extension FfiHostDetail: @unchecked Sendable {}
extension FfiSidebarConversation: @unchecked Sendable {}
extension FfiSidebarProjectGroup: @unchecked Sendable {}
extension FfiSidebarWorkspaceGroup: @unchecked Sendable {}
extension FfiWorkspaceOrganizeStatus: @unchecked Sendable {}
extension FfiWorkspaceSummary: @unchecked Sendable {}
#endif
