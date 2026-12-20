import Foundation

// MARK: - Task Routing Model (`apps/desktop/src/components/settings/task-routing-model.ts`)

public enum OrbitCanonicalTaskRole: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case architecture
    case coding
    case debug
    case qaVerify = "qa_verify"
    case uiDesign = "ui_design"
    case research
    case writing
    case proofread
    case frontier
    case quick
}

public enum OrbitTaskRoutingPreset: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case autoZeroConfig = "auto_zero_config"
    case qualityFirst = "quality_first"
    case costSaver = "cost_saver"
    case custom
}

public enum OrbitTaskRoutingTier: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case orchestrator
    case executor
}

public struct OrbitModelRouteOverride: Codable, Equatable, Hashable, Sendable {
    public let provider: String
    public let model: String?
    public let effort: OrbitReasoningEffort?

    public init(provider: String, model: String? = nil, effort: OrbitReasoningEffort? = nil) {
        self.provider = provider
        self.model = model
        self.effort = effort
    }
}

public struct OrbitTaskRoleRule: Codable, Equatable, Hashable, Sendable {
    public var role: String
    public var enabled: Bool
    public var preferredProviders: [String]
    public var preferredModels: [String]
    public var effort: OrbitReasoningEffort?
    public var mode: String
    public var preferDistinctFamily: Bool
    public var fanOut: Int
    public var fallbackToParent: Bool

    enum CodingKeys: String, CodingKey {
        case role
        case enabled
        case preferredProviders = "preferred_providers"
        case preferredModels = "preferred_models"
        case effort
        case mode
        case preferDistinctFamily = "prefer_distinct_family"
        case fanOut = "fan_out"
        case fallbackToParent = "fallback_to_parent"
    }

    public init(
        role: String,
        enabled: Bool = true,
        preferredProviders: [String] = [],
        preferredModels: [String] = [],
        effort: OrbitReasoningEffort? = nil,
        mode: String = "single",
        preferDistinctFamily: Bool = false,
        fanOut: Int = 1,
        fallbackToParent: Bool = true
    ) {
        self.role = role
        self.enabled = enabled
        self.preferredProviders = preferredProviders
        self.preferredModels = preferredModels
        self.effort = effort
        self.mode = mode
        self.preferDistinctFamily = preferDistinctFamily
        self.fanOut = fanOut
        self.fallbackToParent = fallbackToParent
    }
}

public struct OrbitEffectiveTaskRoute: Codable, Equatable, Hashable, Sendable {
    public let role: String
    public let mode: String
    public let effort: OrbitReasoningEffort?
    public let preferDistinctFamily: Bool
    public let fanOutCount: Int

    public init(
        role: String,
        mode: String = "single",
        effort: OrbitReasoningEffort? = nil,
        preferDistinctFamily: Bool = false,
        fanOutCount: Int = 1
    ) {
        self.role = role
        self.mode = mode
        self.effort = effort
        self.preferDistinctFamily = preferDistinctFamily
        self.fanOutCount = fanOutCount
    }
}

public struct OrbitTaskRoutingPolicy: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var preset: OrbitTaskRoutingPreset
    public var orchestratorModel: OrbitModelRouteOverride?
    public var executorModel: OrbitModelRouteOverride?
    public var roleRules: [OrbitTaskRoleRule]

    enum CodingKeys: String, CodingKey {
        case enabled
        case preset
        case orchestratorModel = "orchestrator_model"
        case executorModel = "executor_model"
        case roleRules = "role_rules"
    }

    public init(
        enabled: Bool = true,
        preset: OrbitTaskRoutingPreset = .autoZeroConfig,
        orchestratorModel: OrbitModelRouteOverride? = nil,
        executorModel: OrbitModelRouteOverride? = nil,
        roleRules: [OrbitTaskRoleRule] = []
    ) {
        self.enabled = enabled
        self.preset = preset
        self.orchestratorModel = orchestratorModel
        self.executorModel = executorModel
        self.roleRules = roleRules
    }
}

public enum OrbitTaskRoutingModel {
    public static let canonicalRoleSlugs: Set<String> = Set(OrbitCanonicalTaskRole.allCases.map(\.rawValue))

    public static func buildPresetPolicy(
        _ policy: OrbitTaskRoutingPolicy,
        preset: OrbitTaskRoutingPreset
    ) -> OrbitTaskRoutingPolicy {
        var next = policy
        next.preset = preset
        if preset != .custom {
            next.roleRules = policy.roleRules.filter { !canonicalRoleSlugs.contains($0.role) }
        }
        return next
    }

    public static func buildTierOverridePolicy(
        _ policy: OrbitTaskRoutingPolicy,
        tier: OrbitTaskRoutingTier,
        selection: OrbitModelRouteOverride?
    ) -> OrbitTaskRoutingPolicy {
        var next = policy
        switch tier {
        case .orchestrator: next.orchestratorModel = selection
        case .executor: next.executorModel = selection
        }
        return next
    }

    public static func resolveRoleExplicitOverride(
        _ policy: OrbitTaskRoutingPolicy,
        role: String
    ) -> OrbitModelRouteOverride? {
        guard policy.preset == .custom,
              let rule = policy.roleRules.first(where: { $0.role == role }),
              rule.preferredProviders.count == 1,
              let provider = rule.preferredProviders.first
        else {
            return nil
        }
        let rawModel = rule.preferredModels.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        return OrbitModelRouteOverride(
            provider: provider,
            model: (rawModel?.isEmpty == false) ? rawModel : nil,
            effort: rule.effort
        )
    }

    public static func countCustomRoleOverrides(_ policy: OrbitTaskRoutingPolicy) -> Int {
        guard policy.preset == .custom else { return 0 }
        return policy.roleRules.filter { rule in
            canonicalRoleSlugs.contains(rule.role)
                && (rule.preferredProviders.count == 1 || !rule.preferredModels.isEmpty)
        }.count
    }

    public static func hasCustomRoutingOverrides(_ policy: OrbitTaskRoutingPolicy) -> Bool {
        policy.orchestratorModel != nil
            || policy.executorModel != nil
            || policy.preset != .autoZeroConfig
            || !policy.enabled
            || countCustomRoleOverrides(policy) > 0
    }

    public static func buildResetPolicy(_ policy: OrbitTaskRoutingPolicy) -> OrbitTaskRoutingPolicy {
        OrbitTaskRoutingPolicy(
            enabled: true,
            preset: .autoZeroConfig,
            orchestratorModel: nil,
            executorModel: nil,
            roleRules: policy.roleRules.filter { !canonicalRoleSlugs.contains($0.role) }
        )
    }

    public static func buildRoleModelOverridePolicy(
        _ policy: OrbitTaskRoutingPolicy,
        route: OrbitEffectiveTaskRoute,
        selection: OrbitModelRouteOverride?
    ) -> OrbitTaskRoutingPolicy {
        var nextRules = policy.roleRules
        let preferredProviders = selection.map { [$0.provider] } ?? []
        let preferredModels = selection?.model.map { [$0] } ?? []
        let nextEffort = selection?.effort

        if let idx = nextRules.firstIndex(where: { $0.role == route.role }) {
            nextRules[idx].preferredProviders = preferredProviders
            nextRules[idx].preferredModels = preferredModels
            nextRules[idx].effort = nextEffort
        } else {
            nextRules.append(
                OrbitTaskRoleRule(
                    role: route.role,
                    enabled: true,
                    preferredProviders: preferredProviders,
                    preferredModels: preferredModels,
                    effort: nextEffort,
                    mode: route.mode,
                    preferDistinctFamily: route.preferDistinctFamily,
                    fanOut: route.fanOutCount,
                    fallbackToParent: true
                )
            )
        }
        var next = policy
        next.preset = .custom
        next.roleRules = nextRules
        return next
    }

    public static func buildRoleProviderOverridePolicy(
        _ policy: OrbitTaskRoutingPolicy,
        route: OrbitEffectiveTaskRoute,
        choice: String
    ) -> OrbitTaskRoutingPolicy {
        var nextRules = policy.roleRules
        let preferred = choice == "__auto__" ? [] : [choice]
        if let idx = nextRules.firstIndex(where: { $0.role == route.role }) {
            nextRules[idx].preferredProviders = preferred
        } else {
            nextRules.append(
                OrbitTaskRoleRule(
                    role: route.role,
                    enabled: true,
                    preferredProviders: preferred,
                    preferredModels: [],
                    effort: route.effort,
                    mode: route.mode,
                    preferDistinctFamily: route.preferDistinctFamily,
                    fanOut: route.fanOutCount,
                    fallbackToParent: true
                )
            )
        }
        var next = policy
        next.preset = .custom
        next.roleRules = nextRules
        return next
    }
}

// MARK: - Permission Rules Model (`apps/desktop/src/components/settings/permission-rules-model.ts`)

public enum OrbitPermissionRuleFilterTab: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case all
    case alwaysAllow = "always_allow"
    case manual
    case deny
}

public enum OrbitPermissionRuleDecision: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case allow
    case deny
}

public enum OrbitPermissionRuleScopeKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case host
    case project
}

public enum OrbitPermissionRuleToolKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case shell
    case fileWrite = "file_write"
    case fileRead = "file_read"
    case mcpTool = "mcp_tool"
    case network
    case any
}

public enum OrbitPermissionRulePatternKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case commandPrefix = "command_prefix"
    case pathGlob = "path_glob"
    case toolName = "tool_name"
}

public enum OrbitPermissionRuleSource: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case alwaysAllowGrant = "always_allow_grant"
    case manual
}

public struct OrbitPermissionRuleRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let decision: OrbitPermissionRuleDecision
    public let scopeKind: OrbitPermissionRuleScopeKind
    public let projectCwd: String?
    public let toolKind: OrbitPermissionRuleToolKind
    public let patternKind: OrbitPermissionRulePatternKind
    public let provider: String?
    public let pattern: String
    public let source: OrbitPermissionRuleSource
    public let note: String?

    public init(
        id: String,
        decision: OrbitPermissionRuleDecision,
        scopeKind: OrbitPermissionRuleScopeKind,
        projectCwd: String? = nil,
        toolKind: OrbitPermissionRuleToolKind,
        patternKind: OrbitPermissionRulePatternKind,
        provider: String? = nil,
        pattern: String,
        source: OrbitPermissionRuleSource,
        note: String? = nil
    ) {
        self.id = id
        self.decision = decision
        self.scopeKind = scopeKind
        self.projectCwd = projectCwd
        self.toolKind = toolKind
        self.patternKind = patternKind
        self.provider = provider
        self.pattern = pattern
        self.source = source
        self.note = note
    }
}

public struct OrbitPermissionRuleDraft: Equatable, Hashable, Sendable {
    public var decision: OrbitPermissionRuleDecision
    public var scopeKind: OrbitPermissionRuleScopeKind
    public var projectCwd: String
    public var toolKind: OrbitPermissionRuleToolKind
    public var patternKind: OrbitPermissionRulePatternKind
    public var provider: String
    public var pattern: String
    public var note: String

    public init(
        decision: OrbitPermissionRuleDecision = .allow,
        scopeKind: OrbitPermissionRuleScopeKind = .host,
        projectCwd: String = "",
        toolKind: OrbitPermissionRuleToolKind = .shell,
        patternKind: OrbitPermissionRulePatternKind = .commandPrefix,
        provider: String = "all",
        pattern: String = "",
        note: String = ""
    ) {
        self.decision = decision
        self.scopeKind = scopeKind
        self.projectCwd = projectCwd
        self.toolKind = toolKind
        self.patternKind = patternKind
        self.provider = provider
        self.pattern = pattern
        self.note = note
    }
}

public struct OrbitPermissionRuleGroup: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { scopeKey }
    public let scopeKey: String
    public let scopeLabel: String
    public let rules: [OrbitPermissionRuleRecord]

    public init(scopeKey: String, scopeLabel: String, rules: [OrbitPermissionRuleRecord]) {
        self.scopeKey = scopeKey
        self.scopeLabel = scopeLabel
        self.rules = rules
    }
}

public enum OrbitPermissionRulesModel {
    public static func filterRules(
        _ rules: [OrbitPermissionRuleRecord],
        query: String,
        filter: OrbitPermissionRuleFilterTab
    ) -> [OrbitPermissionRuleRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return rules.filter { rule in
            switch filter {
            case .all:
                break
            case .alwaysAllow:
                guard rule.source == .alwaysAllowGrant else { return false }
            case .manual:
                guard rule.source == .manual else { return false }
            case .deny:
                guard rule.decision == .deny else { return false }
            }
            guard !needle.isEmpty else { return true }
            return rule.pattern.lowercased().contains(needle)
                || (rule.projectCwd ?? "").lowercased().contains(needle)
                || (rule.provider ?? "all").lowercased().contains(needle)
                || rule.toolKind.rawValue.lowercased().contains(needle)
                || rule.patternKind.rawValue.lowercased().contains(needle)
                || (rule.note ?? "").lowercased().contains(needle)
        }
    }

    /// Groups permission rules into Host-wide rules first followed by per-project groups.
    public static func groupRulesByScope(
        _ rules: [OrbitPermissionRuleRecord],
        hostScopeLabel: String = "Host-wide"
    ) -> [OrbitPermissionRuleGroup] {
        var hostRules: [OrbitPermissionRuleRecord] = []
        var projectOrder: [String] = []
        var byProject: [String: [OrbitPermissionRuleRecord]] = [:]

        for rule in rules {
            if rule.scopeKind == .project, let cwd = rule.projectCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
                if byProject[cwd] == nil { projectOrder.append(cwd) }
                byProject[cwd, default: []].append(rule)
            } else {
                hostRules.append(rule)
            }
        }

        var groups: [OrbitPermissionRuleGroup] = []
        if !hostRules.isEmpty {
            groups.append(OrbitPermissionRuleGroup(scopeKey: "host", scopeLabel: hostScopeLabel, rules: hostRules))
        }
        for cwd in projectOrder {
            if let list = byProject[cwd] {
                let label = OrbitProjectMatcher.basenameOfProjectPath(cwd)
                groups.append(OrbitPermissionRuleGroup(scopeKey: "project:\(cwd)", scopeLabel: label, rules: list))
            }
        }
        return groups
    }

    public static func defaultPatternKind(for toolKind: OrbitPermissionRuleToolKind) -> OrbitPermissionRulePatternKind {
        switch toolKind {
        case .shell:
            return .commandPrefix
        case .fileWrite, .fileRead:
            return .pathGlob
        case .mcpTool, .network, .any:
            return .toolName
        }
    }

    public static func createInitialDraft(defaultProjectCwd: String = "") -> OrbitPermissionRuleDraft {
        OrbitPermissionRuleDraft(
            decision: .allow,
            scopeKind: defaultProjectCwd.isEmpty ? .host : .project,
            projectCwd: defaultProjectCwd,
            toolKind: .shell,
            patternKind: .commandPrefix,
            provider: "all",
            pattern: "",
            note: ""
        )
    }

    public static func countAlwaysAllowRules(_ rules: [OrbitPermissionRuleRecord]) -> Int {
        rules.reduce(0) { $0 + ($1.source == .alwaysAllowGrant ? 1 : 0) }
    }
}

// MARK: - IDE Migration Model (`apps/desktop/src/components/settings/ide-migration-model.ts`)

public enum OrbitMigrationConflictStrategy: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case skip
    case overwrite
    case backup
}

public enum OrbitMigrationItemDecision: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case create
    case overwrite
    case skip
    case unchanged
    case error
}

public struct OrbitIdeMigrationItem: Codable, Equatable, Hashable, Sendable {
    public let source: String
    public let destination: String
    public let decision: OrbitMigrationItemDecision
    public let category: String?
    public let detail: String?

    public init(
        source: String,
        destination: String,
        decision: OrbitMigrationItemDecision,
        category: String? = nil,
        detail: String? = nil
    ) {
        self.source = source
        self.destination = destination
        self.decision = decision
        self.category = category
        self.detail = detail
    }
}

public struct OrbitIdeMigrationSummary: Equatable, Hashable, Sendable {
    public let total: Int
    public let createCount: Int
    public let overwriteCount: Int
    public let skipCount: Int
    public let unchangedCount: Int
    public let errorCount: Int

    public init(
        total: Int,
        createCount: Int,
        overwriteCount: Int,
        skipCount: Int,
        unchangedCount: Int,
        errorCount: Int
    ) {
        self.total = total
        self.createCount = createCount
        self.overwriteCount = overwriteCount
        self.skipCount = skipCount
        self.unchangedCount = unchangedCount
        self.errorCount = errorCount
    }
}

public enum OrbitIdeMigrationModel {
    public static func previewKey(
        source: String,
        cwd: String?,
        conflict: OrbitMigrationConflictStrategy
    ) -> String {
        let payload: [String?] = [source, cwd, conflict.rawValue]
        if let data = try? JSONEncoder().encode(payload),
           let str = String(data: data, encoding: .utf8)
        {
            return str
        }
        return "\(source)::\(cwd ?? "")::\(conflict.rawValue)"
    }

    public static func overwriteDestinations(_ items: [OrbitIdeMigrationItem]) -> [String] {
        items.filter { $0.decision == .overwrite }.map(\.destination)
    }

    public static func countOverwrites(_ items: [OrbitIdeMigrationItem]) -> Int {
        items.reduce(0) { $0 + ($1.decision == .overwrite ? 1 : 0) }
    }

    /// Destinations overwritten by an execute run that the dry-run preview did NOT flag as overwrite.
    public static func unexpectedOverwrites(
        preview: [OrbitIdeMigrationItem],
        result: [OrbitIdeMigrationItem]
    ) -> [String] {
        let confirmed = Set(overwriteDestinations(preview))
        var seen = Set<String>()
        var unexpected: [String] = []
        for dest in overwriteDestinations(result) {
            if confirmed.contains(dest) || !seen.insert(dest).inserted { continue }
            unexpected.append(dest)
        }
        return unexpected
    }

    public static func summarize(_ items: [OrbitIdeMigrationItem]) -> OrbitIdeMigrationSummary {
        var creates = 0
        var overwrites = 0
        var skips = 0
        var unchanged = 0
        var errors = 0
        for item in items {
            switch item.decision {
            case .create: creates += 1
            case .overwrite: overwrites += 1
            case .skip: skips += 1
            case .unchanged: unchanged += 1
            case .error: errors += 1
            }
        }
        return OrbitIdeMigrationSummary(
            total: items.count,
            createCount: creates,
            overwriteCount: overwrites,
            skipCount: skips,
            unchangedCount: unchanged,
            errorCount: errors
        )
    }
}
