import Foundation

// MARK: - Task Routing Wire DTOs

struct WireTaskRouteOverride: Codable, Equatable, Sendable {
    var provider: String
    var model: String?
    var effort: String?
}

struct WireTaskRoleRule: Codable, Equatable, Sendable {
    var role: String
    var enabled: Bool
    var preferred_providers: [String]
    var preferred_models: [String]
    var effort: String?
    var mode: String?
    var prefer_distinct_family: Bool
    var fan_out: Int
    var fallback_to_parent: Bool

    init(
        role: String,
        enabled: Bool = true,
        preferred_providers: [String] = [],
        preferred_models: [String] = [],
        effort: String? = nil,
        mode: String? = nil,
        prefer_distinct_family: Bool = false,
        fan_out: Int = 1,
        fallback_to_parent: Bool = true
    ) {
        self.role = role
        self.enabled = enabled
        self.preferred_providers = preferred_providers
        self.preferred_models = preferred_models
        self.effort = effort
        self.mode = mode
        self.prefer_distinct_family = prefer_distinct_family
        self.fan_out = fan_out
        self.fallback_to_parent = fallback_to_parent
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(String.self, forKey: .role)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        preferred_providers = try c.decodeIfPresent([String].self, forKey: .preferred_providers) ?? []
        preferred_models = try c.decodeIfPresent([String].self, forKey: .preferred_models) ?? []
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        prefer_distinct_family = try c.decodeIfPresent(Bool.self, forKey: .prefer_distinct_family) ?? false
        fan_out = try c.decodeIfPresent(Int.self, forKey: .fan_out) ?? 1
        fallback_to_parent = try c.decodeIfPresent(Bool.self, forKey: .fallback_to_parent) ?? true
    }
}

struct WireProjectRoutePin: Codable, Equatable, Sendable {
    var workspace_cwd: String
    var role: String?
    var provider: String
    var model: String?
    var account_slot_id: String?
    var strictness: String?
}

struct WireTaskRoutingPolicy: Codable, Equatable, Sendable {
    var version: UInt32
    var enabled: Bool
    var preset: String
    var orchestrator_model: WireTaskRouteOverride?
    var executor_model: WireTaskRouteOverride?
    var role_rules: [WireTaskRoleRule]
    var project_pins: [WireProjectRoutePin]

    init(
        version: UInt32 = 2,
        enabled: Bool = true,
        preset: String = "auto_zero_config",
        orchestrator_model: WireTaskRouteOverride? = nil,
        executor_model: WireTaskRouteOverride? = nil,
        role_rules: [WireTaskRoleRule] = [],
        project_pins: [WireProjectRoutePin] = []
    ) {
        self.version = version
        self.enabled = enabled
        self.preset = preset
        self.orchestrator_model = orchestrator_model
        self.executor_model = executor_model
        self.role_rules = role_rules
        self.project_pins = project_pins
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(UInt32.self, forKey: .version) ?? 2
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        preset = try c.decodeIfPresent(String.self, forKey: .preset) ?? "auto_zero_config"
        orchestrator_model = try c.decodeIfPresent(WireTaskRouteOverride.self, forKey: .orchestrator_model)
        executor_model = try c.decodeIfPresent(WireTaskRouteOverride.self, forKey: .executor_model)
        role_rules = try c.decodeIfPresent([WireTaskRoleRule].self, forKey: .role_rules) ?? []
        project_pins = try c.decodeIfPresent([WireProjectRoutePin].self, forKey: .project_pins) ?? []
    }
}

struct WireEffectiveTaskRoute: Decodable, Equatable, Identifiable, Sendable {
    var id: String { role }
    let role: String
    let role_label: String?
    let resolved_provider: String?
    let resolved_model: String?
    let effort: String?
    let mode: String?
    let account_slot_id: String?
    let fan_out_count: Int?
    let prefer_distinct_family: Bool?
    let reason: String?
    let reason_detail: String?
}

struct WireRecommendedRoutingSourceInfo: Decodable, Equatable, Sendable {
    let source: String
    let revision: String
    let manifest_updated_at: String?
    let fetched_at: String?
    let source_url: String?
    let notes: String?
}

struct WireTaskRoutingSnapshot: Decodable, Equatable, Sendable {
    let policy: WireTaskRoutingPolicy
    let effective_routes: [WireEffectiveTaskRoute]
    let ready_provider_count: Int
    let distinct_family_count: Int
    let recommended_source: WireRecommendedRoutingSourceInfo?

    enum CodingKeys: String, CodingKey {
        case policy, effective_routes, ready_provider_count, distinct_family_count, recommended_source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        policy = try c.decodeIfPresent(WireTaskRoutingPolicy.self, forKey: .policy) ?? WireTaskRoutingPolicy()
        effective_routes = try c.decodeIfPresent([WireEffectiveTaskRoute].self, forKey: .effective_routes) ?? []
        ready_provider_count = try c.decodeIfPresent(Int.self, forKey: .ready_provider_count) ?? 0
        distinct_family_count = try c.decodeIfPresent(Int.self, forKey: .distinct_family_count) ?? 0
        recommended_source = try c.decodeIfPresent(WireRecommendedRoutingSourceInfo.self, forKey: .recommended_source)
    }
}
