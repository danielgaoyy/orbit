import Foundation
import OrbitCoreFFI

// MARK: - Shared Identifiable Conformances for UniFFI Records (iOS & macOS)

// Both `OrbitCoreFFI` and `OrbitAppleCore` belong to the `OrbitAppleKit` package,
// so plain `Identifiable` conformances are package-owned with zero `@retroactive` warnings.

extension FfiLaunchpadProject: Identifiable {}

extension FfiSidebarConversation: Identifiable {
    public var id: String { "\(hostId)::\(agent.agentId)" }
}

extension FfiSidebarProjectGroup: Identifiable {}

extension FfiSidebarWorkspaceGroup: Identifiable {
    public var id: String { workspaceId }
}

extension FfiScheduleSpec: Identifiable {
    public var id: String { scheduleId }
}

extension FfiScheduleRunRecord: Identifiable {
    public var id: String { runId }
}

extension FfiWorkspaceEvent: Identifiable {
    public var id: String { "\(workspaceId)::\(seq)" }
}

extension FfiProviderSubagentDescriptor: Identifiable {
    public var id: String { subagentId }
}

extension FfiNestedGitRepo: Identifiable {
    public var id: String { path }
}

extension FfiSlashCommand: Identifiable {}

extension FfiMentionCandidate: Identifiable {
    public var id: String { key }
}
