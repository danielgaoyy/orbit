import AppKit
import Charts
import Foundation
import SwiftUI

// MARK: - Shared Private Helpers (Agents, Usage, Accounts, Routing, Safety & Audit)

private enum AgentsSafetyWireHelper {
    @MainActor
    static func resolveHostId(explicit: String?, store: OrbitMacAppStore) -> String? {
        if let explicit {
            let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let settingsHost = store.ui.settingsHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !settingsHost.isEmpty {
            return settingsHost
        }
        return store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
    }

    static func jsonQuoted(_ raw: String) -> String {
        if let data = try? JSONEncoder().encode(raw),
           let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func providerSlug(_ provider: FfiProviderKind) -> String {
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

    static func providerLabel(_ slug: String) -> String {
        switch slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "antigravity", "agy": return "Antigravity"
        case "codex", "openai": return "Codex"
        case "claude_code", "claude", "claude-code": return "Claude Code"
        case "opencode", "open_code": return "OpenCode"
        case "gemini_cli", "gemini": return "Gemini CLI"
        case "cursor_agent", "cursor": return "Cursor Agent"
        case "copilot", "github_copilot": return "GitHub Copilot"
        case "goose": return "Goose"
        case "pi": return "Pi"
        case "kimi", "kimi_cli": return "Kimi"
        case "cline": return "Cline"
        case "mistral_vibe", "vibe": return "Mistral Vibe"
        case "augment", "auggie": return "Augment"
        case "acp": return "Hermes / ACP"
        default: return slug
        }
    }

    static func toFfiProvider(_ provider: ProviderKind) -> FfiProviderKind {
        switch provider {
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
        case .acp: return .acp
        }
    }

    static func toProtocolProvider(_ provider: FfiProviderKind) -> ProviderKind {
        switch provider {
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
        case .acp: return .acp
        }
    }

    static func protocolProvider(fromSlug slug: String) -> ProviderKind? {
        OrbitStageFailoverLogic.parseProviderKind(from: slug).map(toProtocolProvider)
    }

    static func formatUsd(_ value: Double) -> String {
        guard value.isFinite else { return "$0.00" }
        if value == 0 { return "$0.00" }
        if value < 0.01 { return String(format: "$%.4f", value) }
        return String(format: "$%.2f", value)
    }

    static func formatTokens(_ count: UInt64) -> String {
        if count >= 1_000_000_000 {
            return String(format: "%.2fB", Double(count) / 1_000_000_000.0)
        }
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    static func parseIso8601Date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: trimmed) { return parsed }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }

    static func formatResetCountdown(_ rfc3339: String?) -> String? {
        guard let date = parseIso8601Date(rfc3339) else { return nil }
        let delta = date.timeIntervalSinceNow
        if delta <= 60 { return OrbitL10n.tr("Resets soon") }
        let totalMinutes = Int(delta / 60)
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes % (60 * 24)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return OrbitL10n.fmt("Resets in %dd %dh", days, hours)
        }
        if hours > 0 {
            return OrbitL10n.fmt("Resets in %dh %dm", hours, minutes)
        }
        return OrbitL10n.fmt("Resets in %dm", max(1, minutes))
    }

    static func formatHours(_ hours: Double) -> String {
        guard hours.isFinite, hours >= 0 else { return "—" }
        if hours < 1 {
            return "\(max(1, Int((hours * 60).rounded())))m"
        }
        if hours < 24 {
            return String(format: "%.1fh", hours)
        }
        return String(format: "%.1fd", hours / 24.0)
    }

    static func formatTimestampMs(_ ms: UInt64) -> String {
        guard ms > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    static func hasLoopbackOAuthCallback(_ rawUrl: String?) -> Bool {
        guard let raw = rawUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https" else {
            return false
        }
        let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
        for key in ["redirect_uri", "callback_url"] {
            guard let candidate = components.queryItems?.first(where: { $0.name == key })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidate.isEmpty,
                  let cb = URLComponents(string: candidate),
                  cb.scheme?.lowercased() == "http",
                  let host = cb.host?.lowercased(),
                  loopbackHosts.contains(host),
                  let port = cb.port,
                  (1024...65535).contains(port),
                  cb.path.hasPrefix("/") else {
                continue
            }
            return true
        }
        return false
    }

    static func isRemoteLoopbackManualFallback(
        authUrl: String?,
        needsCodeInput: Bool,
        isLocalHost: Bool
    ) -> Bool {
        !isLocalHost && needsCodeInput && hasLoopbackOAuthCallback(authUrl)
    }
}

private enum AgentsSafetyBadgeTone {
    case neutral
    case success
    case warning
    case danger
    case info
}

private struct AgentsSafetyBadge: View {
    let text: String
    var tone: AgentsSafetyBadgeTone = .neutral

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(background, in: Capsule())
            .lineLimit(1)
    }

    private var foreground: Color {
        switch tone {
        case .neutral: return palette.fgSecondary
        case .success: return palette.direct
        case .warning: return palette.warning
        case .danger: return palette.danger
        case .info: return palette.accentSky
        }
    }

    private var background: Color {
        switch tone {
        case .neutral: return palette.subtleFill
        case .success: return palette.direct.opacity(0.14)
        case .warning: return palette.warning.opacity(0.15)
        case .danger: return palette.danger.opacity(0.15)
        case .info: return palette.accentSky.opacity(0.14)
        }
    }
}

private struct AgentsSafetyErrorBanner: View {
    let message: String
    var onRetry: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.danger)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onRetry {
                Button(OrbitL10n.tr("Retry"), action: onRetry)
                    .controlSize(.small)
            }
            if let onDismiss {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.fgMuted)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(palette.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(palette.danger.opacity(0.32), lineWidth: 0.5)
        )
    }
}

private struct AgentsSafetyEmptyHostPlaceholder: View {
    let title: String
    let subtitle: String

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(palette.fgMuted)
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

// MARK: - Wire DTOs for JSON Settings RPCs (Verified Against orbit-protocol & orbit-client-core)

private struct WireProviderLoginMethodOption: Decodable, Equatable, Sendable {
    let id: String
    let label: String
    let isolation_kind: String
    let accepts_code_input: Bool?
    let requires_plugin: String?
    let is_custom: Bool?
}

private struct WireProviderMultiAccountCapability: Decodable, Equatable, Sendable {
    let provider: String
    let supported: Bool
    let max_slots: Int
    let isolation_kind: String
    let supported_isolation_kinds: [String]?
    let reason: String?
    let alternatives: [String]?
    let login_methods: [WireProviderLoginMethodOption]?
}

private struct WireProviderAccountSlot: Decodable, Equatable, Identifiable, Sendable {
    var id: String { "\(provider)::\(slot_id)" }
    let slot_id: String
    let provider: String
    let label: String
    let isolation_kind: String?
    let account_email: String?
    let principal_hash: String?
    let is_system_default: Bool?
    let is_default: Bool?
    let auth_state: String?
    let cooldown_until: String?
    let created_at: String?
    let last_used_at: String?
    let updated_at: String?
    let updated_at_ms: Int64?
    let last_verified_at_ms: Int64?
    let token_expires_at_ms: Int64?

    /// Best-available monotonic change timestamp (ms since Unix epoch) for detecting
    /// re-authentication of an already-ready slot during out-of-band login polling.
    var freshnessTimestampMs: Int64 {
        let candidates: [Int64?] = [
            updated_at_ms,
            last_verified_at_ms,
            token_expires_at_ms,
            AgentsSafetyWireHelper.parseIso8601Date(updated_at).map { Int64($0.timeIntervalSince1970 * 1000.0) },
            AgentsSafetyWireHelper.parseIso8601Date(last_used_at).map { Int64($0.timeIntervalSince1970 * 1000.0) },
            AgentsSafetyWireHelper.parseIso8601Date(created_at).map { Int64($0.timeIntervalSince1970 * 1000.0) },
        ]
        return candidates.compactMap { $0 }.max() ?? 0
    }

    /// Stable non-secret identity fingerprint for detecting account swaps on an existing slot.
    var identityFingerprint: String {
        "\(principal_hash ?? "")::\(account_email ?? "")"
    }

    var toDomainSlotRecord: OrbitAccountSlotRecord {
        let state = OrbitAccountSlotAuthState(rawValue: auth_state ?? "unknown") ?? .unknown
        let cooldownMs = AgentsSafetyWireHelper.parseIso8601Date(cooldown_until).map {
            Int64($0.timeIntervalSince1970 * 1000.0)
        }
        return OrbitAccountSlotRecord(
            provider: provider,
            slotId: slot_id,
            label: label,
            accountEmail: account_email,
            isDefault: is_default ?? false,
            isSystemDefault: is_system_default ?? (slot_id == OrbitAccountsQuotaLogic.defaultSlotId),
            authState: state,
            cooldownUntilMs: cooldownMs
        )
    }

    var toHermesSlotRecord: OrbitHermesAccountSlotRecord {
        let createdMs = AgentsSafetyWireHelper.parseIso8601Date(created_at).map {
            Int64($0.timeIntervalSince1970 * 1000.0)
        } ?? 0
        return OrbitHermesAccountSlotRecord(
            provider: provider,
            slotId: slot_id,
            label: label,
            isDefault: is_default ?? false,
            isolationKind: isolation_kind ?? "env_dir",
            createdAtMs: createdMs
        )
    }
}

private struct WireAccountFailoverPolicy: Codable, Equatable, Sendable {
    var mode: String
    var opt_in_confirmed: Bool
    var max_burst_retries: Int
    var spare_probe_interval_secs: UInt64
    var new_session_strategy: String

    init(
        mode: String = "manual",
        opt_in_confirmed: Bool = false,
        max_burst_retries: Int = 3,
        spare_probe_interval_secs: UInt64 = 900,
        new_session_strategy: String = "default_slot"
    ) {
        self.mode = mode
        self.opt_in_confirmed = opt_in_confirmed
        self.max_burst_retries = max_burst_retries
        self.spare_probe_interval_secs = spare_probe_interval_secs
        self.new_session_strategy = new_session_strategy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "manual"
        opt_in_confirmed = try c.decodeIfPresent(Bool.self, forKey: .opt_in_confirmed) ?? false
        max_burst_retries = try c.decodeIfPresent(Int.self, forKey: .max_burst_retries) ?? 3
        spare_probe_interval_secs = try c.decodeIfPresent(UInt64.self, forKey: .spare_probe_interval_secs) ?? 900
        new_session_strategy = try c.decodeIfPresent(String.self, forKey: .new_session_strategy) ?? "default_slot"
    }
}

private struct WireAccountSlotsSnapshotView: Decodable, Equatable, Sendable {
    let slots: [WireProviderAccountSlot]
    let capabilities: [WireProviderMultiAccountCapability]
    let policy: WireAccountFailoverPolicy

    enum CodingKeys: String, CodingKey {
        case slots
        case capabilities
        case policy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slots = try c.decodeIfPresent([WireProviderAccountSlot].self, forKey: .slots) ?? []
        capabilities = try c.decodeIfPresent([WireProviderMultiAccountCapability].self, forKey: .capabilities) ?? []
        policy = try c.decodeIfPresent(WireAccountFailoverPolicy.self, forKey: .policy) ?? WireAccountFailoverPolicy()
    }
}

private struct WireAccountLoginSession: Decodable, Equatable, Sendable {
    let session_id: String
    let provider: String
    let slot_id: String
    let status: String
    let auth_url: String?
    let device_code: String?
    let needs_code_input: Bool?
    let account_email: String?
    let duplicate_of_slot_id: String?
    let detail: String?
    let error: String?
}

private struct WireHermesBridgeBundle: Decodable, Equatable, Sendable {
    let host_id: String
    let host_name: String
    let mcp_http_url: String
    let mcp_yaml_snippet: String
    let acp_toolset_yaml_snippet: String
    let soul_md_template: String
    let skill_md_template: String
}

private struct WireCliHarnessStatus: Decodable, Equatable, Identifiable, Sendable {
    var id: String { harness_id }
    let harness_id: String
    let provider: String?
    let acp_agent_id: String?
    let display_name: String
    let binary_name: String
    let installed: Bool
    let executable_path: String?
    let installed_version: String?
    let update_method: String?
    let can_update: Bool
    let update_command_preview: String?
    let install_hint: String?
}

private struct WireCliHarnessUpdateItemResult: Decodable, Equatable, Identifiable, Sendable {
    var id: String { harness_id }
    let harness_id: String
    let display_name: String
    let status: String
    let previous_version: String?
    let new_version: String?
    let summary: String?
    let error: String?
    let duration_ms: UInt64
}

private struct WireCliHarnessUpdateReport: Decodable, Equatable, Sendable {
    let results: [WireCliHarnessUpdateItemResult]
    let upgraded_count: Int
    let up_to_date_count: Int
    let failed_count: Int
    let skipped_count: Int
    let models_refreshed: Bool
}

private struct WireOrchestrationConfig: Codable, Equatable, Sendable {
    var mcp_inject_enabled: Bool = true
    var idle_cleanup_enabled: Bool = true
    var idle_timeout_secs: UInt64 = 3600
    var resume_on_startup: Bool = false
    var resume_prompt: String = "Resume working."
    var installed_skills: [String] = []
    var auto_cluster_enabled: Bool = false
    var keep_awake_while_running: Bool = true
    var default_session_mode: String? = nil
    var default_session_mode_updated_at_ms: Int64? = nil
    var max_concurrent_subagents: UInt32 = 8
    var max_subagent_depth: UInt32 = 4

    init(
        mcp_inject_enabled: Bool = true,
        idle_cleanup_enabled: Bool = true,
        idle_timeout_secs: UInt64 = 3600,
        resume_on_startup: Bool = false,
        resume_prompt: String = "Resume working.",
        installed_skills: [String] = [],
        auto_cluster_enabled: Bool = false,
        keep_awake_while_running: Bool = true,
        default_session_mode: String? = nil,
        default_session_mode_updated_at_ms: Int64? = nil,
        max_concurrent_subagents: UInt32 = 8,
        max_subagent_depth: UInt32 = 4
    ) {
        self.mcp_inject_enabled = mcp_inject_enabled
        self.idle_cleanup_enabled = idle_cleanup_enabled
        self.idle_timeout_secs = idle_timeout_secs
        self.resume_on_startup = resume_on_startup
        self.resume_prompt = resume_prompt
        self.installed_skills = installed_skills
        self.auto_cluster_enabled = auto_cluster_enabled
        self.keep_awake_while_running = keep_awake_while_running
        self.default_session_mode = default_session_mode
        self.default_session_mode_updated_at_ms = default_session_mode_updated_at_ms
        self.max_concurrent_subagents = max_concurrent_subagents
        self.max_subagent_depth = max_subagent_depth
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mcp_inject_enabled = try c.decodeIfPresent(Bool.self, forKey: .mcp_inject_enabled) ?? true
        idle_cleanup_enabled = try c.decodeIfPresent(Bool.self, forKey: .idle_cleanup_enabled) ?? true
        idle_timeout_secs = try c.decodeIfPresent(UInt64.self, forKey: .idle_timeout_secs) ?? 3600
        resume_on_startup = try c.decodeIfPresent(Bool.self, forKey: .resume_on_startup) ?? false
        resume_prompt = try c.decodeIfPresent(String.self, forKey: .resume_prompt) ?? "Resume working."
        installed_skills = try c.decodeIfPresent([String].self, forKey: .installed_skills) ?? []
        auto_cluster_enabled = try c.decodeIfPresent(Bool.self, forKey: .auto_cluster_enabled) ?? false
        keep_awake_while_running = try c.decodeIfPresent(Bool.self, forKey: .keep_awake_while_running) ?? true
        default_session_mode = try c.decodeIfPresent(String.self, forKey: .default_session_mode)
        default_session_mode_updated_at_ms = try c.decodeIfPresent(Int64.self, forKey: .default_session_mode_updated_at_ms)
        max_concurrent_subagents = try c.decodeIfPresent(UInt32.self, forKey: .max_concurrent_subagents) ?? 8
        max_subagent_depth = try c.decodeIfPresent(UInt32.self, forKey: .max_subagent_depth) ?? 4
    }
}

private struct WireMcpToolPolicy: Codable, Equatable, Sendable {
    var enabled: Bool = true
    var disabled_tools: [String] = []
    var enabled_packs: [String]? = nil
    var disabled_packs: [String] = []

    init(
        enabled: Bool = true,
        disabled_tools: [String] = [],
        enabled_packs: [String]? = nil,
        disabled_packs: [String] = []
    ) {
        self.enabled = enabled
        self.disabled_tools = disabled_tools
        self.enabled_packs = enabled_packs
        self.disabled_packs = disabled_packs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        disabled_tools = try c.decodeIfPresent([String].self, forKey: .disabled_tools) ?? []
        enabled_packs = try c.decodeIfPresent([String].self, forKey: .enabled_packs)
        disabled_packs = try c.decodeIfPresent([String].self, forKey: .disabled_packs) ?? []
    }
}

private struct WireAgentProfile: Codable, Equatable, Sendable {
    var profile_id: String
    var name: String
    var provider: String
    var acp_agent_id: String?
    var model: String?
    var effort: String?
    var fast_mode: Bool
    var mode: String
    var when_to_use: String
    var system_prompt_append: String?
    var mcp_policy: WireMcpToolPolicy
    var created_at: String
    var updated_at: String
}

private struct WireTaskRouteOverride: Codable, Equatable, Sendable {
    var provider: String
    var model: String?
    var effort: String?
}

private struct WireTaskRoleRule: Codable, Equatable, Sendable {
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

private struct WireProjectRoutePin: Codable, Equatable, Sendable {
    var workspace_cwd: String
    var role: String?
    var provider: String
    var model: String?
    var account_slot_id: String?
    var strictness: String?
}

private struct WireTaskRoutingPolicy: Codable, Equatable, Sendable {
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

private struct WireEffectiveTaskRoute: Decodable, Equatable, Identifiable, Sendable {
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

private struct WireRecommendedRoutingSourceInfo: Decodable, Equatable, Sendable {
    let source: String
    let revision: String
    let manifest_updated_at: String?
    let fetched_at: String?
    let source_url: String?
    let notes: String?
}

private struct WireTaskRoutingSnapshot: Decodable, Equatable, Sendable {
    let policy: WireTaskRoutingPolicy
    let effective_routes: [WireEffectiveTaskRoute]
    let ready_provider_count: Int
    let distinct_family_count: Int
    let recommended_source: WireRecommendedRoutingSourceInfo?

    enum CodingKeys: String, CodingKey {
        case policy
        case effective_routes
        case ready_provider_count
        case distinct_family_count
        case recommended_source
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

private struct WireSandboxPolicy: Codable, Equatable, Sendable {
    var mode: String
    var writable_roots: [String]
    var denied_read_paths: [String]
    var allow_network: Bool
    var allowed_domains: [String]
    var denied_domains: [String]
}

private struct WireAuditChainVerification: Decodable, Equatable, Sendable {
    let verified_entries: UInt64
    let broken_seq: UInt64?
    let signed_checkpoints: UInt64
}

private struct WireAuditChainExportView: Decodable, Equatable, Sendable {
    let jsonl: String
    let next_after_seq: UInt64?
}

private struct ParsedAuditEventRow: Identifiable, Equatable {
    let id: String
    let seq: UInt64
    let timestamp: String
    let eventType: String
    let actor: String
    let summary: String
    let hashPrefix: String
    let rawJson: String
}

// MARK: - 1. OrbitMacSettingsUsageAndAccountsView

public struct OrbitMacSettingsUsageAndAccountsView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    private enum SubTab: String, CaseIterable, Identifiable {
        case quotasAndSpend
        case providerAccounts
        case hermesCredentials

        var id: String { rawValue }
        var title: String {
            switch self {
            case .quotasAndSpend: return OrbitL10n.tr("Quotas & Spend")
            case .providerAccounts: return OrbitL10n.tr("Provider Accounts")
            case .hermesCredentials: return OrbitL10n.tr("Hermes Credentials")
            }
        }
    }

    private enum BreakdownDimension: String, CaseIterable, Identifiable {
        case provider
        case model
        case project

        var id: String { rawValue }
        var title: String {
            switch self {
            case .provider: return OrbitL10n.tr("Provider")
            case .model: return OrbitL10n.tr("Model")
            case .project: return OrbitL10n.tr("Project")
            }
        }
    }

    private struct SpendChartRow: Identifiable, Equatable {
        let id: String
        let label: String
        let subtitle: String?
        let costUsd: Double
        let tokens: UInt64
        let turns: UInt32
        let sharePct: Double
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeTab: SubTab = .quotasAndSpend
    @State private var selectedDays: Int = 7
    @State private var breakdownDimension: BreakdownDimension = .provider
    @State private var showAllBreakdownRows: Bool = false

    @State private var usageInsights: FfiUsageInsightsSnapshot?
    @State private var accountsSnapshot: WireAccountSlotsSnapshotView?
    @State private var isLoading: Bool = false
    @State private var isRefreshingQuotas: Bool = false
    @State private var isMutatingSlots: Bool = false
    @State private var errorMessage: String?

    @State private var activeLoginRequest: OrbitMacAccountLoginRequest?
    @State private var renameTargetSlot: WireProviderAccountSlot?
    @State private var renameLabelDraft: String = ""
    @State private var deleteTargetSlot: WireProviderAccountSlot?
    @State private var manualSlotProvider: String?
    @State private var manualSlotLabel: String = ""
    @State private var manualSlotIsolation: String = "api_key"
    @State private var hermesPoolFilter: String = "all"
    @State private var isAddHermesSheetPresented: Bool = false
    @State private var hermesSearchQuery: String = ""
    @State private var hermesCustomSlugDraft: String = ""
    @State private var hermesBridgeBundle: WireHermesBridgeBundle?
    @State private var isExportingBridge: Bool = false

    public init(store: OrbitMacAppStore, hostId: String?) {
        self.store = store
        self.hostId = hostId
    }

    private var resolvedHostId: String? {
        AgentsSafetyWireHelper.resolveHostId(explicit: hostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    private var hostCard: FfiHostCard? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.hosts.first(where: { $0.hostId == hid }) ?? hostDetail?.host
    }

    private var domainQuotas: [OrbitQuotaSnapshotRecord] {
        (hostDetail?.quotas ?? []).map { q in
            OrbitQuotaSnapshotRecord(
                provider: AgentsSafetyWireHelper.providerSlug(q.provider),
                accountSlotId: q.accountSlotId,
                accountLabel: q.accountLabel,
                windows: q.windows.map { w in
                    let resetMs = AgentsSafetyWireHelper.parseIso8601Date(w.resetsAtRfc3339).map {
                        Int64($0.timeIntervalSince1970 * 1000.0)
                    }
                    return OrbitQuotaWindowRecord(
                        label: w.label,
                        usedPercent: Double(w.usedPercent),
                        unknown: w.unknown,
                        resetsAtMs: resetMs
                    )
                },
                creditsRemaining: q.creditsRemaining,
                error: q.error
            )
        }
    }

    private var dynamicHermesLoginMethods: [OrbitHermesLoginMethod] {
        let cap = accountsSnapshot?.capabilities.first(where: { $0.provider == "acp" })
        let inputs: [OrbitHermesLoginMethodInput]? = cap?.login_methods?.map { opt in
            OrbitHermesLoginMethodInput(
                id: opt.id,
                label: opt.label,
                isolationKind: opt.isolation_kind,
                acceptsCodeInput: opt.accepts_code_input ?? false,
                requiresPlugin: opt.requires_plugin,
                isCustom: opt.is_custom ?? opt.id.hasPrefix("custom:")
            )
        }
        return OrbitHermesAccountModels.resolveLoginMethods(dynamicOptions: inputs)
    }

    private var hermesGroups: [OrbitHermesCredentialGroup] {
        let hermesSlots = (accountsSnapshot?.slots ?? [])
            .filter { OrbitHermesAccountModels.isHermesAccountSlot(provider: $0.provider, slotId: $0.slot_id) }
            .map(\.toHermesSlotRecord)
        return OrbitHermesAccountModels.groupCredentialsByPool(
            hermesSlots,
            dynamicMethods: dynamicHermesLoginMethods
        )
    }

    public var body: some View {
        Group {
            if let hid = resolvedHostId {
                VStack(spacing: 0) {
                    subTabBar(hostId: hid)
                    OrbitMacHairline()
                    if let errorMessage {
                        AgentsSafetyErrorBanner(
                            message: errorMessage,
                            onRetry: { Task { @MainActor in await loadAll(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }
                    Form {
                        switch activeTab {
                        case .quotasAndSpend:
                            quotasAndSpendSections(hostId: hid)
                        case .providerAccounts:
                            providerAccountsSections(hostId: hid)
                        case .hermesCredentials:
                            hermesCredentialsSections(hostId: hid)
                        }
                    }
                    .formStyle(.grouped)
                }
                .task(id: "\(hid)::\(selectedDays)") {
                    await loadAll(hostId: hid)
                }
            } else {
                AgentsSafetyEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Pair or connect a host to view live quotas, usage spend, and multi-account credentials.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $activeLoginRequest) { req in
            OrbitAccountLoginSheet(store: store, request: req) {
                activeLoginRequest = nil
                if let hid = resolvedHostId {
                    Task { @MainActor in await loadAll(hostId: hid) }
                }
            }
        }
        .sheet(item: $renameTargetSlot) { slot in
            renameSlotSheet(slot: slot)
        }
        .sheet(isPresented: Binding(
            get: { manualSlotProvider != nil },
            set: { if !$0 { manualSlotProvider = nil } }
        )) {
            if let provider = manualSlotProvider, let hid = resolvedHostId {
                manualSlotCreationSheet(hostId: hid, provider: provider)
            }
        }
        .sheet(isPresented: $isAddHermesSheetPresented) {
            if let hid = resolvedHostId {
                addHermesLoginSheet(hostId: hid)
            }
        }
        .sheet(isPresented: Binding(
            get: { hermesBridgeBundle != nil },
            set: { if !$0 { hermesBridgeBundle = nil } }
        )) {
            if let bundle = hermesBridgeBundle {
                HermesBridgeExportSheet(bundle: bundle) {
                    hermesBridgeBundle = nil
                }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Account Slot?"),
            isPresented: Binding(
                get: { deleteTargetSlot != nil },
                set: { if !$0 { deleteTargetSlot = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let slot = deleteTargetSlot, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Delete Account"), role: .destructive) {
                    Task { @MainActor in await deleteSlot(hostId: hid, slot: slot) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                deleteTargetSlot = nil
            }
        } message: {
            if let slot = deleteTargetSlot {
                let affected = affectedSessionCount(for: slot)
                if affected > 0 {
                    Text(OrbitL10n.fmt(
                        "Removing \"%@\" affects %d active conversation(s) currently using this provider.",
                        slot.label,
                        affected
                    ))
                } else {
                    Text(OrbitL10n.fmt("Remove saved credentials for \"%@\" from this host?", slot.label))
                }
            }
        }
    }

    private func subTabBar(hostId: String) -> some View {
        HStack(spacing: 12) {
            Picker("", selection: $activeTab) {
                ForEach(SubTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 440)

            Spacer()

            if isLoading || isRefreshingQuotas || isMutatingSlots {
                ProgressView()
                    .controlSize(.small)
            }

            Button {
                Task { @MainActor in await refreshQuotasNow(hostId: hostId) }
            } label: {
                Label(OrbitL10n.tr("Refresh Quotas"), systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
            .disabled(isRefreshingQuotas)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: Tab 1 — Quotas & Swift Charts Spend

    @ViewBuilder
    private func quotasAndSpendSections(hostId: String) -> some View {
        Section {
            let quotas = hostDetail?.quotas ?? []
            if quotas.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: OrbitMacSettingsSection.quotas.systemImage)
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("No live subscription quotas detected"))
                            .font(.system(size: 13, weight: .medium))
                        Text(OrbitL10n.tr("Sign in to Claude Code, Codex, or Antigravity to track remaining quota windows and burn-rate depletion forecasts."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(OrbitL10n.tr("Probe Now")) {
                        Task { @MainActor in await refreshQuotasNow(hostId: hostId) }
                    }
                    .controlSize(.small)
                }
                .padding(.vertical, 4)
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 12),
                        GridItem(.flexible(), spacing: 12),
                    ],
                    spacing: 12
                ) {
                    ForEach(Array(quotas.enumerated()), id: \.offset) { _, quota in
                        QuotaProviderCard(
                            quota: quota,
                            forecasts: usageInsights?.forecasts ?? [],
                            onRetry: {
                                Task { @MainActor in await refreshQuotasNow(hostId: hostId) }
                            }
                        )
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text(OrbitL10n.tr("Live Provider Quotas"))
        }

        Section {
            HStack(spacing: 12) {
                Picker(OrbitL10n.tr("Range"), selection: $selectedDays) {
                    Text(OrbitL10n.tr("7 Days")).tag(7)
                    Text(OrbitL10n.tr("30 Days")).tag(30)
                    Text(OrbitL10n.tr("90 Days")).tag(90)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 240)

                Spacer()

                if let insights = usageInsights {
                    let activeDays = max(1, insights.daily.filter { $0.costUsd > 0 || $0.turns > 0 }.count)
                    let avgPerActiveDay = insights.totalCostUsd / Double(activeDays)
                    Text(OrbitL10n.fmt("Avg %@/active day", AgentsSafetyWireHelper.formatUsd(avgPerActiveDay)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if let insights = usageInsights {
                let totalTokens = insights.totalInputTokens
                    + insights.totalOutputTokens
                    + insights.totalCacheReadTokens
                    + insights.totalCacheWriteTokens
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                    spacing: 10
                ) {
                    UsageKpiTile(
                        title: OrbitL10n.tr("Total Spend"),
                        value: AgentsSafetyWireHelper.formatUsd(insights.totalCostUsd),
                        tone: .neutral
                    )
                    UsageKpiTile(
                        title: OrbitL10n.tr("Cache Savings"),
                        value: AgentsSafetyWireHelper.formatUsd(insights.totalCacheSavingsUsd),
                        tone: .success
                    )
                    UsageKpiTile(
                        title: OrbitL10n.tr("Total Tokens"),
                        value: AgentsSafetyWireHelper.formatTokens(totalTokens),
                        tone: .info
                    )
                    UsageKpiTile(
                        title: OrbitL10n.tr("Turns"),
                        value: "\(insights.totalTurns)",
                        tone: .neutral
                    )
                }
                .padding(.vertical, 4)

                // Swift Charts — Daily Spend Area & Line Chart
                VStack(alignment: .leading, spacing: 8) {
                    Text(OrbitL10n.tr("Daily Spend"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                    if insights.daily.isEmpty {
                        Text(OrbitL10n.tr("No daily usage recorded in this window."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        Chart(insights.daily, id: \.date) { point in
                            AreaMark(
                                x: .value(OrbitL10n.tr("Date"), shortDateLabel(point.date)),
                                y: .value(OrbitL10n.tr("Spend (USD)"), point.costUsd)
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [palette.accentSky.opacity(0.32), palette.accentSky.opacity(0.03)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                            LineMark(
                                x: .value(OrbitL10n.tr("Date"), shortDateLabel(point.date)),
                                y: .value(OrbitL10n.tr("Spend (USD)"), point.costUsd)
                            )
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                            .foregroundStyle(palette.accentSky)
                        }
                        .chartYAxis {
                            AxisMarks(position: .leading) { value in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                    .foregroundStyle(palette.hairline)
                                AxisValueLabel {
                                    if let d = value.as(Double.self) {
                                        Text(AgentsSafetyWireHelper.formatUsd(d))
                                            .font(.system(size: 10, design: .monospaced))
                                    }
                                }
                            }
                        }
                        .chartXAxis {
                            AxisMarks(values: .automatic(desiredCount: min(7, max(2, insights.daily.count)))) { value in
                                AxisValueLabel {
                                    if let s = value.as(String.self) {
                                        Text(s)
                                            .font(.system(size: 10, design: .monospaced))
                                    }
                                }
                            }
                        }
                        .frame(height: 168)
                    }
                }
                .padding(.vertical, 6)

                // Swift Charts — Spend Breakdown BarMark Chart
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(OrbitL10n.tr("Spend Breakdown"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                        Picker("", selection: $breakdownDimension) {
                            ForEach(BreakdownDimension.allCases) { dim in
                                Text(dim.title).tag(dim)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 250)
                    }

                    let rows = computeBreakdownRows(from: insights, dimension: breakdownDimension)
                    if rows.isEmpty {
                        Text(OrbitL10n.tr("No spend breakdown data available."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        let chartRows = Array(rows.prefix(6))
                        Chart(chartRows) { row in
                            BarMark(
                                x: .value(OrbitL10n.tr("Spend"), row.costUsd),
                                y: .value(breakdownDimension.title, row.label)
                            )
                            .cornerRadius(4)
                            .foregroundStyle(palette.accentSky.opacity(0.85))
                            .annotation(position: .trailing, alignment: .leading, spacing: 6) {
                                Text(AgentsSafetyWireHelper.formatUsd(row.costUsd))
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                        }
                        .chartXAxis(.hidden)
                        .frame(height: CGFloat(max(84, chartRows.count * 28)))

                        let visibleRows = showAllBreakdownRows ? rows : Array(rows.prefix(6))
                        VStack(spacing: 6) {
                            ForEach(visibleRows) { row in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(row.label)
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                        if let sub = row.subtitle, !sub.isEmpty {
                                            Text(sub)
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Text("\(AgentsSafetyWireHelper.formatTokens(row.tokens)) tok · \(row.turns)t")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Text(String(format: "%.0f%%", row.sharePct))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 34, alignment: .trailing)
                                    Text(AgentsSafetyWireHelper.formatUsd(row.costUsd))
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .frame(width: 66, alignment: .trailing)
                                }
                            }
                        }
                        if rows.count > 6 {
                            Button(showAllBreakdownRows ? OrbitL10n.tr("Show Less") : OrbitL10n.fmt("Show All (%d)", rows.count)) {
                                withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                                    showAllBreakdownRows.toggle()
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 4)
            } else {
                Text(OrbitL10n.tr("Loading usage analytics…"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(OrbitL10n.tr("Usage & Spend Analytics"))
        }
    }

    // MARK: Tab 2 — Multi-Account Slots CRUD & Failover

    @ViewBuilder
    private func providerAccountsSections(hostId: String) -> some View {
        let policy = accountsSnapshot?.policy ?? WireAccountFailoverPolicy()

        Section {
            Toggle(
                OrbitL10n.tr("Auto-Failover on Quota Exhaustion"),
                isOn: Binding(
                    get: { policy.mode == "auto_after_opt_in" },
                    set: { enabled in
                        var next = policy
                        next.mode = enabled ? "auto_after_opt_in" : "manual"
                        if enabled { next.opt_in_confirmed = true }
                        Task { @MainActor in await saveFailoverPolicy(hostId: hostId, policy: next) }
                    }
                )
            )

            Picker(
                OrbitL10n.tr("New Session Account Strategy"),
                selection: Binding(
                    get: { policy.new_session_strategy },
                    set: { strategy in
                        var next = policy
                        next.new_session_strategy = strategy
                        Task { @MainActor in await saveFailoverPolicy(hostId: hostId, policy: next) }
                    }
                )
            ) {
                Text(OrbitL10n.tr("Default Account Slot")).tag("default_slot")
                Text(OrbitL10n.tr("Least-Used Weekly Quota")).tag("least_used_weekly")
            }

            Stepper(
                value: Binding(
                    get: { max(1, min(6, policy.max_burst_retries)) },
                    set: { retries in
                        var next = policy
                        next.max_burst_retries = retries
                        Task { @MainActor in await saveFailoverPolicy(hostId: hostId, policy: next) }
                    }
                ),
                in: 1...6
            ) {
                LabeledContent(OrbitL10n.tr("Transient Burst Retries"), value: "\(policy.max_burst_retries)")
            }

            Picker(
                OrbitL10n.tr("Spare Quota Probe Interval"),
                selection: Binding(
                    get: { policy.spare_probe_interval_secs },
                    set: { secs in
                        var next = policy
                        next.spare_probe_interval_secs = secs
                        Task { @MainActor in await saveFailoverPolicy(hostId: hostId, policy: next) }
                    }
                )
            ) {
                Text(OrbitL10n.tr("5 minutes")).tag(UInt64(300))
                Text(OrbitL10n.tr("15 minutes")).tag(UInt64(900))
                Text(OrbitL10n.tr("30 minutes")).tag(UInt64(1800))
                Text(OrbitL10n.tr("60 minutes")).tag(UInt64(3600))
            }
        } header: {
            Text(OrbitL10n.tr("Failover & Selection Policy"))
        }

        let nonAcpProviders = orderedMultiAccountProviders
        ForEach(nonAcpProviders, id: \.self) { providerSlug in
            let cap = accountsSnapshot?.capabilities.first(where: { $0.provider == providerSlug })
            let rawSlots = (accountsSnapshot?.slots ?? []).filter { $0.provider == providerSlug }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
            let sortedDomain = OrbitAccountsQuotaLogic.sortAccountSlots(
                rawSlots.map(\.toDomainSlotRecord),
                quotas: domainQuotas,
                nowMs: nowMs
            )
            let slotById = Dictionary(uniqueKeysWithValues: rawSlots.map { ($0.slot_id, $0) })
            let maxSlots = max(1, cap?.max_slots ?? 3)
            let canAddMore = (cap?.supported ?? true) && rawSlots.count < maxSlots
            let ffiProvider = OrbitMacAppStore.parseProviderKind(providerSlug) ?? .codex

            Section {
                if let reason = cap?.reason, !(cap?.supported ?? true) {
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                if sortedDomain.isEmpty {
                    HStack {
                        Text(OrbitL10n.tr("No accounts signed in for this provider."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if cap?.supported ?? true {
                            Button(OrbitL10n.tr("Sign In…")) {
                                activeLoginRequest = OrbitMacAccountLoginRequest(
                                    hostId: hostId,
                                    provider: ffiProvider,
                                    slotId: nil,
                                    methodId: nil,
                                    label: nil,
                                    switchAgentId: nil
                                )
                            }
                            .controlSize(.small)
                        }
                    }
                } else {
                    ForEach(sortedDomain) { domainSlot in
                        if let wireSlot = slotById[domainSlot.slotId] {
                            accountSlotRow(
                                hostId: hostId,
                                wireSlot: wireSlot,
                                domainSlot: domainSlot,
                                ffiProvider: ffiProvider,
                                nowMs: nowMs
                            )
                        }
                    }
                }
            } header: {
                HStack(spacing: 8) {
                    OrbitProviderIcon(provider: ffiProvider, size: 15)
                    Text(AgentsSafetyWireHelper.providerLabel(providerSlug))
                    AgentsSafetyBadge(text: "\(rawSlots.count)/\(maxSlots)")
                    Spacer()
                    if let supportedKinds = cap?.supported_isolation_kinds,
                       supportedKinds.contains("api_key") || supportedKinds.contains("gcp_adc") {
                        Button(OrbitL10n.tr("Manual Slot…")) {
                            manualSlotProvider = providerSlug
                            manualSlotLabel = ""
                            manualSlotIsolation = supportedKinds.contains("api_key") ? "api_key" : "gcp_adc"
                        }
                        .controlSize(.small)
                        .disabled(!canAddMore || isMutatingSlots)
                    }
                    Button {
                        activeLoginRequest = OrbitMacAccountLoginRequest(
                            hostId: hostId,
                            provider: ffiProvider,
                            slotId: nil,
                            methodId: nil,
                            label: nil,
                            switchAgentId: nil
                        )
                    } label: {
                        Label(OrbitL10n.tr("Add Account"), systemImage: "plus")
                    }
                    .controlSize(.small)
                    .disabled(!canAddMore || isMutatingSlots)
                }
            }
        }
    }

    private var orderedMultiAccountProviders: [String] {
        var result: [String] = []
        let canonical = OrbitAccountsQuotaLogic.multiAccountProviders
        for slug in canonical {
            if !result.contains(slug) { result.append(slug) }
        }
        for cap in (accountsSnapshot?.capabilities ?? []) where cap.provider != "acp" {
            if !result.contains(cap.provider) { result.append(cap.provider) }
        }
        return result
    }

    private func accountSlotRow(
        hostId: String,
        wireSlot: WireProviderAccountSlot,
        domainSlot: OrbitAccountSlotRecord,
        ffiProvider: FfiProviderKind,
        nowMs: Int64
    ) -> some View {
        let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(domainSlot)
        let remaining = OrbitAccountsQuotaLogic.getSlotRemainingPercent(slot: domainSlot, quotas: domainQuotas)
        let exhausted = OrbitAccountsQuotaLogic.isSlotExhausted(slot: domainSlot, quotas: domainQuotas, nowMs: nowMs)
        let isSystemDefault = domainSlot.isSystemDefault || domainSlot.slotId == OrbitAccountsQuotaLogic.defaultSlotId

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if domainSlot.isDefault {
                        AgentsSafetyBadge(text: OrbitL10n.tr("Default"), tone: .info)
                    }
                    if isSystemDefault {
                        AgentsSafetyBadge(text: OrbitL10n.tr("System"), tone: .neutral)
                    }
                    AgentsSafetyBadge(
                        text: authStateLabel(domainSlot.authState, exhausted: exhausted),
                        tone: authStateTone(domainSlot.authState, exhausted: exhausted)
                    )
                    if let remaining {
                        AgentsSafetyBadge(
                            text: "\(remaining)% left",
                            tone: remaining <= 10 ? .danger : (remaining <= 25 ? .warning : .success)
                        )
                    }
                }
                if let email = domainSlot.accountEmail, !email.isEmpty, email != displayName {
                    Text(email)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            if !domainSlot.isDefault {
                Menu(OrbitL10n.tr("Set Default")) {
                    Button(OrbitL10n.tr("New sessions only")) {
                        Task { @MainActor in
                            await setDefaultSlot(hostId: hostId, provider: wireSlot.provider, slotId: wireSlot.slot_id, scope: "new_only")
                        }
                    }
                    Button(OrbitL10n.tr("Blocked & idle sessions")) {
                        Task { @MainActor in
                            await setDefaultSlot(hostId: hostId, provider: wireSlot.provider, slotId: wireSlot.slot_id, scope: "blocked_and_idle")
                        }
                    }
                    Button(OrbitL10n.tr("All sessions")) {
                        Task { @MainActor in
                            await setDefaultSlot(hostId: hostId, provider: wireSlot.provider, slotId: wireSlot.slot_id, scope: "all")
                        }
                    }
                }
                .controlSize(.small)
                .disabled(isMutatingSlots)
            }

            Button(OrbitL10n.tr("Rename")) {
                renameTargetSlot = wireSlot
                renameLabelDraft = wireSlot.label
            }
            .controlSize(.small)
            .disabled(isMutatingSlots)

            Button(OrbitL10n.tr("Refresh Auth")) {
                activeLoginRequest = OrbitMacAccountLoginRequest(
                    hostId: hostId,
                    provider: ffiProvider,
                    slotId: wireSlot.slot_id,
                    methodId: nil,
                    label: wireSlot.label,
                    switchAgentId: nil
                )
            }
            .controlSize(.small)
            .disabled(isMutatingSlots)

            if !isSystemDefault {
                Button(role: .destructive) {
                    deleteTargetSlot = wireSlot
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .disabled(isMutatingSlots)
                .help(OrbitL10n.tr("Delete Account Slot"))
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Tab 3 — Hermes Credentials & Bridge Export

    @ViewBuilder
    private func hermesCredentialsSections(hostId: String) -> some View {
        let groups = hermesGroups
        let filteredGroups: [OrbitHermesCredentialGroup] = {
            if hermesPoolFilter == "all" { return groups }
            return groups.filter { $0.pool == hermesPoolFilter }
        }()

        Section {
            HStack(spacing: 10) {
                if !groups.isEmpty {
                    Picker(OrbitL10n.tr("Source Pool"), selection: $hermesPoolFilter) {
                        Text(OrbitL10n.tr("All Pools")).tag("all")
                        ForEach(groups) { group in
                            Text("\(group.label) (\(group.credentials.count))").tag(group.pool)
                        }
                    }
                    .frame(maxWidth: 260)
                }
                Spacer()
                Button {
                    isAddHermesSheetPresented = true
                } label: {
                    Label(OrbitL10n.tr("Add Hermes Credential…"), systemImage: "plus")
                }
                .controlSize(.small)
                .disabled(isMutatingSlots)
            }

            if filteredGroups.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("No Hermes provider credentials configured yet."))
                        .font(.system(size: 13, weight: .medium))
                    Text(OrbitL10n.tr("Connect OpenAI Codex, Anthropic, OpenRouter, Nous, Google Gemini, or custom endpoints for Hermes sessions."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(filteredGroups) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(group.label)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                            AgentsSafetyBadge(text: group.pool)
                            Spacer()
                            if let method = group.loginMethod {
                                Button(OrbitL10n.tr("Sign In Another…")) {
                                    launchHermesLogin(hostId: hostId, method: method)
                                }
                                .controlSize(.small)
                            }
                        }
                        ForEach(group.credentials) { cred in
                            let wireSlot = accountsSnapshot?.slots.first(where: { $0.provider == "acp" && $0.slot_id == cred.slotId })
                            let authState = OrbitAccountSlotAuthState(rawValue: wireSlot?.auth_state ?? "ready") ?? .ready
                            HStack(spacing: 10) {
                                Image(systemName: cred.isolationKind == "api_key" ? "key.fill" : "person.badge.key.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(cred.label)
                                            .font(.system(size: 13, weight: .medium))
                                        AgentsSafetyBadge(
                                            text: cred.isolationKind == "api_key" ? "API Key" : "OAuth",
                                            tone: .neutral
                                        )
                                        if cred.isDefault {
                                            AgentsSafetyBadge(text: OrbitL10n.tr("Active"), tone: .info)
                                        }
                                        AgentsSafetyBadge(
                                            text: authStateLabel(authState, exhausted: authState == .exhausted),
                                            tone: authStateTone(authState, exhausted: authState == .exhausted)
                                        )
                                    }
                                    Text(cred.slotId)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !cred.isDefault {
                                    Button(OrbitL10n.tr("Set Active")) {
                                        Task { @MainActor in
                                            await setDefaultSlot(hostId: hostId, provider: "acp", slotId: cred.slotId, scope: nil)
                                        }
                                    }
                                    .controlSize(.small)
                                    .disabled(isMutatingSlots)
                                }
                                if let wireSlot {
                                    Button(role: .destructive) {
                                        deleteTargetSlot = wireSlot
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .controlSize(.small)
                                    .disabled(isMutatingSlots)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Hermes Source Pools & Credentials"))
        }

        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("External Hermes Gateway Bridge"))
                        .font(.system(size: 13, weight: .medium))
                    Text(OrbitL10n.tr("Export MCP HTTP YAML, ACP toolset config, SOUL.md, and SKILL.md snippets for connecting an external Hermes Gateway."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { @MainActor in await exportHermesBridge(hostId: hostId) }
                } label: {
                    if isExportingBridge {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(OrbitL10n.tr("Export Bridge Config…"), systemImage: "doc.text")
                    }
                }
                .disabled(isExportingBridge)
            }
        } header: {
            Text(OrbitL10n.tr("Hermes Bridge Configuration"))
        }
    }

    // MARK: Sheets & Helpers

    private func renameSlotSheet(slot: WireProviderAccountSlot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Rename Account Slot"))
                .font(.headline)
            TextField(OrbitL10n.tr("Display label"), text: $renameLabelDraft)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    renameTargetSlot = nil
                }
                Button(OrbitL10n.tr("Save")) {
                    guard let hid = resolvedHostId else { return }
                    let label = renameLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty else { return }
                    Task { @MainActor in
                        await renameSlot(hostId: hid, slot: slot, newLabel: label)
                        renameTargetSlot = nil
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(renameLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func manualSlotCreationSheet(hostId: String, provider: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.fmt("Create Manual %@ Slot", AgentsSafetyWireHelper.providerLabel(provider)))
                .font(.headline)
            TextField(OrbitL10n.tr("Account label (e.g. Work API)"), text: $manualSlotLabel)
                .textFieldStyle(.roundedBorder)
            Picker(OrbitL10n.tr("Isolation Kind"), selection: $manualSlotIsolation) {
                Text(OrbitL10n.tr("API Key")).tag("api_key")
                Text(OrbitL10n.tr("GCP Application Default Credentials")).tag("gcp_adc")
                Text(OrbitL10n.tr("Isolated Env Dir")).tag("env_dir")
            }
            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    manualSlotProvider = nil
                }
                Button(OrbitL10n.tr("Create Slot")) {
                    let label = manualSlotLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty else { return }
                    let isolation = manualSlotIsolation
                    manualSlotProvider = nil
                    Task { @MainActor in
                        await createManualSlot(hostId: hostId, provider: provider, label: label, isolationKind: isolation)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(manualSlotLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func addHermesLoginSheet(hostId: String) -> some View {
        let methods = dynamicHermesLoginMethods
        let q = hermesSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? methods : methods.filter {
            $0.name.lowercased().contains(q) || $0.id.lowercased().contains(q) || $0.shortName.lowercased().contains(q)
        }
        let oauthMethods = filtered.filter { !$0.isApiKey }
        let apiKeyMethods = filtered.filter { $0.isApiKey }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(OrbitL10n.tr("Connect Hermes Provider"))
                    .font(.headline)
                Spacer()
                Button(OrbitL10n.tr("Close")) {
                    isAddHermesSheetPresented = false
                }
            }
            TextField(OrbitL10n.tr("Filter providers (Codex, Anthropic, OpenRouter, Gemini…)"), text: $hermesSearchQuery)
                .textFieldStyle(.roundedBorder)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !oauthMethods.isEmpty {
                        Text("OAuth")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(oauthMethods) { method in
                            hermesMethodPickerRow(hostId: hostId, method: method)
                        }
                    }
                    if !apiKeyMethods.isEmpty {
                        Text("API Key")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(apiKeyMethods) { method in
                            hermesMethodPickerRow(hostId: hostId, method: method)
                        }
                    }
                }
            }
            .frame(height: 240)

            OrbitMacHairline()

            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Custom endpoint slug (e.g. my-proxy)"), text: $hermesCustomSlugDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add Custom")) {
                    let slug = hermesCustomSlugDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !slug.isEmpty else { return }
                    let fullId = slug.hasPrefix("custom:") ? slug : "custom:\(slug)"
                    let customMethod = OrbitHermesLoginMethod(
                        id: fullId,
                        name: slug,
                        shortName: slug,
                        isApiKey: true,
                        acceptsCodeInput: true,
                        requiresPlugin: nil,
                        isCustom: true
                    )
                    hermesCustomSlugDraft = ""
                    isAddHermesSheetPresented = false
                    launchHermesLogin(hostId: hostId, method: customMethod)
                }
                .disabled(hermesCustomSlugDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func hermesMethodPickerRow(hostId: String, method: OrbitHermesLoginMethod) -> some View {
        Button {
            isAddHermesSheetPresented = false
            launchHermesLogin(hostId: hostId, method: method)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(method.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(method.id)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let plugin = method.requiresPlugin, !plugin.isEmpty {
                    AgentsSafetyBadge(text: "Plugin: \(plugin)", tone: .warning)
                }
                AgentsSafetyBadge(text: method.isApiKey ? "API Key" : "OAuth", tone: method.isApiKey ? .neutral : .info)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func launchHermesLogin(hostId: String, method: OrbitHermesLoginMethod) {
        activeLoginRequest = OrbitMacAccountLoginRequest(
            hostId: hostId,
            provider: .acp,
            slotId: "hermes:\(method.id)",
            methodId: method.isApiKey ? "api_key:\(method.id)" : method.id,
            label: method.name,
            switchAgentId: nil
        )
    }

    private func affectedSessionCount(for slot: WireProviderAccountSlot) -> Int {
        guard let agents = hostDetail?.agents else { return 0 }
        return agents.filter { agent in
            agent.archivedAtRfc3339 == nil
                && AgentsSafetyWireHelper.providerSlug(agent.provider) == slot.provider
        }.count
    }

    private func shortDateLabel(_ raw: String) -> String {
        if raw.count >= 10 {
            return String(raw.suffix(5))
        }
        return raw
    }

    private func computeBreakdownRows(
        from insights: FfiUsageInsightsSnapshot,
        dimension: BreakdownDimension
    ) -> [SpendChartRow] {
        let total = max(insights.totalCostUsd, 0.000001)
        switch dimension {
        case .provider:
            var agg: [String: (cost: Double, tokens: UInt64, turns: UInt32)] = [:]
            for item in insights.byModel {
                let key = item.provider.isEmpty ? "unknown" : item.provider
                let tok = item.inputTokens + item.outputTokens + item.cacheReadTokens + item.cacheWriteTokens
                let prev = agg[key] ?? (0, 0, 0)
                agg[key] = (prev.cost + item.costUsd, prev.tokens + tok, prev.turns + item.turns)
            }
            return agg.map { key, val in
                SpendChartRow(
                    id: "prov:\(key)",
                    label: AgentsSafetyWireHelper.providerLabel(key),
                    subtitle: nil,
                    costUsd: val.cost,
                    tokens: val.tokens,
                    turns: val.turns,
                    sharePct: (val.cost / total) * 100.0
                )
            }
            .sorted { $0.costUsd > $1.costUsd }

        case .model:
            return insights.byModel.map { item in
                let tok = item.inputTokens + item.outputTokens + item.cacheReadTokens + item.cacheWriteTokens
                return SpendChartRow(
                    id: "model:\(item.provider)::\(item.model)",
                    label: item.model.isEmpty ? OrbitL10n.tr("Default Model") : item.model,
                    subtitle: AgentsSafetyWireHelper.providerLabel(item.provider),
                    costUsd: item.costUsd,
                    tokens: tok,
                    turns: item.turns,
                    sharePct: (item.costUsd / total) * 100.0
                )
            }
            .sorted { $0.costUsd > $1.costUsd }

        case .project:
            return insights.byProject.map { item in
                let base = OrbitPathLogic.basename(item.workspaceCwd)
                return SpendChartRow(
                    id: "proj:\(item.workspaceCwd)",
                    label: base.isEmpty ? item.workspaceCwd : base,
                    subtitle: OrbitPathLogic.compactPath(item.workspaceCwd),
                    costUsd: item.costUsd,
                    tokens: item.totalTokens,
                    turns: item.turns,
                    sharePct: (item.costUsd / total) * 100.0
                )
            }
            .sorted { $0.costUsd > $1.costUsd }
        }
    }

    private func authStateLabel(_ state: OrbitAccountSlotAuthState, exhausted: Bool) -> String {
        if exhausted { return OrbitL10n.tr("Exhausted") }
        switch state {
        case .ready: return OrbitL10n.tr("Ready")
        case .exhausted: return OrbitL10n.tr("Exhausted")
        case .authRequired: return OrbitL10n.tr("Re-auth Required")
        case .unauthenticated: return OrbitL10n.tr("Signed Out")
        case .cooldown: return OrbitL10n.tr("Cooldown")
        case .unknown: return OrbitL10n.tr("Unknown")
        }
    }

    private func authStateTone(_ state: OrbitAccountSlotAuthState, exhausted: Bool) -> AgentsSafetyBadgeTone {
        if exhausted { return .danger }
        switch state {
        case .ready: return .success
        case .exhausted: return .danger
        case .authRequired, .cooldown: return .warning
        case .unauthenticated, .unknown: return .neutral
        }
    }

    // MARK: Async RPCs (Strictly Off-Main via OrbitCoreExecutor)

    private func loadAll(hostId: String) async {
        guard let core = store.session?.core else { return }
        isLoading = true
        errorMessage = nil
        let days = UInt32(selectedDays)

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            }
            group.addTask { @MainActor in
                do {
                    let insights = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.getUsageInsights(hostId: hostId, days: days)
                    }
                    self.usageInsights = insights
                } catch {
                    self.errorMessage = error.localizedDescription
                }
            }
            group.addTask { @MainActor in
                do {
                    let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.listAccountSlotsJson(hostId: hostId)
                    }
                    if let data = raw.data(using: .utf8) {
                        let decoded = try JSONDecoder().decode(WireAccountSlotsSnapshotView.self, from: data)
                        self.accountsSnapshot = decoded
                    }
                } catch {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
        isLoading = false
    }

    private func refreshQuotasNow(hostId: String) async {
        guard let core = store.session?.core else { return }
        isRefreshingQuotas = true
        defer { isRefreshingQuotas = false }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.refreshQuotas(hostId: hostId)
        }
        await loadAll(hostId: hostId)
        store.showToast(OrbitL10n.tr("Quotas refreshed"), style: .success)
    }

    private func saveFailoverPolicy(hostId: String, policy: WireAccountFailoverPolicy) async {
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer { isMutatingSlots = false }
        do {
            let encoded = try JSONEncoder().encode(policy)
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setAccountFailoverPolicyJson(hostId: hostId, policyJson: json)
            }
            if let data = raw.data(using: .utf8) {
                accountsSnapshot = try JSONDecoder().decode(WireAccountSlotsSnapshotView.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Updated failover policy"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func setDefaultSlot(hostId: String, provider: String, slotId: String, scope: String?) async {
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer { isMutatingSlots = false }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                if let scope {
                    return try core.setDefaultAccountSlotWithScopeJson(
                        hostId: hostId,
                        provider: provider,
                        slotId: slotId,
                        migrationScope: scope
                    )
                }
                return try core.setDefaultAccountSlotJson(hostId: hostId, provider: provider, slotId: slotId)
            }
            if let data = raw.data(using: .utf8) {
                accountsSnapshot = try JSONDecoder().decode(WireAccountSlotsSnapshotView.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Updated default account"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func renameSlot(hostId: String, slot: WireProviderAccountSlot, newLabel: String) async {
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer { isMutatingSlots = false }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.renameAccountSlotJson(
                    hostId: hostId,
                    provider: slot.provider,
                    slotId: slot.slot_id,
                    label: newLabel
                )
            }
            if let data = raw.data(using: .utf8) {
                accountsSnapshot = try JSONDecoder().decode(WireAccountSlotsSnapshotView.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Renamed account slot"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deleteSlot(hostId: String, slot: WireProviderAccountSlot) async {
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer {
            isMutatingSlots = false
            deleteTargetSlot = nil
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteAccountSlotJson(hostId: hostId, provider: slot.provider, slotId: slot.slot_id)
            }
            if let data = raw.data(using: .utf8) {
                accountsSnapshot = try JSONDecoder().decode(WireAccountSlotsSnapshotView.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Deleted account slot"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func createManualSlot(hostId: String, provider: String, label: String, isolationKind: String) async {
        guard let core = store.session?.core else { return }
        isMutatingSlots = true
        defer { isMutatingSlots = false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.createAccountSlotJson(
                    hostId: hostId,
                    provider: provider,
                    label: label,
                    isolationKind: isolationKind
                )
            }
            await loadAll(hostId: hostId)
            store.showToast(OrbitL10n.tr("Created account slot"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func exportHermesBridge(hostId: String) async {
        guard let desktop = store.session?.desktop else { return }
        isExportingBridge = true
        defer { isExportingBridge = false }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.exportHermesBridgeConfigJson(hostId: hostId)
            }
            guard let data = raw.data(using: .utf8) else { return }
            hermesBridgeBundle = try JSONDecoder().decode(WireHermesBridgeBundle.self, from: data)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct UsageKpiTile: View {
    let title: String
    let value: String
    let tone: AgentsSafetyBadgeTone

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        OrbitMacSurfaceCard(cornerRadius: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Text(value)
                    .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private var valueColor: Color {
        switch tone {
        case .success: return palette.direct
        case .warning: return palette.warning
        case .danger: return palette.danger
        case .info: return palette.accentSky
        case .neutral: return palette.fgPrimary
        }
    }
}

private struct QuotaProviderCard: View {
    let quota: FfiProviderQuota
    let forecasts: [FfiQuotaDepletionForecast]
    let onRetry: () -> Void

    @Environment(\.orbitPalette) private var palette

    private var providerSlug: String {
        AgentsSafetyWireHelper.providerSlug(quota.provider)
    }

    private var windowGroups: [OrbitQuotaWindowGroup] {
        let records = quota.windows.map { w in
            let resetMs = AgentsSafetyWireHelper.parseIso8601Date(w.resetsAtRfc3339).map {
                Int64($0.timeIntervalSince1970 * 1000.0)
            }
            return OrbitQuotaWindowRecord(
                label: w.label,
                usedPercent: Double(w.usedPercent),
                unknown: w.unknown,
                resetsAtMs: resetMs
            )
        }
        return OrbitAccountsQuotaLogic.groupQuotaWindows(provider: providerSlug, windows: records)
    }

    var body: some View {
        OrbitMacSurfaceCard(cornerRadius: 11) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    OrbitProviderIcon(provider: quota.provider, size: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(quota.providerLabel)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        if let label = quota.accountLabel, !label.isEmpty {
                            Text(label)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    AgentsSafetyBadge(text: statusLabel, tone: statusTone)
                }

                if let err = quota.error, !err.isEmpty {
                    HStack(spacing: 8) {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.danger)
                            .lineLimit(2)
                        Spacer()
                        Button(OrbitL10n.tr("Retry"), action: onRetry)
                            .controlSize(.mini)
                    }
                } else {
                    ForEach(Array(windowGroups.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 7) {
                            if let groupName = group.group {
                                Text(groupName)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            ForEach(Array(group.windows.enumerated()), id: \.offset) { _, parsed in
                                quotaWindowBar(parsed: parsed)
                            }
                        }
                    }
                }

                if let credits = quota.creditsRemaining {
                    OrbitMacHairline()
                    HStack {
                        Text(OrbitL10n.tr("Credits Remaining"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                        Text(AgentsSafetyWireHelper.formatUsd(credits))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                    }
                }
            }
            .padding(12)
        }
    }

    private func quotaWindowBar(parsed: OrbitParsedQuotaWindow) -> some View {
        let used = max(0.0, min(100.0, parsed.window.usedPercent))
        let remaining = max(0.0, min(100.0, 100.0 - used))
        let matchingFfi = quota.windows.first(where: { $0.label == parsed.rawLabel })
        let resetCountdown = AgentsSafetyWireHelper.formatResetCountdown(matchingFfi?.resetsAtRfc3339)
        let forecast = resolveForecast(parsed: parsed, resetRfc3339: matchingFfi?.resetsAtRfc3339)
        let barColor: Color = {
            if parsed.window.unknown { return palette.fgMuted }
            if remaining <= 10 { return palette.danger }
            if remaining <= 25 { return palette.warning }
            return palette.direct
        }()

        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(parsed.fallbackLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Spacer()
                Text(parsed.window.unknown ? "—" : "\(Int(remaining.rounded()))% left")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(barColor)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.subtleFill)
                    if !parsed.window.unknown {
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(4, geo.size.width * CGFloat(remaining / 100.0)))
                    }
                }
            }
            .frame(height: 5)

            HStack(spacing: 6) {
                if let resetCountdown {
                    Text(resetCountdown)
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                if let forecast, forecast.willDepleteBeforeReset {
                    Text(OrbitL10n.fmt(
                        "Depletes ~%@",
                        AgentsSafetyWireHelper.formatHours(forecast.estimatedHoursUntilDepletion)
                    ))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.warning)
                }
            }
        }
    }

    private func resolveForecast(
        parsed: OrbitParsedQuotaWindow,
        resetRfc3339: String?
    ) -> OrbitDepletionForecast? {
        if let server = forecasts.first(where: {
            $0.provider == providerSlug
                && $0.windowLabel.lowercased() == parsed.rawLabel.lowercased()
                && ($0.accountSlotId == quota.accountSlotId || $0.accountSlotId == nil)
        }) {
            return OrbitDepletionForecast(
                remainingPercent: server.remainingPercent,
                burnRatePercentPerHour: server.burnRatePctPerHour,
                estimatedHoursUntilDepletion: Double(server.estimatedDepletionSecs ?? 0) / 3600.0,
                willDepleteBeforeReset: server.likelyToExhaustBeforeReset
            )
        }
        guard !parsed.window.unknown,
              parsed.window.usedPercent > 0,
              let resetDate = AgentsSafetyWireHelper.parseIso8601Date(resetRfc3339) else {
            return nil
        }
        let resetsInHours = resetDate.timeIntervalSinceNow / 3600.0
        let totalWindowHours: Double = OrbitAccountsQuotaLogic.isWeeklyQuotaWindow(parsed.window) ? 168.0 : 5.0
        let elapsedHours = max(0.25, totalWindowHours - max(0, resetsInHours))
        return OrbitAccountsQuotaLogic.estimateDepletionForecast(
            usedPercent: parsed.window.usedPercent,
            elapsedHours: elapsedHours,
            resetsInHours: resetsInHours > 0 ? resetsInHours : nil
        )
    }

    private var statusLabel: String {
        switch quota.status {
        case .ready: return OrbitL10n.tr("Live")
        case .unauthenticated: return OrbitL10n.tr("Signed Out")
        case .unsupportedAuth: return OrbitL10n.tr("API Key")
        case .error: return OrbitL10n.tr("Error")
        }
    }

    private var statusTone: AgentsSafetyBadgeTone {
        switch quota.status {
        case .ready: return .success
        case .unauthenticated, .unsupportedAuth: return .neutral
        case .error: return .danger
        }
    }
}

private struct HermesBridgeExportSheet: View {
    let bundle: WireHermesBridgeBundle
    let onDismiss: () -> Void

    private enum SnippetTab: String, CaseIterable, Identifiable {
        case mcpYaml = "MCP YAML"
        case acpToolset = "ACP Toolset"
        case soulMd = "SOUL.md"
        case skillMd = "SKILL.md"
        var id: String { rawValue }
    }

    @State private var tab: SnippetTab = .mcpYaml
    @State private var copied: Bool = false

    private var activeSnippet: String {
        switch tab {
        case .mcpYaml: return bundle.mcp_yaml_snippet
        case .acpToolset: return bundle.acp_toolset_yaml_snippet
        case .soulMd: return bundle.soul_md_template
        case .skillMd: return bundle.skill_md_template
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Hermes Bridge Configuration"))
                        .font(.headline)
                    Text("\(bundle.host_name) · \(bundle.mcp_http_url)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button(copied ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Snippet")) {
                    AgentsSafetyWireHelper.copyToPasteboard(activeSnippet)
                    copied = true
                }
                .controlSize(.small)
                Button(OrbitL10n.tr("Done"), action: onDismiss)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            Picker("", selection: $tab) {
                ForEach(SnippetTab.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: tab) { _, _ in copied = false }

            ScrollView {
                Text(verbatim: activeSnippet)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .frame(minHeight: 300)
        }
        .padding(20)
        .frame(width: 640, height: 460)
    }
}

// MARK: - 2. OrbitAccountLoginSheet (Guided OAuth, Device-Code, Remote-Loopback & API-Key Login)

public struct OrbitAccountLoginSheet: View {
    @Bindable var store: OrbitMacAppStore
    let request: OrbitMacAccountLoginRequest
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette

    @State private var loginSession: WireAccountLoginSession?
    @State private var isStarting: Bool = false
    @State private var isSubmittingCode: Bool = false
    @State private var isSwitchingAfterLogin: Bool = false
    @State private var codeOrKeyDraft: String = ""
    @State private var errorMessage: String?
    @State private var copiedKind: String?
    @State private var openedBrowserUrl: String?
    @State private var didHandleCompletion: Bool = false
    @State private var initialReadySlotIds: Set<String> = []
    @State private var initialUpdatedAtBySlotId: [String: Int64] = [:]
    @State private var initialIdentityBySlotId: [String: String] = [:]
    @State private var cancelledSessionIds: Set<String> = []
    @State private var authModeOverride: String?
    @State private var customLabelDraft: String = ""

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacAccountLoginRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
    }

    private var isHermesRequest: Bool {
        request.provider == .acp || (request.slotId ?? "").hasPrefix("hermes:")
    }

    private var resolvedIsolationKind: String {
        if let override = authModeOverride { return override }
        if let methodId = request.methodId, methodId.hasPrefix("api_key:") {
            return "api_key"
        }
        return "env_dir"
    }

    private var resolvedSlotId: String? {
        if let explicit = request.slotId, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        if isHermesRequest, let methodId = request.methodId {
            let clean = methodId.hasPrefix("api_key:") ? String(methodId.dropFirst("api_key:".count)) : methodId
            return "hermes:\(clean)"
        }
        return nil
    }

    private var isLocalHost: Bool {
        if let card = store.fleet.hosts.first(where: { $0.hostId == request.hostId }) {
            return card.isLocal
        }
        return store.fleet.detail(forHostId: request.hostId)?.host.isLocal ?? false
    }

    private var effectiveStatus: String {
        if let status = loginSession?.status { return status }
        return errorMessage != nil ? "failed" : "starting"
    }

    private var isWaiting: Bool {
        effectiveStatus == "starting" || effectiveStatus == "waiting_for_browser"
    }

    private var isRemoteManualLoopback: Bool {
        AgentsSafetyWireHelper.isRemoteLoopbackManualFallback(
            authUrl: loginSession?.auth_url,
            needsCodeInput: loginSession?.needs_code_input ?? false,
            isLocalHost: isLocalHost
        )
    }

    private var headerTitle: String {
        if isHermesRequest {
            let suffix = request.label ?? request.methodId ?? "Hermes"
            return OrbitL10n.fmt("Sign in to Hermes · %@", suffix)
        }
        return OrbitL10n.fmt(
            "Sign in to %@",
            AgentsSafetyWireHelper.providerLabel(AgentsSafetyWireHelper.providerSlug(request.provider))
        )
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                OrbitProviderIcon(provider: request.provider, size: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.system(size: 16, weight: .semibold))
                    Text(isLocalHost
                         ? OrbitL10n.tr("Credentials stay strictly isolated on this host.")
                         : OrbitL10n.tr("Credentials stay strictly isolated on the remote host."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                AgentsSafetyBadge(text: statusBadgeText, tone: statusBadgeTone)
            }

            if !isHermesRequest && (effectiveStatus == "failed" || loginSession == nil) {
                HStack(spacing: 10) {
                    Picker(OrbitL10n.tr("Auth Mode"), selection: Binding(
                        get: { resolvedIsolationKind },
                        set: { next in
                            authModeOverride = next
                            Task { @MainActor in await startLoginSession() }
                        }
                    )) {
                        Text(OrbitL10n.tr("OAuth / Browser")).tag("env_dir")
                        Text(OrbitL10n.tr("API Key")).tag("api_key")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 260)

                    TextField(OrbitL10n.tr("Optional alias"), text: $customLabelDraft)
                        .textFieldStyle(.roundedBorder)
                }
            }

            if let errorMessage {
                AgentsSafetyErrorBanner(
                    message: errorMessage,
                    onRetry: { Task { @MainActor in await startLoginSession() } }
                )
            }

            loginContentCard

            HStack {
                if effectiveStatus == "failed" || effectiveStatus == "duplicate_account" || effectiveStatus == "cancelled" {
                    Button(OrbitL10n.tr("Try Again")) {
                        Task { @MainActor in await startLoginSession() }
                    }
                }
                Spacer()
                if effectiveStatus == "completed" {
                    Button(OrbitL10n.tr("Done")) {
                        onDismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSwitchingAfterLogin)
                } else {
                    Button(OrbitL10n.tr("Cancel")) {
                        Task { @MainActor in await cancelAndDismiss() }
                    }
                    .disabled(isSwitchingAfterLogin)
                }
            }
        }
        .padding(22)
        .frame(width: 480)
        .task(id: request.id) {
            customLabelDraft = request.label ?? ""
            await startLoginSession()
        }
        .task(id: "\(loginSession?.session_id ?? "")::\(effectiveStatus)") {
            guard isWaiting, let session = loginSession else { return }
            await pollForOutOfBandCompletion(session: session)
        }
        .onDisappear {
            guard isWaiting,
                  let session = loginSession,
                  !cancelledSessionIds.contains(session.session_id),
                  let desktop = store.session?.desktop else {
                return
            }
            let targetHostId = request.hostId
            let targetSessionId = session.session_id
            cancelledSessionIds.insert(targetSessionId)
            Task.detached(priority: .utility) {
                do {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.cancelAccountSlotLoginJson(hostId: targetHostId, sessionId: targetSessionId)
                    }
                } catch {
                    // Best-effort cleanup on sheet dismissal; daemon session may already have completed or timed out.
                }
            }
        }
    }

    @ViewBuilder
    private var loginContentCard: some View {
        OrbitMacSurfaceCard(cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 12) {
                if isStarting && loginSession == nil {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Initializing guided login session on host…"))
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .padding(.vertical, 8)
                } else if effectiveStatus == "completed" {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(palette.direct)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OrbitL10n.tr("Account Connected"))
                                .font(.system(size: 14, weight: .semibold))
                            let identity = loginSession?.account_email ?? loginSession?.slot_id ?? request.label ?? "Account"
                            Text(identity)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if isSwitchingAfterLogin {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(OrbitL10n.tr("Switching conversation to new account…"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if effectiveStatus == "duplicate_account" {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "person.2.slash.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(palette.warning)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(OrbitL10n.tr("Account Already Signed In"))
                                .font(.system(size: 13, weight: .semibold))
                            Text(loginSession?.detail ?? OrbitL10n.tr("This identity already exists in another slot on this host."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let session = loginSession {
                    if let detail = session.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgSecondary)
                    }

                    if let deviceCode = session.device_code, !deviceCode.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(OrbitL10n.tr("Device Verification Code"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                            HStack {
                                Text(deviceCode)
                                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                                    .textSelection(.enabled)
                                Spacer()
                                Button {
                                    AgentsSafetyWireHelper.copyToPasteboard(deviceCode)
                                    copiedKind = "code"
                                    store.showToast(OrbitL10n.tr("Copied device code"), style: .success)
                                } label: {
                                    Label(
                                        copiedKind == "code" ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Code"),
                                        systemImage: copiedKind == "code" ? "checkmark" : "doc.on.doc"
                                    )
                                }
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }

                    if let authUrl = session.auth_url, !authUrl.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            if isRemoteManualLoopback {
                                Text(OrbitL10n.tr("Remote host OAuth requires manual callback paste: open the link below, complete sign-in, and paste the redirected localhost URL back here."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.warning)
                            }
                            HStack(spacing: 8) {
                                Button {
                                    if let url = OrbitSettingsURLGuard.validatedWebURL(authUrl) {
                                        NSWorkspace.shared.open(url)
                                    } else {
                                        store.showToast(
                                            OrbitL10n.tr("Blocked invalid or unsafe sign-in URL"),
                                            style: .warning
                                        )
                                    }
                                } label: {
                                    Label(OrbitL10n.tr("Open Sign-In in Browser"), systemImage: "safari")
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button {
                                    AgentsSafetyWireHelper.copyToPasteboard(authUrl)
                                    copiedKind = "url"
                                    store.showToast(OrbitL10n.tr("Copied sign-in URL"), style: .success)
                                } label: {
                                    Label(
                                        copiedKind == "url" ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Link"),
                                        systemImage: copiedKind == "url" ? "checkmark" : "link"
                                    )
                                }
                                .controlSize(.small)
                            }
                            Text(authUrl)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(2)
                                .textSelection(.enabled)
                        }
                    }

                    let showKeyOrCodeInput = (session.needs_code_input ?? false) || resolvedIsolationKind == "api_key"
                    if isWaiting && showKeyOrCodeInput {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(resolvedIsolationKind == "api_key"
                                 ? OrbitL10n.tr("Enter Provider API Key")
                                 : (isRemoteManualLoopback
                                    ? OrbitL10n.tr("Paste Redirected Callback URL")
                                    : OrbitL10n.tr("Enter Verification Code or Callback URL")))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                            HStack(spacing: 8) {
                                if resolvedIsolationKind == "api_key" {
                                    SecureField("sk-…", text: $codeOrKeyDraft)
                                        .textFieldStyle(.roundedBorder)
                                } else {
                                    TextField("http://127.0.0.1:… or code", text: $codeOrKeyDraft)
                                        .textFieldStyle(.roundedBorder)
                                }
                                Button(OrbitL10n.tr("Submit")) {
                                    Task { @MainActor in await submitCodeOrKey() }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(isSubmittingCode || codeOrKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    } else if isWaiting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(OrbitL10n.tr("Waiting for browser authorization to finish…"))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgSecondary)
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    private var statusBadgeText: String {
        switch effectiveStatus {
        case "starting": return OrbitL10n.tr("Starting")
        case "waiting_for_browser": return OrbitL10n.tr("Waiting")
        case "completed": return OrbitL10n.tr("Connected")
        case "duplicate_account": return OrbitL10n.tr("Duplicate")
        case "cancelled": return OrbitL10n.tr("Cancelled")
        default: return OrbitL10n.tr("Error")
        }
    }

    private var statusBadgeTone: AgentsSafetyBadgeTone {
        switch effectiveStatus {
        case "completed": return .success
        case "duplicate_account", "waiting_for_browser", "starting": return .warning
        case "failed": return .danger
        default: return .neutral
        }
    }

    private func startLoginSession() async {
        guard let core = store.session?.core, let desktop = store.session?.desktop else { return }
        await cancelActiveLoginSessionIfNeeded()
        isStarting = true
        errorMessage = nil
        loginSession = nil
        didHandleCompletion = false
        openedBrowserUrl = nil

        let hostId = request.hostId
        let providerSlug = AgentsSafetyWireHelper.providerSlug(request.provider)
        let providerJson = AgentsSafetyWireHelper.jsonQuoted(providerSlug)
        let slotId = resolvedSlotId
        let labelTrimmed = customLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let labelArg = labelTrimmed.isEmpty ? request.label : labelTrimmed
        let isolationJson = AgentsSafetyWireHelper.jsonQuoted(resolvedIsolationKind)
        let remoteMode = !isLocalHost

        // Snapshot currently ready slots and their timestamps/identities before starting so
        // polling detects newly authorized or re-authenticated slots without false positives.
        do {
            let rawBefore = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listAccountSlotsJson(hostId: hostId)
            }
            if let dataBefore = rawBefore.data(using: .utf8) {
                let decodedBefore = try JSONDecoder().decode(WireAccountSlotsSnapshotView.self, from: dataBefore)
                let matchingSlots = decodedBefore.slots.filter { $0.provider == providerSlug }
                initialReadySlotIds = Set(
                    matchingSlots
                        .filter { ($0.auth_state ?? "") == "ready" }
                        .map(\.slot_id)
                )
                var updatedMap: [String: Int64] = [:]
                var identityMap: [String: String] = [:]
                for slot in matchingSlots {
                    updatedMap[slot.slot_id] = slot.freshnessTimestampMs
                    identityMap[slot.slot_id] = slot.identityFingerprint
                }
                initialUpdatedAtBySlotId = updatedMap
                initialIdentityBySlotId = identityMap
            }
        } catch {
            initialReadySlotIds = []
            initialUpdatedAtBySlotId = [:]
            initialIdentityBySlotId = [:]
        }

        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.startAccountSlotLoginJson(
                    hostId: hostId,
                    providerJson: providerJson,
                    slotId: slotId,
                    label: labelArg,
                    isolationKindJson: isolationJson,
                    remoteMode: remoteMode
                )
            }
            guard let data = raw.data(using: .utf8) else { return }
            let started = try JSONDecoder().decode(WireAccountLoginSession.self, from: data)
            loginSession = started
            if let err = started.error, !err.isEmpty {
                errorMessage = err
            }
            maybeAutoOpenBrowser(for: started)
            if started.status == "completed" {
                await handleCompletion(session: started)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isStarting = false
    }

    private func maybeAutoOpenBrowser(for session: WireAccountLoginSession) {
        guard session.status == "starting" || session.status == "waiting_for_browser",
              let rawUrl = session.auth_url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawUrl.isEmpty,
              openedBrowserUrl != rawUrl,
              !AgentsSafetyWireHelper.isRemoteLoopbackManualFallback(
                  authUrl: rawUrl,
                  needsCodeInput: session.needs_code_input ?? false,
                  isLocalHost: isLocalHost
              ),
              let url = OrbitSettingsURLGuard.validatedWebURL(rawUrl) else {
            return
        }
        openedBrowserUrl = rawUrl
        NSWorkspace.shared.open(url)
    }

    private func submitCodeOrKey() async {
        guard let desktop = store.session?.desktop, let session = loginSession else { return }
        let code = codeOrKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        isSubmittingCode = true
        errorMessage = nil
        let hostId = request.hostId
        let sessionId = session.session_id

        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.submitAccountSlotLoginCodeJson(hostId: hostId, sessionId: sessionId, code: code)
            }
            if let data = raw.data(using: .utf8) {
                let updated = try JSONDecoder().decode(WireAccountLoginSession.self, from: data)
                loginSession = updated
                codeOrKeyDraft = ""
                if let err = updated.error, !err.isEmpty {
                    errorMessage = err
                }
                if updated.status == "completed" {
                    await handleCompletion(session: updated)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
        isSubmittingCode = false
    }

    private func pollForOutOfBandCompletion(session: WireAccountLoginSession) async {
        guard let core = store.session?.core else { return }
        let hostId = request.hostId
        let targetProvider = session.provider
        let targetSlot = session.slot_id

        while !Task.isCancelled && isWaiting {
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isWaiting else { return }
            do {
                let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.listAccountSlotsJson(hostId: hostId)
                }
                guard let data = raw.data(using: .utf8) else { continue }
                let snap = try JSONDecoder().decode(WireAccountSlotsSnapshotView.self, from: data)
                let matched = snap.slots.first(where: { slot in
                    guard slot.provider == targetProvider && (slot.auth_state ?? "") == "ready" else { return false }
                    let isNewlyReady = !initialReadySlotIds.contains(slot.slot_id)
                    let initialTs = initialUpdatedAtBySlotId[slot.slot_id] ?? 0
                    let hasNewerTimestamp = slot.freshnessTimestampMs > initialTs
                    let currentIdentity = slot.identityFingerprint
                    let initialIdentity = initialIdentityBySlotId[slot.slot_id]
                    let hasChangedIdentity = (initialIdentity != nil && currentIdentity != "::" && currentIdentity != initialIdentity)

                    if slot.slot_id == targetSlot {
                        return isNewlyReady || hasNewerTimestamp || hasChangedIdentity
                    }
                    if targetProvider == "acp", targetSlot.hasPrefix("hermes:"),
                       slot.slot_id.hasPrefix(targetSlot) {
                        return isNewlyReady || hasNewerTimestamp || hasChangedIdentity
                    }
                    return isNewlyReady
                })
                if let matched {
                    let completed = WireAccountLoginSession(
                        session_id: session.session_id,
                        provider: session.provider,
                        slot_id: matched.slot_id,
                        status: "completed",
                        auth_url: session.auth_url,
                        device_code: session.device_code,
                        needs_code_input: false,
                        account_email: matched.account_email ?? matched.label,
                        duplicate_of_slot_id: nil,
                        detail: OrbitL10n.tr("Signed in successfully."),
                        error: nil
                    )
                    loginSession = completed
                    await handleCompletion(session: completed)
                    return
                }
            } catch {
                // Keep polling calmly across transient network hiccups until cancelled or user retries.
                continue
            }
        }
    }

    private func handleCompletion(session: WireAccountLoginSession) async {
        guard !didHandleCompletion else { return }
        didHandleCompletion = true
        guard let core = store.session?.core else { return }
        let hostId = request.hostId
        await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.refreshQuotas(hostId: hostId)
        }
        await store.fleet.refreshHostDetail(hostId: hostId, core: core)

        if let switchAgentId = request.switchAgentId, !switchAgentId.isEmpty {
            isSwitchingAfterLogin = true
            defer { isSwitchingAfterLogin = false }
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.switchConversationAccountJson(
                        hostId: hostId,
                        agentId: switchAgentId,
                        targetSlotId: session.slot_id,
                        resumePartialTurn: false
                    )
                }
                store.showToast(OrbitL10n.tr("Signed in and switched conversation account"), style: .success)
                onDismiss()
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            store.showToast(OrbitL10n.tr("Account connected"), style: .success)
        }
    }

    private func cancelActiveLoginSessionIfNeeded() async {
        guard isWaiting,
              let session = loginSession,
              !cancelledSessionIds.contains(session.session_id),
              let desktop = store.session?.desktop else {
            return
        }
        let hostId = request.hostId
        let sessionId = session.session_id
        cancelledSessionIds.insert(sessionId)
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.cancelAccountSlotLoginJson(hostId: hostId, sessionId: sessionId)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .warning)
        }
    }

    private func cancelAndDismiss() async {
        await cancelActiveLoginSessionIfNeeded()
        onDismiss()
    }
}

// MARK: - 3. OrbitMacSettingsProvidersAndRuntimesView

public struct OrbitMacSettingsProvidersAndRuntimesView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    private enum SubTab: String, CaseIterable, Identifiable {
        case cliHarnesses
        case acpAndProfiles
        case runtimeConfig
        case personalRouter

        var id: String { rawValue }
        var title: String {
            switch self {
            case .cliHarnesses: return OrbitL10n.tr("CLI Harnesses")
            case .acpAndProfiles: return OrbitL10n.tr("ACP & Profiles")
            case .runtimeConfig: return OrbitL10n.tr("Runtime")
            case .personalRouter: return OrbitL10n.tr("Personal Router")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette

    @State private var activeTab: SubTab = .cliHarnesses
    @State private var harnesses: [WireCliHarnessStatus] = []
    @State private var showUninstalledHarnesses: Bool = false
    @State private var showUninstalledAcp: Bool = false
    @State private var isLoadingHarnesses: Bool = false
    @State private var isUpdatingHarnesses: Bool = false
    @State private var updatingHarnessId: String?
    @State private var isRefreshingModels: Bool = false
    @State private var updateReport: WireCliHarnessUpdateReport?
    @State private var acpProbeResultById: [String: FfiAcpProbeResult] = [:]
    @State private var probingAcpId: String?

    // Profiles CRUD
    @State private var isProfileSheetPresented: Bool = false
    @State private var editingProfile: OrbitMacAgentProfileSummary?
    @State private var deleteTargetProfile: OrbitMacAgentProfileSummary?
    @State private var fullProfilesById: [String: WireAgentProfile] = [:]

    // Runtime / Orchestration Config
    @State private var runtimeConfig = WireOrchestrationConfig()
    @State private var hasHydratedRuntimeConfig: Bool = false
    @State private var isSavingRuntime: Bool = false

    // Personal Router
    @State private var fleetRouterHosts: [RouterHostCapabilities] = []
    @State private var primarySelection: FfiPrimaryRouterSelection?
    @State private var routerSnapshot: RouterStatusSnapshot?
    @State private var routerDraftEnabled: Bool = false
    @State private var routerDraftProvider: ProviderKind = .acp
    @State private var routerDraftAcpId: String = "hermes"
    @State private var routerDraftModel: String = ""
    @State private var routerDraftEffort: ReasoningEffort? = nil
    @State private var routerDraftScope: RouterScope = .globalFleet
    @State private var routerDraftPreReview: RouterPreReviewMode = .mediumRiskOnly
    @State private var routerDraftShareHermesMemory: Bool = true
    @State private var routerDraftSoulPrompt: String = ""
    @State private var routerDraftWebhookUrl: String = ""
    @State private var routerDraftWebhookSecret: String = ""
    @State private var isSavingRouter: Bool = false
    @State private var bridgeBundle: WireHermesBridgeBundle?

    @State private var errorMessage: String?

    public init(store: OrbitMacAppStore, hostId: String?) {
        self.store = store
        self.hostId = hostId
    }

    private var resolvedHostId: String? {
        AgentsSafetyWireHelper.resolveHostId(explicit: hostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    public var body: some View {
        Group {
            if let hid = resolvedHostId {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Picker("", selection: $activeTab) {
                            ForEach(SubTab.allCases) { tab in
                                Text(tab.title).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 480)
                        Spacer()
                        if isLoadingHarnesses || isUpdatingHarnesses || isRefreshingModels || isSavingRouter || isSavingRuntime {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.bar)

                    OrbitMacHairline()

                    if let errorMessage {
                        AgentsSafetyErrorBanner(
                            message: errorMessage,
                            onRetry: { Task { @MainActor in await loadAll(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }

                    Form {
                        switch activeTab {
                        case .cliHarnesses:
                            cliHarnessesSections(hostId: hid)
                        case .acpAndProfiles:
                            acpAndProfilesSections(hostId: hid)
                        case .runtimeConfig:
                            runtimeConfigSections(hostId: hid)
                        case .personalRouter:
                            personalRouterSections(hostId: hid)
                        }
                    }
                    .formStyle(.grouped)
                }
                .task(id: hid) {
                    await loadAll(hostId: hid)
                }
            } else {
                AgentsSafetyEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to manage CLI harnesses, ACP runtimes, profiles, and Personal Router.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $isProfileSheetPresented) {
            if let hid = resolvedHostId {
                let existingFull = editingProfile.flatMap { fullProfilesById[fullProfileKey(hostId: hid, profileId: $0.profileId)] }
                AgentProfileEditorSheet(
                    existing: editingProfile,
                    existingFull: existingFull,
                    catalogs: hostDetail?.providerCatalogs ?? []
                ) { wireProfile in
                    Task { @MainActor in
                        await saveProfile(hostId: hid, profile: wireProfile)
                        isProfileSheetPresented = false
                    }
                } onCancel: {
                    isProfileSheetPresented = false
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { bridgeBundle != nil },
            set: { if !$0 { bridgeBundle = nil } }
        )) {
            if let bundle = bridgeBundle {
                HermesBridgeExportSheet(bundle: bundle) { bridgeBundle = nil }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Agent Profile?"),
            isPresented: Binding(
                get: { deleteTargetProfile != nil },
                set: { if !$0 { deleteTargetProfile = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let profile = deleteTargetProfile, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Delete Profile"), role: .destructive) {
                    Task { @MainActor in await deleteProfile(hostId: hid, profile: profile) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                deleteTargetProfile = nil
            }
        }
    }

    // MARK: Tab 1 — CLI Harnesses

    @ViewBuilder
    private func cliHarnessesSections(hostId: String) -> some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await updateHarnesses(hostId: hostId, harnessIds: []) }
                } label: {
                    Label(OrbitL10n.tr("Update All CLIs"), systemImage: "arrow.up.circle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isUpdatingHarnesses || harnesses.filter(\.can_update).isEmpty)

                Button {
                    Task { @MainActor in await refreshModelsNow(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Refresh Models"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(isRefreshingModels)

                Spacer()

                Toggle(OrbitL10n.tr("Show uninstalled"), isOn: $showUninstalledHarnesses)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
            }

            if let report = updateReport {
                HStack(spacing: 8) {
                    AgentsSafetyBadge(text: OrbitL10n.fmt("%d upgraded", report.upgraded_count), tone: report.upgraded_count > 0 ? .success : .neutral)
                    AgentsSafetyBadge(text: OrbitL10n.fmt("%d up to date", report.up_to_date_count), tone: .info)
                    if report.failed_count > 0 {
                        AgentsSafetyBadge(text: OrbitL10n.fmt("%d failed", report.failed_count), tone: .danger)
                    }
                    Spacer()
                    Button(OrbitL10n.tr("Dismiss")) { updateReport = nil }
                        .controlSize(.mini)
                }
            }
        } header: {
            Text(OrbitL10n.tr("CLI Harness Actions"))
        }

        Section {
            let visible = harnesses.filter { showUninstalledHarnesses || $0.installed }
            if visible.isEmpty {
                Text(isLoadingHarnesses
                     ? OrbitL10n.tr("Probing installed CLI harnesses…")
                     : OrbitL10n.tr("No installed CLI harnesses detected on this host."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(visible) { item in
                    let ffiProvider = item.provider.flatMap(OrbitMacAppStore.parseProviderKind) ?? .acp
                    let modelCount = hostDetail?.providerCatalogs.first(where: { $0.provider == ffiProvider })?.models.count ?? 0
                    let outcome = updateReport?.results.first(where: { $0.harness_id == item.harness_id })

                    HStack(spacing: 12) {
                        OrbitProviderIcon(provider: ffiProvider, size: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.display_name)
                                    .font(.system(size: 13, weight: .semibold))
                                if let ver = item.installed_version, !ver.isEmpty {
                                    AgentsSafetyBadge(text: ver, tone: .neutral)
                                }
                                AgentsSafetyBadge(
                                    text: item.installed ? OrbitL10n.tr("Installed") : OrbitL10n.tr("Not Installed"),
                                    tone: item.installed ? .success : .neutral
                                )
                                if modelCount > 0 {
                                    AgentsSafetyBadge(text: OrbitL10n.fmt("%d models", modelCount), tone: .info)
                                }
                                if item.can_update && item.installed {
                                    AgentsSafetyBadge(text: OrbitL10n.tr("Updatable"), tone: .warning)
                                }
                            }
                            if let path = item.executable_path, !path.isEmpty {
                                Text(path)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            } else if let hint = item.install_hint, !hint.isEmpty {
                                Text(hint)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if let outcome {
                                Text(outcome.error ?? outcome.summary ?? outcome.status)
                                    .font(.system(size: 11))
                                    .foregroundStyle(outcome.error != nil ? palette.danger : palette.direct)
                            }
                        }
                        Spacer()
                        if item.installed && item.can_update {
                            Button {
                                Task { @MainActor in
                                    await updateHarnesses(hostId: hostId, harnessIds: [item.harness_id])
                                }
                            } label: {
                                if updatingHarnessId == item.harness_id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text(OrbitL10n.tr("Update"))
                                }
                            }
                            .controlSize(.small)
                            .disabled(isUpdatingHarnesses)
                        } else if !item.installed, let hint = item.install_hint, !hint.isEmpty {
                            Button(OrbitL10n.tr("Copy Install")) {
                                AgentsSafetyWireHelper.copyToPasteboard(hint)
                                store.showToast(OrbitL10n.tr("Copied install command"), style: .info)
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Installed Coding Harnesses"))
        }
    }

    // MARK: Tab 2 — ACP Agents & Profiles

    @ViewBuilder
    private func acpAndProfilesSections(hostId: String) -> some View {
        Section {
            let profiles = store.composerParity.profilesByHost[hostId] ?? []
            HStack {
                Text(OrbitL10n.tr("Reusable agent templates with model, mode, MCP policy, and routing guidance."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    editingProfile = nil
                    isProfileSheetPresented = true
                } label: {
                    Label(OrbitL10n.tr("New Profile"), systemImage: "plus")
                }
                .controlSize(.small)
            }

            if profiles.isEmpty {
                Text(OrbitL10n.tr("No custom Agent Profiles on this host yet."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(profiles) { profile in
                    HStack(spacing: 10) {
                        if let kind = profile.providerKind {
                            OrbitProviderIcon(provider: kind, size: 16)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.system(size: 13, weight: .semibold))
                                AgentsSafetyBadge(text: AgentsSafetyWireHelper.providerLabel(profile.provider))
                                if let model = profile.model, !model.isEmpty {
                                    AgentsSafetyBadge(text: model, tone: .info)
                                }
                                AgentsSafetyBadge(text: profile.mode)
                            }
                            if !profile.whenToUse.isEmpty {
                                Text(profile.whenToUse)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        Button(OrbitL10n.tr("Edit")) {
                            editingProfile = profile
                            isProfileSheetPresented = true
                        }
                        .controlSize(.small)
                        Button(role: .destructive) {
                            deleteTargetProfile = profile
                        } label: {
                            Image(systemName: "trash")
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Agent Profiles"))
        }

        Section {
            let acpAgents = (hostDetail?.acpAgents ?? []).filter { showUninstalledAcp || $0.installed }
            HStack {
                Button {
                    Task { @MainActor in await refreshAcpAgents(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Refresh ACP Agents"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                Spacer()
                Toggle(OrbitL10n.tr("Show unavailable"), isOn: $showUninstalledAcp)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
            }

            if acpAgents.isEmpty {
                Text(OrbitL10n.tr("No installed ACP agents found on this host."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(acpAgents, id: \.spec.id) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.spec.name)
                                    .font(.system(size: 13, weight: .medium))
                                if let ver = item.spec.version, !ver.isEmpty {
                                    AgentsSafetyBadge(text: ver)
                                }
                                AgentsSafetyBadge(
                                    text: item.installed ? OrbitL10n.tr("Ready") : OrbitL10n.tr("Not Installed"),
                                    tone: item.installed ? .success : .neutral
                                )
                                if !item.availableModels.isEmpty {
                                    AgentsSafetyBadge(
                                        text: OrbitL10n.fmt("%d models", item.availableModels.count),
                                        tone: .info
                                    )
                                }
                            }
                            if let resolved = item.resolvedPath, !resolved.isEmpty {
                                Text(resolved)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            if let probe = acpProbeResultById[item.spec.id] {
                                Text(probe.ok
                                     ? OrbitL10n.fmt("Probe OK (%d ms)", Int(probe.latencyMs))
                                     : (probe.error ?? OrbitL10n.tr("Probe failed")))
                                    .font(.system(size: 11))
                                    .foregroundStyle(probe.ok ? palette.direct : palette.danger)
                            }
                        }
                        Spacer()
                        if item.installed {
                            Button {
                                Task { @MainActor in await probeAcpAgent(hostId: hostId, agentId: item.spec.id) }
                            } label: {
                                if probingAcpId == item.spec.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text(OrbitL10n.tr("Test"))
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text(OrbitL10n.tr("ACP Agents"))
        }
    }

    // MARK: Tab 3 — Runtime & Orchestration Config

    @ViewBuilder
    private func runtimeConfigSections(hostId: String) -> some View {
        if !hasHydratedRuntimeConfig {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.warning)
                        .padding(.top, 1)
                    Text(
                        OrbitL10n.tr(
                            "Live host runtime settings cannot yet be fetched over this FFI bridge. Saving is disabled until the host configuration is hydrated to prevent overwriting installed skills, default session mode, or existing daemon settings."
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            } header: {
                Text(OrbitL10n.tr("Runtime Hydration Required"))
            }
        }

        Section {
            Toggle(OrbitL10n.tr("Inject Built-In Orbit MCP Tool Server"), isOn: $runtimeConfig.mcp_inject_enabled)
            Toggle(OrbitL10n.tr("Prevent Host Sleep While Agents Run (Keep Awake)"), isOn: $runtimeConfig.keep_awake_while_running)
            Toggle(OrbitL10n.tr("Automatically Collect Idle Agent Runtimes"), isOn: $runtimeConfig.idle_cleanup_enabled)
            if runtimeConfig.idle_cleanup_enabled {
                Picker(OrbitL10n.tr("Idle Runtime Timeout"), selection: $runtimeConfig.idle_timeout_secs) {
                    Text(OrbitL10n.tr("10 minutes")).tag(UInt64(600))
                    Text(OrbitL10n.tr("20 minutes")).tag(UInt64(1200))
                    Text(OrbitL10n.tr("30 minutes")).tag(UInt64(1800))
                    Text(OrbitL10n.tr("60 minutes")).tag(UInt64(3600))
                    Text(OrbitL10n.tr("2 hours")).tag(UInt64(7200))
                }
            }
            Toggle(OrbitL10n.tr("Auto-Resume Running Agents on Daemon Startup"), isOn: $runtimeConfig.resume_on_startup)
            if runtimeConfig.resume_on_startup {
                TextField(OrbitL10n.tr("Startup Resume Prompt"), text: $runtimeConfig.resume_prompt)
            }
            Toggle(OrbitL10n.tr("Auto-Cluster Related Conversations"), isOn: $runtimeConfig.auto_cluster_enabled)
        } header: {
            Text(OrbitL10n.tr("Host Runtime & Power"))
        }
        .disabled(!hasHydratedRuntimeConfig)

        Section {
            Stepper(value: $runtimeConfig.max_concurrent_subagents, in: 0...32) {
                LabeledContent(
                    OrbitL10n.tr("Max Concurrent Subagents"),
                    value: runtimeConfig.max_concurrent_subagents == 0
                        ? OrbitL10n.tr("Unlimited")
                        : "\(runtimeConfig.max_concurrent_subagents)"
                )
            }
            .disabled(!hasHydratedRuntimeConfig)
            Stepper(value: $runtimeConfig.max_subagent_depth, in: 0...10) {
                LabeledContent(
                    OrbitL10n.tr("Max Subagent Delegation Depth"),
                    value: runtimeConfig.max_subagent_depth == 0
                        ? OrbitL10n.tr("Unlimited")
                        : "\(runtimeConfig.max_subagent_depth)"
                )
            }
            .disabled(!hasHydratedRuntimeConfig)
            HStack {
                Spacer()
                Button(OrbitL10n.tr("Save Runtime Config")) {
                    Task { @MainActor in await saveRuntimeConfig(hostId: hostId) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!hasHydratedRuntimeConfig || isSavingRuntime)
            }
        } header: {
            Text(OrbitL10n.tr("Subagent Concurrency Limits"))
        }
    }

    // MARK: Tab 4 — Personal Router & Bridge

    @ViewBuilder
    private func personalRouterSections(hostId: String) -> some View {
        let currentPrimaryHostId = store.sidebarPrefs.primaryRouterHostId ?? primarySelection?.hostId

        Section {
            if fleetRouterHosts.isEmpty {
                Text(OrbitL10n.tr("No router-capable fleet hosts discovered yet."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(fleetRouterHosts, id: \.hostId) { cap in
                    let isPrimary = currentPrimaryHostId == cap.hostId
                    HStack(spacing: 10) {
                        Circle()
                            .fill(cap.online ? palette.direct : palette.fgMuted)
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(cap.hostName)
                                    .font(.system(size: 13, weight: .semibold))
                                if isPrimary {
                                    AgentsSafetyBadge(text: OrbitL10n.tr("Primary Router Host"), tone: .info)
                                }
                                if cap.hermesInstalled {
                                    AgentsSafetyBadge(
                                        text: cap.hermesVersion.map { "Hermes \($0)" } ?? "Hermes",
                                        tone: .success
                                    )
                                }
                                if cap.hermesHasExistingMemory {
                                    AgentsSafetyBadge(text: OrbitL10n.tr("Memory"), tone: .neutral)
                                }
                                if cap.hermesGatewayRunning {
                                    AgentsSafetyBadge(text: OrbitL10n.tr("Gateway"), tone: .info)
                                }
                            }
                            if let reason = cap.recommendationReason, !reason.isEmpty {
                                Text(reason)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if !isPrimary {
                            Button(OrbitL10n.tr("Set Primary")) {
                                Task { @MainActor in await setPrimaryRouterHost(cap) }
                            }
                            .controlSize(.small)
                            .disabled(!cap.online)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Primary Personal Router Host"))
        }

        Section {
            Toggle(OrbitL10n.tr("Enable Personal Router on This Host"), isOn: $routerDraftEnabled)

            Picker(OrbitL10n.tr("Engine"), selection: $routerDraftProvider) {
                Text("Hermes (ACP)").tag(ProviderKind.acp)
                Text("Claude Code").tag(ProviderKind.claudeCode)
                Text("Codex").tag(ProviderKind.codex)
                Text("Antigravity").tag(ProviderKind.antigravity)
                Text("Gemini CLI").tag(ProviderKind.geminiCli)
                Text("OpenCode").tag(ProviderKind.openCode)
            }

            if routerDraftProvider == .acp {
                TextField(OrbitL10n.tr("ACP Agent ID"), text: $routerDraftAcpId)
            }

            TextField(OrbitL10n.tr("Model Override (blank = provider default)"), text: $routerDraftModel)

            Picker(OrbitL10n.tr("Reasoning Effort"), selection: $routerDraftEffort) {
                Text(OrbitL10n.tr("Default")).tag(ReasoningEffort?.none)
                Text("Off").tag(Optional(ReasoningEffort.off))
                Text("Low").tag(Optional(ReasoningEffort.low))
                Text("Medium").tag(Optional(ReasoningEffort.medium))
                Text("High").tag(Optional(ReasoningEffort.high))
                Text("Extra High").tag(Optional(ReasoningEffort.xhigh))
                Text("Max").tag(Optional(ReasoningEffort.max))
            }

            Picker(OrbitL10n.tr("Orchestration Scope"), selection: $routerDraftScope) {
                Text(OrbitL10n.tr("Global Fleet")).tag(RouterScope.globalFleet)
                Text(OrbitL10n.tr("Local Host Only")).tag(RouterScope.localHostOnly)
            }

            Picker(OrbitL10n.tr("Guardian Pre-Review Mode"), selection: $routerDraftPreReview) {
                Text(OrbitL10n.tr("Disabled (Human Always)")).tag(RouterPreReviewMode.disabled)
                Text(OrbitL10n.tr("Medium Risk Auto Pre-Review")).tag(RouterPreReviewMode.mediumRiskOnly)
                Text(OrbitL10n.tr("Assist Only (Recommend)")).tag(RouterPreReviewMode.assistOnly)
            }

            Toggle(OrbitL10n.tr("Share Host ~/.hermes/memories & Skills"), isOn: $routerDraftShareHermesMemory)

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Custom Discipline (SOUL Prompt Override)"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextEditor(text: $routerDraftSoulPrompt)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 72)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
            }

            TextField(OrbitL10n.tr("External Webhook URL (optional)"), text: $routerDraftWebhookUrl)
            SecureField(
                routerSnapshot?.config.hasExternalWebhookSecret == true
                    ? OrbitL10n.tr("Saved secret (enter new value to replace)")
                    : OrbitL10n.tr("External Webhook Secret (optional)"),
                text: $routerDraftWebhookSecret
            )

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await exportBridgeConfig(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Bridge YAML…"), systemImage: "doc.plaintext")
                }

                Spacer()

                Button(OrbitL10n.tr("Save")) {
                    Task { @MainActor in await saveRouterConfig(hostId: hostId, activate: false) }
                }
                .disabled(isSavingRouter)

                Button(OrbitL10n.tr("Save & Activate")) {
                    Task { @MainActor in await saveRouterConfig(hostId: hostId, activate: true) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSavingRouter)
            }
        } header: {
            HStack {
                Text(OrbitL10n.tr("Personal Router Configuration"))
                Spacer()
                if let snap = routerSnapshot {
                    AgentsSafetyBadge(
                        text: OrbitL10n.fmt("%llu workers · %llu approvals", snap.managedWorkersCount, snap.pendingApprovalsCount),
                        tone: .neutral
                    )
                }
            }
        }
    }

    // MARK: Async Actions

    private func fullProfileKey(hostId: String, profileId: String) -> String {
        "\(hostId)::\(profileId)"
    }

    private func loadAll(hostId: String) async {
        guard let core = store.session?.core else { return }
        isLoadingHarnesses = true
        errorMessage = nil
        // Reset runtime hydration state on host switch; OrbitMobileCore/OrbitDesktopCore does not
        // yet expose a getOrchestrationConfigJson getter, so never allow blind overwrites.
        hasHydratedRuntimeConfig = false
        runtimeConfig = WireOrchestrationConfig()

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            }
            group.addTask { @MainActor in
                do {
                    let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.listCliHarnessesJson(hostId: hostId, includeAcp: true)
                    }
                    store.cliHarnessesJson = raw
                    if let data = raw.data(using: .utf8) {
                        harnesses = try JSONDecoder().decode([WireCliHarnessStatus].self, from: data)
                    }
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            group.addTask { @MainActor in
                do {
                    let hosts = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.discoverFleetRouterHosts()
                    }
                    fleetRouterHosts = hosts
                } catch {
                    // Non-fatal if host doesn't support router discovery yet
                }
                let sel = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    core.getPrimaryRouterSelection()
                }
                primarySelection = sel
                if let sel, store.sidebarPrefs.primaryRouterHostId == nil {
                    store.sidebarPrefs.primaryRouterHostId = sel.hostId
                }
            }
            group.addTask { @MainActor in
                do {
                    let status = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.getRouterConfig(hostId: hostId)
                    }
                    applyRouterSnapshot(status)
                } catch {
                    // Host may be offline or legacy
                }
            }
        }
        isLoadingHarnesses = false
    }

    private func applyRouterSnapshot(_ snap: RouterStatusSnapshot) {
        routerSnapshot = snap
        routerDraftEnabled = snap.config.enabled
        routerDraftProvider = snap.config.provider
        routerDraftAcpId = snap.config.acpAgentId ?? "hermes"
        routerDraftModel = snap.config.model ?? ""
        routerDraftEffort = snap.config.effort
        routerDraftScope = snap.config.scope
        routerDraftPreReview = snap.config.preReviewMode
        routerDraftShareHermesMemory = snap.config.shareHostHermesMemory
        routerDraftSoulPrompt = snap.config.soulPromptOverride ?? ""
        routerDraftWebhookUrl = snap.config.externalWebhookUrl ?? ""
        routerDraftWebhookSecret = ""
    }

    private func updateHarnesses(hostId: String, harnessIds: [String]) async {
        guard let core = store.session?.core else { return }
        isUpdatingHarnesses = true
        updatingHarnessId = harnessIds.count == 1 ? harnessIds.first : nil
        defer {
            isUpdatingHarnesses = false
            updatingHarnessId = nil
        }
        do {
            let encodedIds = try JSONEncoder().encode(harnessIds)
            let idsJson = String(data: encodedIds, encoding: .utf8) ?? "[]"
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateCliHarnessesJson(
                    hostId: hostId,
                    harnessIdsJson: idsJson,
                    includeAcp: true,
                    refreshModels: true
                )
            }
            if let data = raw.data(using: .utf8) {
                updateReport = try JSONDecoder().decode(WireCliHarnessUpdateReport.self, from: data)
            }
            await loadAll(hostId: hostId)
            store.showToast(OrbitL10n.tr("CLI harness update finished"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func refreshModelsNow(hostId: String) async {
        guard let core = store.session?.core else { return }
        isRefreshingModels = true
        defer { isRefreshingModels = false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.refreshProviderModelsNowJson(hostId: hostId, forceRefresh: true)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Refreshed provider model catalogs"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func refreshAcpAgents(hostId: String) async {
        guard let core = store.session?.core else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.refreshAcpAgents(hostId: hostId)
        }
        await store.fleet.refreshHostDetail(hostId: hostId, core: core)
        store.showToast(OrbitL10n.tr("Refreshed ACP agents"), style: .info)
    }

    private func probeAcpAgent(hostId: String, agentId: String) async {
        guard let core = store.session?.core else { return }
        probingAcpId = agentId
        defer { probingAcpId = nil }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.testAcpAgent(hostId: hostId, agentId: agentId, cwd: nil)
            }
            acpProbeResultById[agentId] = result
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveProfile(hostId: String, profile: WireAgentProfile) async {
        guard let desktop = store.session?.desktop else { return }
        var resolvedProfile = profile
        if resolvedProfile.profile_id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let shortHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
            resolvedProfile.profile_id = "prof_\(shortHex)"
        }
        do {
            let encoded = try JSONEncoder().encode(resolvedProfile)
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertProfileJson(hostId: hostId, profileJson: json)
            }
            fullProfilesById[fullProfileKey(hostId: hostId, profileId: resolvedProfile.profile_id)] = resolvedProfile
            var current = store.composerParity.profilesByHost[hostId] ?? []
            let summary = OrbitMacAgentProfileSummary(
                profileId: resolvedProfile.profile_id,
                name: resolvedProfile.name,
                provider: resolvedProfile.provider,
                acpAgentId: resolvedProfile.acp_agent_id,
                model: resolvedProfile.model,
                effort: resolvedProfile.effort,
                fastMode: resolvedProfile.fast_mode,
                mode: resolvedProfile.mode,
                whenToUse: resolvedProfile.when_to_use
            )
            if let idx = current.firstIndex(where: { $0.profileId == summary.profileId }) {
                current[idx] = summary
            } else {
                current.append(summary)
            }
            store.registerHostProfiles(current, forHostId: hostId)
            store.showToast(OrbitL10n.tr("Saved agent profile"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deleteProfile(hostId: String, profile: OrbitMacAgentProfileSummary) async {
        guard let desktop = store.session?.desktop else { return }
        defer { deleteTargetProfile = nil }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteProfile(hostId: hostId, profileId: profile.profileId)
            }
            fullProfilesById.removeValue(forKey: fullProfileKey(hostId: hostId, profileId: profile.profileId))
            var current = store.composerParity.profilesByHost[hostId] ?? []
            current.removeAll { $0.profileId == profile.profileId }
            store.registerHostProfiles(current, forHostId: hostId)
            store.showToast(OrbitL10n.tr("Deleted agent profile"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveRuntimeConfig(hostId: String) async {
        guard hasHydratedRuntimeConfig else {
            let msg = OrbitL10n.tr("Cannot save host runtime settings before the host's current configuration is hydrated.")
            errorMessage = msg
            store.showToast(msg, style: .warning)
            return
        }
        guard let desktop = store.session?.desktop else { return }
        isSavingRuntime = true
        defer { isSavingRuntime = false }
        let snapshot = runtimeConfig
        do {
            let encoded = try JSONEncoder().encode(snapshot)
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateOrchestrationConfigJson(hostId: hostId, configJson: json)
            }
            store.showToast(OrbitL10n.tr("Saved host runtime settings"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func setPrimaryRouterHost(_ cap: RouterHostCapabilities) async {
        guard let core = store.session?.core else { return }
        let selection = FfiPrimaryRouterSelection(
            hostId: cap.hostId,
            agentId: cap.activeRouterAgentId,
            updatedAtMs: UInt64(Date().timeIntervalSince1970 * 1000.0)
        )
        do {
            let saved = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setPrimaryRouterSelection(selection: selection)
            }
            primarySelection = saved ?? selection
            store.sidebarPrefs.primaryRouterHostId = cap.hostId
            store.showToast(OrbitL10n.fmt("Primary Router set to %@", cap.hostName), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveRouterConfig(hostId: String, activate: Bool) async {
        guard let core = store.session?.core else { return }
        isSavingRouter = true
        defer { isSavingRouter = false }
        let cleanModel = routerDraftModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSoul = routerDraftSoulPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanWebhook = routerDraftWebhookUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = routerDraftWebhookSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAcp = routerDraftAcpId.trimmingCharacters(in: .whitespacesAndNewlines)

        let config = PersonalRouterConfig(
            enabled: activate ? true : routerDraftEnabled,
            routerAgentId: routerSnapshot?.config.routerAgentId,
            provider: routerDraftProvider,
            acpAgentId: routerDraftProvider == .acp ? (cleanAcp.isEmpty ? "hermes" : cleanAcp) : nil,
            model: cleanModel.isEmpty ? nil : cleanModel,
            effort: routerDraftEffort,
            cwd: routerSnapshot?.config.cwd,
            scope: routerDraftScope,
            preReviewMode: routerDraftPreReview,
            shareHostHermesMemory: routerDraftShareHermesMemory,
            soulPromptOverride: cleanSoul.isEmpty ? nil : cleanSoul,
            externalWebhookUrl: cleanWebhook.isEmpty ? nil : cleanWebhook,
            hasExternalWebhookSecret: (routerSnapshot?.config.hasExternalWebhookSecret ?? false) || !cleanSecret.isEmpty
        )
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateRouterConfig(
                    hostId: hostId,
                    config: config,
                    externalWebhookSecret: cleanSecret.isEmpty ? nil : cleanSecret,
                    activate: activate
                )
            }
            applyRouterSnapshot(updated)
            if activate {
                store.sidebarPrefs.primaryRouterHostId = hostId
            }
            store.showToast(
                activate ? OrbitL10n.tr("Personal Router activated") : OrbitL10n.tr("Saved Personal Router config"),
                style: .success
            )
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func exportBridgeConfig(hostId: String) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.exportHermesBridgeConfigJson(hostId: hostId)
            }
            guard let data = raw.data(using: .utf8) else { return }
            bridgeBundle = try JSONDecoder().decode(WireHermesBridgeBundle.self, from: data)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct AgentProfileEditorSheet: View {
    let existing: OrbitMacAgentProfileSummary?
    let existingFull: WireAgentProfile?
    let catalogs: [FfiProviderModelCatalog]
    let onSave: (WireAgentProfile) -> Void
    let onCancel: () -> Void

    @Environment(\.orbitPalette) private var palette

    @State private var name: String
    @State private var provider: String
    @State private var model: String
    @State private var mode: String
    @State private var whenToUse: String
    @State private var systemPromptAppend: String
    @State private var disabledToolsText: String
    @State private var mcpEnabled: Bool
    @State private var fastMode: Bool

    private var isUnhydratedExistingEdit: Bool {
        existing != nil && existingFull == nil
    }

    init(
        existing: OrbitMacAgentProfileSummary?,
        existingFull: WireAgentProfile?,
        catalogs: [FfiProviderModelCatalog],
        onSave: @escaping (WireAgentProfile) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.existing = existing
        self.existingFull = existingFull
        self.catalogs = catalogs
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: existingFull?.name ?? existing?.name ?? "")
        _provider = State(initialValue: existingFull?.provider ?? existing?.provider ?? "claude_code")
        _model = State(initialValue: existingFull?.model ?? existing?.model ?? "")
        _mode = State(initialValue: existingFull?.mode ?? existing?.mode ?? "accept_edits")
        _whenToUse = State(initialValue: existingFull?.when_to_use ?? existing?.whenToUse ?? "")
        _systemPromptAppend = State(initialValue: existingFull?.system_prompt_append ?? "")
        _disabledToolsText = State(initialValue: (existingFull?.mcp_policy.disabled_tools ?? []).joined(separator: ", "))
        _mcpEnabled = State(initialValue: existingFull?.mcp_policy.enabled ?? true)
        _fastMode = State(initialValue: existingFull?.fast_mode ?? existing?.fastMode ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("New Agent Profile") : OrbitL10n.tr("Edit Agent Profile"))
                .font(.headline)

            if isUnhydratedExistingEdit {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.warning)
                        .padding(.top, 1)
                    Text(
                        OrbitL10n.tr(
                            "Full profile settings (system prompt append, MCP tool/pack policy, and creation metadata) were not hydrated from the host for this summary. Saving is disabled to prevent overwriting unhydrated fields."
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgSecondary)
                }
                .padding(10)
                .background(palette.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Form {
                TextField(OrbitL10n.tr("Profile Name"), text: $name)
                Picker(OrbitL10n.tr("Provider"), selection: $provider) {
                    Text("Claude Code").tag("claude_code")
                    Text("Codex").tag("codex")
                    Text("Antigravity").tag("antigravity")
                    Text("Gemini CLI").tag("gemini_cli")
                    Text("OpenCode").tag("opencode")
                    Text("Cursor Agent").tag("cursor_agent")
                    Text("Pi").tag("pi")
                    Text("Hermes / ACP").tag("acp")
                }
                TextField(OrbitL10n.tr("Model (optional)"), text: $model)
                Picker(OrbitL10n.tr("Permission Mode"), selection: $mode) {
                    Text(OrbitL10n.tr("Always Ask")).tag("default")
                    Text(OrbitL10n.tr("Accept Edits")).tag("accept_edits")
                    Text(OrbitL10n.tr("Auto")).tag("auto")
                    Text(OrbitL10n.tr("Plan Only")).tag("plan")
                    Text(OrbitL10n.tr("Full Access")).tag("full_access")
                }
                TextField(OrbitL10n.tr("When to Use (Routing Guidance)"), text: $whenToUse)
                TextField(OrbitL10n.tr("Disabled Tools (comma-separated)"), text: $disabledToolsText)
                Toggle(OrbitL10n.tr("Inject Built-In MCP Tools"), isOn: $mcpEnabled)
                Toggle(OrbitL10n.tr("Fast Mode"), isOn: $fastMode)
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("System Prompt Append"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $systemPromptAppend)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 72)
                }
            }
            .formStyle(.grouped)
            .disabled(isUnhydratedExistingEdit)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Save")) {
                    let now = ISO8601DateFormatter().string(from: Date())
                    let disabled = disabledToolsText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanPrompt = systemPromptAppend.trimmingCharacters(in: .whitespacesAndNewlines)
                    let wire = WireAgentProfile(
                        profile_id: existingFull?.profile_id ?? existing?.profileId ?? "",
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        provider: provider,
                        acp_agent_id: provider == "acp" ? (existingFull?.acp_agent_id ?? existing?.acpAgentId ?? "hermes") : nil,
                        model: cleanModel.isEmpty ? nil : cleanModel,
                        effort: existingFull?.effort ?? existing?.effort,
                        fast_mode: fastMode,
                        mode: mode,
                        when_to_use: whenToUse.trimmingCharacters(in: .whitespacesAndNewlines),
                        system_prompt_append: cleanPrompt.isEmpty ? nil : cleanPrompt,
                        mcp_policy: WireMcpToolPolicy(
                            enabled: mcpEnabled,
                            disabled_tools: disabled,
                            enabled_packs: existingFull?.mcp_policy.enabled_packs,
                            disabled_packs: existingFull?.mcp_policy.disabled_packs ?? []
                        ),
                        created_at: existingFull?.created_at ?? now,
                        updated_at: now
                    )
                    onSave(wire)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isUnhydratedExistingEdit || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520, height: 560)
    }
}

// MARK: - 4. OrbitMacSettingsTaskRoutingView (Structured 10-Role Policy Editor)

public struct OrbitMacSettingsTaskRoutingView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    @Environment(\.orbitPalette) private var palette

    @State private var snapshot: WireTaskRoutingSnapshot?
    @State private var domainPolicy = OrbitTaskRoutingPolicy()
    @State private var policyVersion: UInt32 = 2
    @State private var projectPins: [WireProjectRoutePin] = []
    @State private var roleModeBySlug: [String: String] = [:]

    @State private var customSourceUrl: String = ""
    @State private var rawJsonDraft: String = ""
    @State private var isAdvancedJsonExpanded: Bool = false
    @State private var isLoading: Bool = false
    @State private var isSaving: Bool = false
    @State private var isPullingRecommended: Bool = false
    @State private var errorMessage: String?

    public init(store: OrbitMacAppStore, hostId: String?) {
        self.store = store
        self.hostId = hostId
    }

    private var resolvedHostId: String? {
        AgentsSafetyWireHelper.resolveHostId(explicit: hostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    private var availableProviderSlugs: [String] {
        var slugs: [String] = []
        for catalog in (hostDetail?.providerCatalogs ?? []) {
            let s = AgentsSafetyWireHelper.providerSlug(catalog.provider)
            if !slugs.contains(s) { slugs.append(s) }
        }
        for fallback in ["claude_code", "codex", "antigravity", "gemini_cli", "opencode", "pi"] {
            if !slugs.contains(fallback) { slugs.append(fallback) }
        }
        return slugs
    }

    public var body: some View {
        Group {
            if let hid = resolvedHostId {
                VStack(spacing: 0) {
                    headerToolbar(hostId: hid)
                    OrbitMacHairline()
                    if let errorMessage {
                        AgentsSafetyErrorBanner(
                            message: errorMessage,
                            onRetry: { Task { @MainActor in await loadPolicy(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }
                    Form {
                        overviewAndPresetSection(hostId: hid)
                        tierOverridesSection
                        canonicalRolesSection
                        recommendedSourceSection(hostId: hid)
                        advancedJsonSection(hostId: hid)
                    }
                    .formStyle(.grouped)
                }
                .task(id: hid) {
                    await loadPolicy(hostId: hid)
                }
            } else {
                AgentsSafetyEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to configure 10-role subagent task routing.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func headerToolbar(hostId: String) -> some View {
        HStack(spacing: 10) {
            if let snap = snapshot {
                AgentsSafetyBadge(
                    text: OrbitL10n.fmt("%d ready providers", snap.ready_provider_count),
                    tone: snap.ready_provider_count > 0 ? .success : .warning
                )
                AgentsSafetyBadge(
                    text: OrbitL10n.fmt("%d families", snap.distinct_family_count),
                    tone: .info
                )
            }
            let overrideCount = OrbitTaskRoutingModel.countCustomRoleOverrides(domainPolicy)
            if overrideCount > 0 {
                AgentsSafetyBadge(
                    text: OrbitL10n.fmt("%d custom overrides", overrideCount),
                    tone: .warning
                )
            }
            Spacer()
            if isLoading || isSaving || isPullingRecommended {
                ProgressView().controlSize(.small)
            }
            if OrbitTaskRoutingModel.hasCustomRoutingOverrides(domainPolicy) {
                Button(OrbitL10n.tr("Reset Overrides")) {
                    domainPolicy = OrbitTaskRoutingModel.buildResetPolicy(domainPolicy)
                    syncRawJsonDraft()
                }
                .controlSize(.small)
            }
            Button(OrbitL10n.tr("Save Policy")) {
                Task { @MainActor in await saveCurrentPolicy(hostId: hostId) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isSaving)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder
    private func overviewAndPresetSection(hostId: String) -> some View {
        Section {
            Toggle(OrbitL10n.tr("Enable 10-Role Subagent Auto-Routing"), isOn: $domainPolicy.enabled)
                .onChange(of: domainPolicy.enabled) { _, _ in syncRawJsonDraft() }

            Picker(
                OrbitL10n.tr("Routing Preset"),
                selection: Binding(
                    get: { domainPolicy.preset },
                    set: { nextPreset in
                        domainPolicy = OrbitTaskRoutingModel.buildPresetPolicy(domainPolicy, preset: nextPreset)
                        syncRawJsonDraft()
                    }
                )
            ) {
                Text(OrbitL10n.tr("Auto Zero-Config")).tag(OrbitTaskRoutingPreset.autoZeroConfig)
                Text(OrbitL10n.tr("Quality First")).tag(OrbitTaskRoutingPreset.qualityFirst)
                Text(OrbitL10n.tr("Cost Saver")).tag(OrbitTaskRoutingPreset.costSaver)
                Text(OrbitL10n.tr("Custom")).tag(OrbitTaskRoutingPreset.custom)
            }
            .pickerStyle(.segmented)
        } header: {
            Text(OrbitL10n.tr("Routing Posture"))
        }
    }

    @ViewBuilder
    private var tierOverridesSection: some View {
        Section {
            tierOverrideRow(
                title: OrbitL10n.tr("Orchestrator Tier"),
                subtitle: OrbitL10n.tr("Architecture, Research & QA Verification"),
                tier: .orchestrator,
                current: domainPolicy.orchestratorModel
            )
            tierOverrideRow(
                title: OrbitL10n.tr("Executor Tier"),
                subtitle: OrbitL10n.tr("Coding, Debugging, UI Design & Quick Tasks"),
                tier: .executor,
                current: domainPolicy.executorModel
            )
        } header: {
            Text(OrbitL10n.tr("Tier Default Overrides"))
        }
    }

    private func tierOverrideRow(
        title: String,
        subtitle: String,
        tier: OrbitTaskRoutingTier,
        current: OrbitModelRouteOverride?
    ) -> some View {
        let selectedProvider = current?.provider ?? "__auto__"
        let selectedModel = current?.model ?? ""
        let selectedEffort = current?.effort
        let catalogModels = modelsForProviderSlug(selectedProvider)

        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Picker("", selection: Binding(
                    get: { selectedProvider },
                    set: { prov in
                        let next: OrbitModelRouteOverride? = (prov == "__auto__")
                            ? nil
                            : OrbitModelRouteOverride(provider: prov, model: nil, effort: selectedEffort)
                        domainPolicy = OrbitTaskRoutingModel.buildTierOverridePolicy(domainPolicy, tier: tier, selection: next)
                        syncRawJsonDraft()
                    }
                )) {
                    Text(OrbitL10n.tr("Auto")).tag("__auto__")
                    ForEach(availableProviderSlugs, id: \.self) { slug in
                        Text(AgentsSafetyWireHelper.providerLabel(slug)).tag(slug)
                    }
                }
                .labelsHidden()
                .frame(width: 150)

                if selectedProvider != "__auto__" {
                    Picker("", selection: Binding(
                        get: { selectedModel },
                        set: { model in
                            let next = OrbitModelRouteOverride(
                                provider: selectedProvider,
                                model: model.isEmpty ? nil : model,
                                effort: selectedEffort
                            )
                            domainPolicy = OrbitTaskRoutingModel.buildTierOverridePolicy(domainPolicy, tier: tier, selection: next)
                            syncRawJsonDraft()
                        }
                    )) {
                        Text(OrbitL10n.tr("Provider Default")).tag("")
                        ForEach(catalogModels, id: \.id) { spec in
                            Text(spec.label.isEmpty ? spec.id : spec.label).tag(spec.id)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 160)

                    Picker("", selection: Binding(
                        get: { selectedEffort },
                        set: { eff in
                            let next = OrbitModelRouteOverride(
                                provider: selectedProvider,
                                model: selectedModel.isEmpty ? nil : selectedModel,
                                effort: eff
                            )
                            domainPolicy = OrbitTaskRoutingModel.buildTierOverridePolicy(domainPolicy, tier: tier, selection: next)
                            syncRawJsonDraft()
                        }
                    )) {
                        Text(OrbitL10n.tr("Auto Effort")).tag(OrbitReasoningEffort?.none)
                        ForEach(OrbitReasoningEffort.allCases, id: \.self) { eff in
                            Text(eff.defaultLabel).tag(Optional(eff))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var canonicalRolesSection: some View {
        Section {
            ForEach(OrbitCanonicalTaskRole.allCases, id: \.self) { role in
                canonicalRoleRow(role: role)
            }
        } header: {
            Text(OrbitL10n.tr("10 Canonical Subagent Roles"))
        }
    }

    private func canonicalRoleRow(role: OrbitCanonicalTaskRole) -> some View {
        let slug = role.rawValue
        let effective = snapshot?.effective_routes.first(where: { $0.role == slug })
        let explicit = OrbitTaskRoutingModel.resolveRoleExplicitOverride(domainPolicy, role: slug)
        let rule = domainPolicy.roleRules.first(where: { $0.role == slug })
        let selectedProvider = explicit?.provider ?? "__auto__"
        let selectedModel = explicit?.model ?? ""
        let selectedEffort = explicit?.effort ?? rule?.effort
        let catalogModels = modelsForProviderSlug(selectedProvider)
        let effectiveRouteBridge = OrbitEffectiveTaskRoute(
            role: slug,
            mode: effective?.mode ?? roleModeBySlug[slug] ?? "accept_edits",
            effort: effective?.effort.flatMap(OrbitReasoningEffort.init(rawValue:)),
            preferDistinctFamily: effective?.prefer_distinct_family ?? (rule?.preferDistinctFamily ?? false),
            fanOutCount: effective?.fan_out_count ?? (rule?.fanOut ?? 1)
        )

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(roleDisplayName(role))
                    .font(.system(size: 13, weight: .semibold))
                Text(slug)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                if let fanOut = effective?.fan_out_count, fanOut > 1 {
                    AgentsSafetyBadge(text: "×\(fanOut) fan-out", tone: .info)
                }
                if effective?.prefer_distinct_family == true || rule?.preferDistinctFamily == true {
                    AgentsSafetyBadge(text: OrbitL10n.tr("Distinct Family"), tone: .neutral)
                }
                Spacer()
                if let resolvedProv = effective?.resolved_provider {
                    let resolvedText = [
                        AgentsSafetyWireHelper.providerLabel(resolvedProv),
                        effective?.resolved_model,
                        effective?.effort,
                    ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    Text(resolvedText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 8) {
                Picker("", selection: Binding(
                    get: { selectedProvider },
                    set: { choice in
                        if choice == "__auto__" {
                            domainPolicy = OrbitTaskRoutingModel.buildRoleModelOverridePolicy(
                                domainPolicy,
                                route: effectiveRouteBridge,
                                selection: nil
                            )
                        } else {
                            domainPolicy = OrbitTaskRoutingModel.buildRoleModelOverridePolicy(
                                domainPolicy,
                                route: effectiveRouteBridge,
                                selection: OrbitModelRouteOverride(
                                    provider: choice,
                                    model: nil,
                                    effort: selectedEffort
                                )
                            )
                        }
                        syncRawJsonDraft()
                    }
                )) {
                    Text(OrbitL10n.tr("Auto")).tag("__auto__")
                    ForEach(availableProviderSlugs, id: \.self) { provSlug in
                        Text(AgentsSafetyWireHelper.providerLabel(provSlug)).tag(provSlug)
                    }
                }
                .labelsHidden()
                .frame(width: 145)

                if selectedProvider != "__auto__" {
                    Picker("", selection: Binding(
                        get: { selectedModel },
                        set: { model in
                            domainPolicy = OrbitTaskRoutingModel.buildRoleModelOverridePolicy(
                                domainPolicy,
                                route: effectiveRouteBridge,
                                selection: OrbitModelRouteOverride(
                                    provider: selectedProvider,
                                    model: model.isEmpty ? nil : model,
                                    effort: selectedEffort
                                )
                            )
                            syncRawJsonDraft()
                        }
                    )) {
                        Text(OrbitL10n.tr("Auto Model")).tag("")
                        ForEach(catalogModels, id: \.id) { spec in
                            Text(spec.label.isEmpty ? spec.id : spec.label).tag(spec.id)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 160)
                }

                Picker("", selection: Binding(
                    get: { selectedEffort },
                    set: { eff in
                        if selectedProvider != "__auto__" {
                            domainPolicy = OrbitTaskRoutingModel.buildRoleModelOverridePolicy(
                                domainPolicy,
                                route: effectiveRouteBridge,
                                selection: OrbitModelRouteOverride(
                                    provider: selectedProvider,
                                    model: selectedModel.isEmpty ? nil : selectedModel,
                                    effort: eff
                                )
                            )
                        } else if let idx = domainPolicy.roleRules.firstIndex(where: { $0.role == slug }) {
                            domainPolicy.roleRules[idx].effort = eff
                            domainPolicy.preset = .custom
                        }
                        syncRawJsonDraft()
                    }
                )) {
                    Text(OrbitL10n.tr("Auto Effort")).tag(OrbitReasoningEffort?.none)
                    ForEach(OrbitReasoningEffort.allCases, id: \.self) { eff in
                        Text(eff.defaultLabel).tag(Optional(eff))
                    }
                }
                .labelsHidden()
                .frame(width: 118)
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func recommendedSourceSection(hostId: String) -> some View {
        Section {
            if let source = snapshot?.recommended_source {
                HStack(spacing: 8) {
                    AgentsSafetyBadge(text: source.source.uppercased(), tone: .info)
                    Text("Rev \(source.revision)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                    if let updated = source.manifest_updated_at ?? source.fetched_at {
                        Text("· \(updated)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            TextField(OrbitL10n.tr("Custom Recommended Manifest URL (optional)"), text: $customSourceUrl)
            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await pullRecommended(hostId: hostId, resetCustom: false) }
                } label: {
                    Label(OrbitL10n.tr("Apply Recommended"), systemImage: "icloud.and.arrow.down")
                }
                .disabled(isPullingRecommended)

                Button(OrbitL10n.tr("Pull & Reset Custom Overrides")) {
                    Task { @MainActor in await pullRecommended(hostId: hostId, resetCustom: true) }
                }
                .disabled(isPullingRecommended)
            }
        } header: {
            Text(OrbitL10n.tr("Recommended Routing Baseline"))
        }
    }

    @ViewBuilder
    private func advancedJsonSection(hostId: String) -> some View {
        Section {
            DisclosureGroup(OrbitL10n.tr("Advanced Raw Policy JSON"), isExpanded: $isAdvancedJsonExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    TextEditor(text: $rawJsonDraft)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 160)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                        )
                    HStack {
                        Spacer()
                        Button(OrbitL10n.tr("Apply Raw JSON")) {
                            Task { @MainActor in await saveRawJson(hostId: hostId, json: rawJsonDraft) }
                        }
                        .controlSize(.small)
                        .disabled(isSaving || rawJsonDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    private func roleDisplayName(_ role: OrbitCanonicalTaskRole) -> String {
        switch role {
        case .architecture: return OrbitL10n.tr("Architect")
        case .coding: return OrbitL10n.tr("Implementer / Coding")
        case .debug: return OrbitL10n.tr("Debugger")
        case .qaVerify: return OrbitL10n.tr("Reviewer & QA Tester")
        case .uiDesign: return OrbitL10n.tr("UI & Aesthetics")
        case .research: return OrbitL10n.tr("Researcher")
        case .writing: return OrbitL10n.tr("Technical Writer")
        case .proofread: return OrbitL10n.tr("Proofread & Polish")
        case .frontier: return OrbitL10n.tr("Frontier / Planner")
        case .quick: return OrbitL10n.tr("Quick / DevOps")
        }
    }

    private func modelsForProviderSlug(_ slug: String) -> [FfiProviderModelSpec] {
        guard let kind = OrbitMacAppStore.parseProviderKind(slug) else { return [] }
        return hostDetail?.providerCatalogs.first(where: { $0.provider == kind })?.models ?? []
    }

    private func applySnapshot(_ snap: WireTaskRoutingSnapshot) {
        snapshot = snap
        policyVersion = snap.policy.version
        projectPins = snap.policy.project_pins
        var modes: [String: String] = [:]
        for r in snap.policy.role_rules {
            if let m = r.mode { modes[r.role] = m }
        }
        roleModeBySlug = modes

        domainPolicy = OrbitTaskRoutingPolicy(
            enabled: snap.policy.enabled,
            preset: OrbitTaskRoutingPreset(rawValue: snap.policy.preset) ?? .autoZeroConfig,
            orchestratorModel: snap.policy.orchestrator_model.map {
                OrbitModelRouteOverride(
                    provider: $0.provider,
                    model: $0.model,
                    effort: $0.effort.flatMap(OrbitReasoningEffort.init(rawValue:))
                )
            },
            executorModel: snap.policy.executor_model.map {
                OrbitModelRouteOverride(
                    provider: $0.provider,
                    model: $0.model,
                    effort: $0.effort.flatMap(OrbitReasoningEffort.init(rawValue:))
                )
            },
            roleRules: snap.policy.role_rules.map { r in
                OrbitTaskRoleRule(
                    role: r.role,
                    enabled: r.enabled,
                    preferredProviders: r.preferred_providers,
                    preferredModels: r.preferred_models,
                    effort: r.effort.flatMap(OrbitReasoningEffort.init(rawValue:)),
                    mode: r.mode ?? "accept_edits",
                    preferDistinctFamily: r.prefer_distinct_family,
                    fanOut: r.fan_out,
                    fallbackToParent: r.fallback_to_parent
                )
            }
        )
        syncRawJsonDraft()
    }

    private func buildWirePolicy() -> WireTaskRoutingPolicy {
        let validSessionModes: Set<String> = ["default", "auto", "plan", "accept_edits", "full_access"]
        return WireTaskRoutingPolicy(
            version: policyVersion,
            enabled: domainPolicy.enabled,
            preset: domainPolicy.preset.rawValue,
            orchestrator_model: domainPolicy.orchestratorModel.map {
                WireTaskRouteOverride(provider: $0.provider, model: $0.model, effort: $0.effort?.rawValue)
            },
            executor_model: domainPolicy.executorModel.map {
                WireTaskRouteOverride(provider: $0.provider, model: $0.model, effort: $0.effort?.rawValue)
            },
            role_rules: domainPolicy.roleRules.map { r in
                let candidateMode = validSessionModes.contains(r.mode) ? r.mode : roleModeBySlug[r.role]
                return WireTaskRoleRule(
                    role: r.role,
                    enabled: r.enabled,
                    preferred_providers: r.preferredProviders,
                    preferred_models: r.preferredModels,
                    effort: r.effort?.rawValue,
                    mode: candidateMode.flatMap { validSessionModes.contains($0) ? $0 : nil },
                    prefer_distinct_family: r.preferDistinctFamily,
                    fan_out: max(1, min(3, r.fanOut)),
                    fallback_to_parent: r.fallbackToParent
                )
            },
            project_pins: projectPins
        )
    }

    private func syncRawJsonDraft() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(buildWirePolicy()),
           let text = String(data: data, encoding: .utf8) {
            rawJsonDraft = text
        }
    }

    private func loadPolicy(hostId: String) async {
        guard let core = store.session?.core else { return }
        isLoading = true
        errorMessage = nil
        do {
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.getTaskRoutingPolicyJson(hostId: hostId)
            }
            store.taskRoutingPolicyJson = raw
            if let data = raw.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(WireTaskRoutingSnapshot.self, from: data)
                applySnapshot(decoded)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func saveCurrentPolicy(hostId: String) async {
        do {
            let encoded = try JSONEncoder().encode(buildWirePolicy())
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            await saveRawJson(hostId: hostId, json: json)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveRawJson(hostId: String, json: String) async {
        guard let core = store.session?.core else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            let updatedRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateTaskRoutingPolicyJson(hostId: hostId, policyJson: json)
            }
            store.taskRoutingPolicyJson = updatedRaw
            if let data = updatedRaw.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(WireTaskRoutingSnapshot.self, from: data)
                applySnapshot(decoded)
            }
            store.showToast(OrbitL10n.tr("Saved Task Routing policy"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func pullRecommended(hostId: String, resetCustom: Bool) async {
        guard let core = store.session?.core else { return }
        isPullingRecommended = true
        errorMessage = nil
        defer { isPullingRecommended = false }
        let urlArg = customSourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let updatedRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.refreshRecommendedTaskRoutingJson(
                    hostId: hostId,
                    sourceUrl: urlArg.isEmpty ? nil : urlArg,
                    resetCustomOverrides: resetCustom
                )
            }
            store.taskRoutingPolicyJson = updatedRaw
            if let data = updatedRaw.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(WireTaskRoutingSnapshot.self, from: data)
                applySnapshot(decoded)
            }
            store.showToast(OrbitL10n.tr("Applied recommended 10-role routing"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

// MARK: - 5. OrbitMacSettingsSandboxAndGuardianView (Sandbox, Guardian Classifier & Permission Rules)

public struct OrbitMacSettingsSandboxAndGuardianView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    private enum SubTab: String, CaseIterable, Identifiable {
        case sandbox
        case guardian
        case permissionRules

        var id: String { rawValue }
        var title: String {
            switch self {
            case .sandbox: return OrbitL10n.tr("Sandbox")
            case .guardian: return OrbitL10n.tr("Guardian")
            case .permissionRules: return OrbitL10n.tr("Permission Rules")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette

    @State private var activeTab: SubTab = .sandbox
    @State private var isLoading: Bool = false
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?

    // Sandbox State
    @State private var sandboxMode: FfiSandboxMode = .workspaceWrite
    @State private var sandboxAllowNetwork: Bool = false
    @State private var sandboxWritableRoots: [String] = []
    @State private var sandboxDeniedReadPaths: [String] = []
    @State private var sandboxAllowedDomains: [String] = []
    @State private var sandboxDeniedDomains: [String] = []
    @State private var newWritablePathDraft: String = ""
    @State private var newDeniedPathDraft: String = ""
    @State private var newAllowedDomainDraft: String = ""

    // Guardian State
    @State private var guardianConfig = GuardianPolicyConfig(
        enabled: true,
        autoApproveMaxRisk: .low,
        useAiClassifierForMedium: true,
        classifierTimeoutMs: 5000,
        allowReadOnlyTools: true,
        allowWorkspaceTests: true,
        blockedCommandPatterns: [],
        trustedCommandPrefixes: [],
        llmTier2Enabled: false,
        llmProvider: nil,
        llmModel: nil,
        llmTimeoutMs: 8000
    )
    @State private var guardianAudits: [GuardianAuditEntry] = []
    @State private var newTrustedPrefixDraft: String = ""
    @State private var newBlockedPatternDraft: String = ""

    // Permission Rules State
    @State private var rawPermissionRules: [PermissionRuleRecord] = []
    @State private var ruleSearchQuery: String = ""
    @State private var ruleFilterTab: OrbitPermissionRuleFilterTab = .all
    @State private var isAddRuleSheetPresented: Bool = false
    @State private var isRevokeAllAlwaysAllowConfirmOpen: Bool = false

    public init(store: OrbitMacAppStore, hostId: String?) {
        self.store = store
        self.hostId = hostId
    }

    private var resolvedHostId: String? {
        AgentsSafetyWireHelper.resolveHostId(explicit: hostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    private var domainPermissionRules: [OrbitPermissionRuleRecord] {
        rawPermissionRules.map { rec in
            OrbitPermissionRuleRecord(
                id: rec.id,
                decision: rec.decision == .deny ? .deny : .allow,
                scopeKind: rec.scopeKind == .project ? .project : .host,
                projectCwd: rec.projectCwd,
                toolKind: mapToolKind(rec.toolKind),
                patternKind: mapPatternKind(rec.patternKind),
                provider: rec.provider.map(AgentsSafetyWireHelper.providerSlug),
                pattern: rec.pattern,
                source: rec.source == .alwaysAllowGrant ? .alwaysAllowGrant : .manual,
                note: rec.note
            )
        }
    }

    public var body: some View {
        Group {
            if let hid = resolvedHostId {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Picker("", selection: $activeTab) {
                            ForEach(SubTab.allCases) { tab in
                                Text(tab.title).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 400)
                        Spacer()
                        if isLoading || isSaving {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.bar)

                    OrbitMacHairline()

                    if let errorMessage {
                        AgentsSafetyErrorBanner(
                            message: errorMessage,
                            onRetry: { Task { @MainActor in await loadAll(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }

                    Form {
                        switch activeTab {
                        case .sandbox:
                            sandboxSections(hostId: hid)
                        case .guardian:
                            guardianSections(hostId: hid)
                        case .permissionRules:
                            permissionRulesSections(hostId: hid)
                        }
                    }
                    .formStyle(.grouped)
                }
                .task(id: hid) {
                    await loadAll(hostId: hid)
                }
            } else {
                AgentsSafetyEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to configure filesystem sandbox, Guardian classifier, and permission rules.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $isAddRuleSheetPresented) {
            if let hid = resolvedHostId {
                AddPermissionRuleSheet(
                    workspaceOptions: availableWorkspacePaths
                ) { input in
                    Task { @MainActor in
                        await upsertPermissionRule(hostId: hid, input: input)
                        isAddRuleSheetPresented = false
                    }
                } onCancel: {
                    isAddRuleSheetPresented = false
                }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Revoke All Always-Allow Rules?"),
            isPresented: $isRevokeAllAlwaysAllowConfirmOpen,
            titleVisibility: .visible
        ) {
            if let hid = resolvedHostId {
                Button(OrbitL10n.tr("Revoke All"), role: .destructive) {
                    Task { @MainActor in await revokeAllAlwaysAllowRules(hostId: hid) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("All session-granted Always-Allow rules on this host will be removed. Manual Allow/Deny rules remain untouched."))
        }
    }

    private var availableWorkspacePaths: [String] {
        var paths: [String] = []
        for p in (hostDetail?.discoveredProjects ?? []) where !paths.contains(p.path) {
            paths.append(p.path)
        }
        for a in (hostDetail?.agents ?? []) where !a.cwd.isEmpty && !paths.contains(a.cwd) {
            paths.append(a.cwd)
        }
        return paths
    }

    // MARK: Tab 1 — Filesystem Sandbox

    @ViewBuilder
    private func sandboxSections(hostId: String) -> some View {
        Section {
            Picker(OrbitL10n.tr("Sandbox Isolation Mode"), selection: $sandboxMode) {
                Text(OrbitL10n.tr("Off")).tag(FfiSandboxMode.off)
                Text(OrbitL10n.tr("Workspace Write")).tag(FfiSandboxMode.workspaceWrite)
                Text(OrbitL10n.tr("Strict Read-Only")).tag(FfiSandboxMode.strictReadOnly)
            }
            .pickerStyle(.segmented)

            Toggle(OrbitL10n.tr("Allow Outbound Network Access"), isOn: $sandboxAllowNetwork)

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(palette.direct)
                    .padding(.top, 1)
                Text(OrbitL10n.tr("Host credential directories (~/.ssh, ~/.aws, ~/.gnupg, ~/.kube, ~/.orbit/pairing-secret) are always protected when sandboxing is active."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(OrbitL10n.tr("OS Sandbox Policy"))
        }

        Section {
            ForEach(sandboxWritableRoots, id: \.self) { path in
                HStack {
                    Text(path)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(role: .destructive) {
                        sandboxWritableRoots.removeAll { $0 == path }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("/path/to/writable/directory"), text: $newWritablePathDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add")) {
                    appendUniquePath(&sandboxWritableRoots, draft: &newWritablePathDraft)
                }
                .controlSize(.small)
                .disabled(newWritablePathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(OrbitL10n.tr("Browse…")) {
                    if let chosen = chooseLocalPath(canChooseDirectories: true, canChooseFiles: false) {
                        if !sandboxWritableRoots.contains(chosen) {
                            sandboxWritableRoots.append(chosen)
                        }
                    }
                }
                .controlSize(.small)
            }
        } header: {
            Text(OrbitL10n.tr("Additional Writable Paths"))
        }

        Section {
            ForEach(sandboxDeniedReadPaths, id: \.self) { path in
                HStack {
                    Text(path)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(role: .destructive) {
                        sandboxDeniedReadPaths.removeAll { $0 == path }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("~/.secrets or /path/to/deny"), text: $newDeniedPathDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add")) {
                    appendUniquePath(&sandboxDeniedReadPaths, draft: &newDeniedPathDraft)
                }
                .controlSize(.small)
                .disabled(newDeniedPathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(OrbitL10n.tr("Browse…")) {
                    if let chosen = chooseLocalPath(canChooseDirectories: true, canChooseFiles: true) {
                        if !sandboxDeniedReadPaths.contains(chosen) {
                            sandboxDeniedReadPaths.append(chosen)
                        }
                    }
                }
                .controlSize(.small)
            }
        } header: {
            Text(OrbitL10n.tr("Denied Read Paths"))
        }

        Section {
            ForEach(sandboxAllowedDomains, id: \.self) { domain in
                HStack {
                    Text(domain).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button(role: .destructive) {
                        sandboxAllowedDomains.removeAll { $0 == domain }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Allowlisted domain (e.g. api.github.com)"), text: $newAllowedDomainDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add")) {
                    appendUniquePath(&sandboxAllowedDomains, draft: &newAllowedDomainDraft)
                }
                .controlSize(.small)
                .disabled(newAllowedDomainDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack {
                Button(OrbitL10n.tr("Reset to Host Default")) {
                    Task { @MainActor in await saveSandboxPolicy(hostId: hostId, resetToDefault: true) }
                }
                .disabled(isSaving)
                Spacer()
                Button(OrbitL10n.tr("Save Sandbox Policy")) {
                    Task { @MainActor in await saveSandboxPolicy(hostId: hostId, resetToDefault: false) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving)
            }
        } header: {
            Text(OrbitL10n.tr("Network Allowlist & Persistence"))
        }
    }

    // MARK: Tab 2 — Guardian Safety Classifier & Live Decisions

    @ViewBuilder
    private func guardianSections(hostId: String) -> some View {
        Section {
            Toggle(OrbitL10n.tr("Enable Guardian Auto-Approval Classifier"), isOn: $guardianConfig.enabled)

            Picker(OrbitL10n.tr("Auto-Approve Up To Risk Level"), selection: $guardianConfig.autoApproveMaxRisk) {
                Text(OrbitL10n.tr("Low Risk Only")).tag(GuardianRiskLevel.low)
                Text(OrbitL10n.tr("Medium Risk (with Tier-2)")).tag(GuardianRiskLevel.medium)
            }

            Toggle(OrbitL10n.tr("Auto-Approve Read-Only Tools"), isOn: $guardianConfig.allowReadOnlyTools)
            Toggle(OrbitL10n.tr("Auto-Approve Workspace Tests"), isOn: $guardianConfig.allowWorkspaceTests)
        } header: {
            Text(OrbitL10n.tr("Guardian Safety Policy"))
        }

        Section {
            Toggle(OrbitL10n.tr("Enable Tier-2 AI Risk Classifier for Medium Risk"), isOn: $guardianConfig.useAiClassifierForMedium)
            Toggle(OrbitL10n.tr("Use LLM Second-Opinion Classifier"), isOn: $guardianConfig.llmTier2Enabled)
            if guardianConfig.llmTier2Enabled {
                Picker(OrbitL10n.tr("Classifier Provider"), selection: $guardianConfig.llmProvider) {
                    Text(OrbitL10n.tr("Auto")).tag(ProviderKind?.none)
                    Text("Claude Code").tag(Optional(ProviderKind.claudeCode))
                    Text("Codex").tag(Optional(ProviderKind.codex))
                    Text("Antigravity").tag(Optional(ProviderKind.antigravity))
                }
                TextField(
                    OrbitL10n.tr("Classifier Model (optional)"),
                    text: Binding(
                        get: { guardianConfig.llmModel ?? "" },
                        set: { guardianConfig.llmModel = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                    )
                )
                Picker(OrbitL10n.tr("LLM Timeout"), selection: $guardianConfig.llmTimeoutMs) {
                    Text("4s").tag(UInt64(4_000))
                    Text("8s").tag(UInt64(8_000))
                    Text("12s").tag(UInt64(12_000))
                    Text("20s").tag(UInt64(20_000))
                }
            }
        } header: {
            Text(OrbitL10n.tr("Tier-2 Classifier Settings"))
        }

        Section {
            ForEach(guardianConfig.trustedCommandPrefixes, id: \.self) { prefix in
                HStack {
                    Text(prefix).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button(role: .destructive) {
                        guardianConfig.trustedCommandPrefixes.removeAll { $0 == prefix }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Trusted command prefix (e.g. cargo test)"), text: $newTrustedPrefixDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add")) {
                    appendUniquePath(&guardianConfig.trustedCommandPrefixes, draft: &newTrustedPrefixDraft)
                }
                .controlSize(.small)
                .disabled(newTrustedPrefixDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            OrbitMacHairline()

            ForEach(guardianConfig.blockedCommandPatterns, id: \.self) { pattern in
                HStack {
                    Text(pattern).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button(role: .destructive) {
                        guardianConfig.blockedCommandPatterns.removeAll { $0 == pattern }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.danger)
                }
            }
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Blocked command pattern (e.g. rm -rf /)"), text: $newBlockedPatternDraft)
                    .textFieldStyle(.roundedBorder)
                Button(OrbitL10n.tr("Add")) {
                    appendUniquePath(&guardianConfig.blockedCommandPatterns, draft: &newBlockedPatternDraft)
                }
                .controlSize(.small)
                .disabled(newBlockedPatternDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Save Guardian Config")) {
                    Task { @MainActor in await saveGuardianConfig(hostId: hostId) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving)
            }
        } header: {
            Text(OrbitL10n.tr("Trusted Prefixes & Blocked Patterns"))
        }

        Section {
            if guardianAudits.isEmpty {
                Text(OrbitL10n.tr("No recent Guardian safety decisions recorded on this host."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(guardianAudits, id: \.id) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            AgentsSafetyBadge(
                                text: guardianDecisionLabel(entry.assessment.decision),
                                tone: guardianDecisionTone(entry.assessment.decision)
                            )
                            AgentsSafetyBadge(
                                text: guardianRiskLabel(entry.assessment.riskLevel),
                                tone: guardianRiskTone(entry.assessment.riskLevel)
                            )
                            AgentsSafetyBadge(text: entry.assessment.classifierTier)
                            Text(entry.toolName)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            Spacer()
                            Text("\(entry.assessment.latencyMs)ms · \(AgentsSafetyWireHelper.formatTimestampMs(entry.decidedAtMs))")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if !entry.targetSummary.isEmpty {
                            Text(entry.targetSummary)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(2)
                        }
                        if !entry.assessment.reason.isEmpty {
                            Text(entry.assessment.reason)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        } header: {
            Text(OrbitL10n.fmt("Recent Guardian Decisions (%d)", guardianAudits.count))
        }
    }

    // MARK: Tab 3 — Permission Rules Ledger

    @ViewBuilder
    private func permissionRulesSections(hostId: String) -> some View {
        let filtered = OrbitPermissionRulesModel.filterRules(
            domainPermissionRules,
            query: ruleSearchQuery,
            filter: ruleFilterTab
        )
        let groups = OrbitPermissionRulesModel.groupRulesByScope(
            filtered,
            hostScopeLabel: OrbitL10n.tr("Host-wide Rules")
        )
        let alwaysAllowCount = OrbitPermissionRulesModel.countAlwaysAllowRules(domainPermissionRules)
        let rawById = Dictionary(uniqueKeysWithValues: rawPermissionRules.map { ($0.id, $0) })

        Section {
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Search rules, tools, paths, notes…"), text: $ruleSearchQuery)
                    .textFieldStyle(.roundedBorder)
                Button {
                    isAddRuleSheetPresented = true
                } label: {
                    Label(OrbitL10n.tr("Add Rule"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Picker("", selection: $ruleFilterTab) {
                    Text(OrbitL10n.tr("All")).tag(OrbitPermissionRuleFilterTab.all)
                    Text(OrbitL10n.tr("Always Allow")).tag(OrbitPermissionRuleFilterTab.alwaysAllow)
                    Text(OrbitL10n.tr("Manual")).tag(OrbitPermissionRuleFilterTab.manual)
                    Text(OrbitL10n.tr("Deny")).tag(OrbitPermissionRuleFilterTab.deny)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)

                Spacer()

                if alwaysAllowCount > 0 {
                    Button(role: .destructive) {
                        isRevokeAllAlwaysAllowConfirmOpen = true
                    } label: {
                        Text(OrbitL10n.fmt("Revoke Always-Allow (%d)", alwaysAllowCount))
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Filter & Manage Rules"))
        }

        if groups.isEmpty {
            Section {
                Text(rawPermissionRules.isEmpty
                     ? OrbitL10n.tr("No persistent permission rules configured on this host.")
                     : OrbitL10n.tr("No permission rules match your current filter."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(groups) { group in
                Section {
                    ForEach(group.rules) { rule in
                        let raw = rawById[rule.id]
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    AgentsSafetyBadge(
                                        text: rule.decision == .allow ? OrbitL10n.tr("Allow") : OrbitL10n.tr("Deny"),
                                        tone: rule.decision == .allow ? .success : .danger
                                    )
                                    AgentsSafetyBadge(
                                        text: rule.source == .alwaysAllowGrant ? OrbitL10n.tr("Always Allow") : OrbitL10n.tr("Manual"),
                                        tone: rule.source == .alwaysAllowGrant ? .info : .neutral
                                    )
                                    AgentsSafetyBadge(text: rule.toolKind.rawValue)
                                    AgentsSafetyBadge(text: rule.patternKind.rawValue)
                                    if let prov = rule.provider, !prov.isEmpty {
                                        AgentsSafetyBadge(text: AgentsSafetyWireHelper.providerLabel(prov))
                                    }
                                }
                                Text(rule.pattern)
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .textSelection(.enabled)
                                HStack(spacing: 8) {
                                    if let raw, raw.matchCount > 0 {
                                        Text(OrbitL10n.fmt("Matched %llu×", raw.matchCount))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    if let note = rule.note, !note.isEmpty {
                                        Text(note)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            Spacer()
                            Button(role: .destructive) {
                                Task { @MainActor in await deletePermissionRule(hostId: hostId, ruleId: rule.id) }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                            .help(OrbitL10n.tr("Delete Rule"))
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("\(group.scopeLabel) (\(group.rules.count))")
                }
            }
        }
    }

    // MARK: Helpers & RPCs

    private func appendUniquePath(_ array: inout [String], draft: inout String) {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !array.contains(trimmed) {
            array.append(trimmed)
        }
        draft = ""
    }

    private func chooseLocalPath(canChooseDirectories: Bool, canChooseFiles: Bool) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = canChooseDirectories
        panel.canChooseFiles = canChooseFiles
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private func mapToolKind(_ k: PermissionRuleToolKind) -> OrbitPermissionRuleToolKind {
        switch k {
        case .shell: return .shell
        case .fileWrite: return .fileWrite
        case .fileRead: return .fileRead
        case .mcpTool: return .mcpTool
        case .network: return .network
        case .any: return .any
        }
    }

    private func mapPatternKind(_ k: PermissionRulePatternKind) -> OrbitPermissionRulePatternKind {
        switch k {
        case .commandPrefix, .exactCommand: return .commandPrefix
        case .pathGlob: return .pathGlob
        case .toolName: return .toolName
        }
    }

    private func guardianDecisionLabel(_ d: GuardianDecision) -> String {
        switch d {
        case .autoAllow: return OrbitL10n.tr("Auto-Allow")
        case .requireHuman: return OrbitL10n.tr("Human")
        case .autoDeny: return OrbitL10n.tr("Auto-Deny")
        }
    }

    private func guardianDecisionTone(_ d: GuardianDecision) -> AgentsSafetyBadgeTone {
        switch d {
        case .autoAllow: return .success
        case .requireHuman: return .warning
        case .autoDeny: return .danger
        }
    }

    private func guardianRiskLabel(_ r: GuardianRiskLevel) -> String {
        switch r {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .critical: return "Critical"
        }
    }

    private func guardianRiskTone(_ r: GuardianRiskLevel) -> AgentsSafetyBadgeTone {
        switch r {
        case .low: return .success
        case .medium: return .warning
        case .high, .critical: return .danger
        }
    }

    private func loadAll(hostId: String) async {
        guard let core = store.session?.core else { return }
        isLoading = true
        errorMessage = nil

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                do {
                    let policy = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.getSandboxConfig(hostId: hostId)
                    }
                    store.activeSandboxPolicy = policy
                    if let policy {
                        sandboxMode = policy.mode
                        sandboxAllowNetwork = policy.allowNetwork
                        sandboxWritableRoots = policy.writableRoots
                        sandboxDeniedReadPaths = policy.deniedReadPaths
                        sandboxAllowedDomains = policy.allowedDomains
                        sandboxDeniedDomains = policy.deniedDomains
                    }
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            group.addTask { @MainActor in
                do {
                    let snap = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.getGuardianConfig(hostId: hostId)
                    }
                    guardianConfig = snap.config
                    guardianAudits = snap.recentAudits
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            group.addTask { @MainActor in
                do {
                    let rules = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.listPermissionRules(hostId: hostId, projectCwd: nil)
                    }
                    rawPermissionRules = rules
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
        isLoading = false
    }

    private func saveSandboxPolicy(hostId: String, resetToDefault: Bool) async {
        guard let core = store.session?.core, let desktop = store.session?.desktop else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            let payloadJson: String?
            if resetToDefault {
                payloadJson = nil
            } else {
                let modeSlug: String = {
                    switch sandboxMode {
                    case .off: return "off"
                    case .workspaceWrite: return "workspace_write"
                    case .strictReadOnly: return "strict_read_only"
                    }
                }()
                let wire = WireSandboxPolicy(
                    mode: modeSlug,
                    writable_roots: sandboxWritableRoots,
                    denied_read_paths: sandboxDeniedReadPaths,
                    allow_network: sandboxAllowNetwork,
                    allowed_domains: sandboxAllowedDomains,
                    denied_domains: sandboxDeniedDomains
                )
                let encoded = try JSONEncoder().encode(wire)
                payloadJson = String(data: encoded, encoding: .utf8)
            }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateSandboxConfigJson(hostId: hostId, sandboxPolicyJson: payloadJson)
            }
            let refreshed = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.getSandboxConfig(hostId: hostId)
            }
            store.activeSandboxPolicy = refreshed
            if let refreshed {
                sandboxMode = refreshed.mode
                sandboxAllowNetwork = refreshed.allowNetwork
                sandboxWritableRoots = refreshed.writableRoots
                sandboxDeniedReadPaths = refreshed.deniedReadPaths
                sandboxAllowedDomains = refreshed.allowedDomains
                sandboxDeniedDomains = refreshed.deniedDomains
            }
            store.showToast(OrbitL10n.tr("Updated Sandbox policy"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveGuardianConfig(hostId: String) async {
        guard let core = store.session?.core else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        let config = guardianConfig
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateGuardianConfig(hostId: hostId, config: config)
            }
            guardianConfig = updated.config
            guardianAudits = updated.recentAudits
            store.showToast(OrbitL10n.tr("Updated Guardian policy"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upsertPermissionRule(hostId: String, input: UpsertPermissionRuleInput) async {
        guard let core = store.session?.core else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.upsertPermissionRule(hostId: hostId, rule: input)
            }
            rawPermissionRules = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPermissionRules(hostId: hostId, projectCwd: nil)
            }
            store.showToast(OrbitL10n.tr("Saved permission rule"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deletePermissionRule(hostId: String, ruleId: String) async {
        guard let core = store.session?.core else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deletePermissionRule(hostId: hostId, ruleId: ruleId)
            }
            rawPermissionRules.removeAll { $0.id == ruleId }
            store.showToast(OrbitL10n.tr("Deleted permission rule"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func revokeAllAlwaysAllowRules(hostId: String) async {
        guard let core = store.session?.core else { return }
        let idsToDelete = rawPermissionRules
            .filter { $0.source == .alwaysAllowGrant }
            .map(\.id)
        guard !idsToDelete.isEmpty else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                for id in idsToDelete {
                    _ = try core.deletePermissionRule(hostId: hostId, ruleId: id)
                }
            }
            rawPermissionRules.removeAll { idsToDelete.contains($0.id) }
            store.showToast(OrbitL10n.fmt("Revoked %d Always-Allow rule(s)", idsToDelete.count), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct AddPermissionRuleSheet: View {
    let workspaceOptions: [String]
    let onSave: (UpsertPermissionRuleInput) -> Void
    let onCancel: () -> Void

    @State private var draft = OrbitPermissionRulesModel.createInitialDraft()
    @State private var exactCommandMode: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Add Permission Rule"))
                .font(.headline)

            Form {
                Picker(OrbitL10n.tr("Decision"), selection: $draft.decision) {
                    Text(OrbitL10n.tr("Allow")).tag(OrbitPermissionRuleDecision.allow)
                    Text(OrbitL10n.tr("Deny")).tag(OrbitPermissionRuleDecision.deny)
                }
                .pickerStyle(.segmented)

                Picker(OrbitL10n.tr("Scope"), selection: $draft.scopeKind) {
                    Text(OrbitL10n.tr("Host-wide")).tag(OrbitPermissionRuleScopeKind.host)
                    Text(OrbitL10n.tr("Project Directory")).tag(OrbitPermissionRuleScopeKind.project)
                }

                if draft.scopeKind == .project {
                    TextField(OrbitL10n.tr("Project path"), text: $draft.projectCwd)
                    if !workspaceOptions.isEmpty {
                        Picker(OrbitL10n.tr("Quick Pick"), selection: $draft.projectCwd) {
                            Text(OrbitL10n.tr("Choose workspace…")).tag("")
                            ForEach(workspaceOptions, id: \.self) { path in
                                Text(OrbitPathLogic.compactPath(path)).tag(path)
                            }
                        }
                    }
                }

                Picker(OrbitL10n.tr("Provider"), selection: $draft.provider) {
                    Text(OrbitL10n.tr("All Providers")).tag("all")
                    Text("Claude Code").tag("claude_code")
                    Text("Codex").tag("codex")
                    Text("Antigravity").tag("antigravity")
                    Text("Gemini CLI").tag("gemini_cli")
                    Text("OpenCode").tag("opencode")
                }

                Picker(OrbitL10n.tr("Tool Kind"), selection: $draft.toolKind) {
                    Text("Shell").tag(OrbitPermissionRuleToolKind.shell)
                    Text("File Write").tag(OrbitPermissionRuleToolKind.fileWrite)
                    Text("File Read").tag(OrbitPermissionRuleToolKind.fileRead)
                    Text("MCP Tool").tag(OrbitPermissionRuleToolKind.mcpTool)
                    Text("Network").tag(OrbitPermissionRuleToolKind.network)
                    Text("Any Tool").tag(OrbitPermissionRuleToolKind.any)
                }
                .onChange(of: draft.toolKind) { _, next in
                    draft.patternKind = OrbitPermissionRulesModel.defaultPatternKind(for: next)
                    if next != .shell { exactCommandMode = false }
                }

                Picker(OrbitL10n.tr("Pattern Kind"), selection: $draft.patternKind) {
                    Text("Command Prefix").tag(OrbitPermissionRulePatternKind.commandPrefix)
                    Text("Path Glob").tag(OrbitPermissionRulePatternKind.pathGlob)
                    Text("Tool Name").tag(OrbitPermissionRulePatternKind.toolName)
                }

                if draft.patternKind == .commandPrefix {
                    Toggle(OrbitL10n.tr("Match exact command only"), isOn: $exactCommandMode)
                }

                TextField(OrbitL10n.tr("Pattern (e.g. git status, src/**/*.ts)"), text: $draft.pattern)
                TextField(OrbitL10n.tr("Note (optional)"), text: $draft.note)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Save Rule")) {
                    let cleanPattern = draft.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanCwd = draft.projectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanNote = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
                    let protoPattern: PermissionRulePatternKind = {
                        switch draft.patternKind {
                        case .commandPrefix: return exactCommandMode ? .exactCommand : .commandPrefix
                        case .pathGlob: return .pathGlob
                        case .toolName: return .toolName
                        }
                    }()
                    let protoTool: PermissionRuleToolKind = {
                        switch draft.toolKind {
                        case .shell: return .shell
                        case .fileWrite: return .fileWrite
                        case .fileRead: return .fileRead
                        case .mcpTool: return .mcpTool
                        case .network: return .network
                        case .any: return .any
                        }
                    }()
                    let input = UpsertPermissionRuleInput(
                        id: nil,
                        scopeKind: draft.scopeKind == .project ? .project : .host,
                        projectCwd: draft.scopeKind == .project && !cleanCwd.isEmpty ? cleanCwd : nil,
                        provider: draft.provider == "all" ? nil : AgentsSafetyWireHelper.protocolProvider(fromSlug: draft.provider),
                        toolKind: protoTool,
                        patternKind: protoPattern,
                        pattern: cleanPattern,
                        decision: draft.decision == .deny ? .deny : .allow,
                        source: .manual,
                        note: cleanNote.isEmpty ? nil : cleanNote
                    )
                    onSave(input)
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480, height: 500)
    }
}

// MARK: - 6. OrbitMacSettingsSecurityAndAuditView (Keychain/DB Protection & Cryptographic Audit Chain)

public struct OrbitMacSettingsSecurityAndAuditView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    @Environment(\.orbitPalette) private var palette

    @State private var verification: WireAuditChainVerification?
    @State private var auditEvents: [ParsedAuditEventRow] = []
    @State private var nextAfterSeq: UInt64?
    @State private var searchQuery: String = ""
    @State private var selectedEventType: String = "all"
    @State private var expandedEventId: String?
    @State private var isLoading: Bool = false
    @State private var isExporting: Bool = false
    @State private var errorMessage: String?

    public init(store: OrbitMacAppStore, hostId: String?) {
        self.store = store
        self.hostId = hostId
    }

    private var resolvedHostId: String? {
        AgentsSafetyWireHelper.resolveHostId(explicit: hostId, store: store)
    }

    private var hostCard: FfiHostCard? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.hosts.first(where: { $0.hostId == hid })
            ?? store.fleet.detail(forHostId: hid)?.host
    }

    private var distinctEventTypes: [String] {
        Array(Set(auditEvents.map(\.eventType))).sorted()
    }

    private var filteredEvents: [ParsedAuditEventRow] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return auditEvents.filter { row in
            if selectedEventType != "all" && row.eventType != selectedEventType {
                return false
            }
            guard !q.isEmpty else { return true }
            return row.eventType.lowercased().contains(q)
                || row.actor.lowercased().contains(q)
                || row.summary.lowercased().contains(q)
                || row.hashPrefix.lowercased().contains(q)
                || "\(row.seq)".contains(q)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let errorMessage {
                AgentsSafetyErrorBanner(
                    message: errorMessage,
                    onRetry: {
                        if let hid = resolvedHostId {
                            Task { @MainActor in await loadAudit(hostId: hid) }
                        }
                    },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }

            Form {
                keychainAndDatabaseSection
                if let hid = resolvedHostId {
                    auditChainStatusSection(hostId: hid)
                    auditEventsSection(hostId: hid)
                }
            }
            .formStyle(.grouped)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: resolvedHostId ?? "") {
            if let hid = resolvedHostId {
                await loadAudit(hostId: hid)
            }
        }
    }

    @ViewBuilder
    private var keychainAndDatabaseSection: some View {
        Section {
            LabeledContent(OrbitL10n.tr("Orbit Home"), value: OrbitMacAppStore.resolveOrbitHomeDirectory().path)
            LabeledContent(OrbitL10n.tr("Database Path"), value: store.activeDbURL?.path ?? "—")
            LabeledContent(OrbitL10n.tr("Keychain Source"), value: store.masterKeySource?.rawValue ?? "—")
            HStack {
                Text(OrbitL10n.tr("Database Protection Mode"))
                Spacer()
                AgentsSafetyBadge(
                    text: store.isUsingIsolatedDevDatabase
                        ? OrbitL10n.tr("Isolated Unsigned Debug DB")
                        : OrbitL10n.tr("Production Exclusive-Locked Keyed DB"),
                    tone: store.isUsingIsolatedDevDatabase ? .warning : .success
                )
            }
            LabeledContent(OrbitL10n.tr("Transport E2EE Cipher"), value: "Noise_NKpsk0_25519_ChaChaPoly_SHA256")
            if let card = hostCard {
                LabeledContent(OrbitL10n.tr("Daemon Pubkey"), value: String(card.daemonPubkeyB64.prefix(24)) + "…")
            }
            if let dbURL = store.activeDbURL {
                HStack {
                    Spacer()
                    Button(OrbitL10n.tr("Reveal Database in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([dbURL])
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text(OrbitL10n.tr("macOS Keychain & Database Protection"))
        }
    }

    @ViewBuilder
    private func auditChainStatusSection(hostId: String) -> some View {
        Section {
            HStack(spacing: 10) {
                if let ver = verification {
                    let intact = ver.broken_seq == nil
                    Image(systemName: intact ? "checkmark.shield.fill" : "xmark.shield.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(intact ? palette.direct : palette.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(intact
                             ? OrbitL10n.tr("Hash-Chain Integrity Verified")
                             : OrbitL10n.fmt("Integrity Break Detected at Seq #%llu", ver.broken_seq ?? 0))
                            .font(.system(size: 13, weight: .semibold))
                        Text(OrbitL10n.fmt(
                            "%llu verified entries · %llu signed checkpoints",
                            ver.verified_entries,
                            ver.signed_checkpoints
                        ))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Text(isLoading
                         ? OrbitL10n.tr("Verifying cryptographic audit chain…")
                         : OrbitL10n.tr("Audit chain status unavailable"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isLoading || isExporting {
                    ProgressView().controlSize(.small)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await loadAudit(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Verify Chain"), systemImage: "checkmark.shield")
                }
                .controlSize(.small)
                .disabled(isLoading)

                Button {
                    Task { @MainActor in await exportAuditJsonlViaSavePanel(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Export JSONL…"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isExporting)

                Button {
                    Task { @MainActor in await exportDiagnosticBundleViaSavePanel(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Diagnostic Bundle…"), systemImage: "stethoscope")
                }
                .controlSize(.small)
                .disabled(isExporting)
            }
        } header: {
            Text(OrbitL10n.tr("Cryptographic Audit Chain"))
        }
    }

    @ViewBuilder
    private func auditEventsSection(hostId: String) -> some View {
        Section {
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Search audit events, actors, hashes…"), text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                Picker(OrbitL10n.tr("Event Type"), selection: $selectedEventType) {
                    Text(OrbitL10n.tr("All Events")).tag("all")
                    ForEach(distinctEventTypes, id: \.self) { kind in
                        Text(kind).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: 180)
            }

            if filteredEvents.isEmpty {
                Text(auditEvents.isEmpty
                     ? OrbitL10n.tr("No audit entries returned for this host.")
                     : OrbitL10n.tr("No audit entries match your search filter."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredEvents) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("#\(row.seq)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                            AgentsSafetyBadge(text: row.eventType, tone: .info)
                            if !row.actor.isEmpty {
                                Text(row.actor)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            Spacer()
                            if !row.hashPrefix.isEmpty {
                                Text(row.hashPrefix)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.fgFaint)
                            }
                            Text(row.timestamp)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Button {
                                expandedEventId = expandedEventId == row.id ? nil : row.id
                            } label: {
                                Image(systemName: expandedEventId == row.id ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.plain)
                        }
                        if !row.summary.isEmpty {
                            Text(row.summary)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(expandedEventId == row.id ? nil : 2)
                        }
                        if expandedEventId == row.id {
                            Text(verbatim: row.rawJson)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    .padding(.vertical, 3)
                }

                if let cursor = nextAfterSeq {
                    HStack {
                        Spacer()
                        Button(OrbitL10n.tr("Load More Events")) {
                            Task { @MainActor in await loadMoreAuditEvents(hostId: hostId, afterSeq: cursor) }
                        }
                        .controlSize(.small)
                        .disabled(isLoading)
                    }
                }
            }
        } header: {
            Text(OrbitL10n.fmt("Audit Ledger (%d loaded)", filteredEvents.count))
        }
    }

    private func parseAuditJsonl(_ jsonl: String) -> [ParsedAuditEventRow] {
        var rows: [ParsedAuditEventRow] = []
        let lines = jsonl.split(whereSeparator: \.isNewline)
        for (idx, sub) in lines.enumerated() {
            let line = String(sub).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            var seq: UInt64 = UInt64(idx + 1)
            var timestamp = ""
            var eventType = "event"
            var actor = ""
            var summary = ""
            var hashPrefix = ""

            if let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let s = obj["seq"] as? UInt64 {
                    seq = s
                } else if let s = obj["seq"] as? Int, s >= 0 {
                    seq = UInt64(s)
                }
                if let ts = obj["timestamp"] as? String ?? obj["created_at"] as? String {
                    timestamp = ts
                } else if let ms = obj["timestamp_ms"] as? UInt64 {
                    timestamp = AgentsSafetyWireHelper.formatTimestampMs(ms)
                }
                if let kind = obj["event_type"] as? String
                    ?? obj["category"] as? String
                    ?? obj["kind"] as? String
                    ?? obj["action"] as? String {
                    eventType = kind
                }
                actor = (obj["actor"] as? String) ?? (obj["agent_id"] as? String) ?? ""
                summary = (obj["summary"] as? String)
                    ?? (obj["detail"] as? String)
                    ?? (obj["reason"] as? String)
                    ?? ""
                if let h = obj["entry_hash"] as? String ?? obj["hash"] as? String {
                    hashPrefix = String(h.prefix(12))
                }
            }
            rows.append(
                ParsedAuditEventRow(
                    id: "\(seq)::\(idx)",
                    seq: seq,
                    timestamp: timestamp,
                    eventType: eventType,
                    actor: actor,
                    summary: summary,
                    hashPrefix: hashPrefix,
                    rawJson: line
                )
            )
        }
        return rows
    }

    private func loadAudit(hostId: String) async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        errorMessage = nil
        do {
            let statusRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getAuditChainStatusJson(hostId: hostId)
            }
            if let data = statusRaw.data(using: .utf8) {
                verification = try JSONDecoder().decode(WireAuditChainVerification.self, from: data)
            }
            let exportRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.exportAuditChainJson(hostId: hostId, afterSeq: 0)
            }
            if let data = exportRaw.data(using: .utf8) {
                let page = try JSONDecoder().decode(WireAuditChainExportView.self, from: data)
                auditEvents = parseAuditJsonl(page.jsonl)
                nextAfterSeq = page.next_after_seq
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func loadMoreAuditEvents(hostId: String, afterSeq: UInt64) async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let exportRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.exportAuditChainJson(hostId: hostId, afterSeq: afterSeq)
            }
            if let data = exportRaw.data(using: .utf8) {
                let page = try JSONDecoder().decode(WireAuditChainExportView.self, from: data)
                let more = parseAuditJsonl(page.jsonl)
                auditEvents.append(contentsOf: more)
                nextAfterSeq = page.next_after_seq
            }
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func exportAuditJsonlViaSavePanel(hostId: String) async {
        guard let desktop = store.session?.desktop else { return }
        let safeHost = (hostCard?.displayName ?? hostId)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbit-audit-\(safeHost).jsonl"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destUrl = panel.url else { return }

        isExporting = true
        errorMessage = nil
        defer { isExporting = false }

        do {
            let fullJsonl: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                var chunks: [String] = []
                var cursor: UInt64 = 0
                for _ in 0..<200 {
                    let raw = try desktop.exportAuditChainJson(hostId: hostId, afterSeq: cursor)
                    guard let data = raw.data(using: .utf8) else { break }
                    let page = try JSONDecoder().decode(WireAuditChainExportView.self, from: data)
                    let trimmed = page.jsonl.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        chunks.append(trimmed)
                    }
                    guard let next = page.next_after_seq, next > cursor else { break }
                    cursor = next
                }
                return chunks.joined(separator: "\n") + (chunks.isEmpty ? "" : "\n")
            }
            guard let data = fullJsonl.data(using: .utf8) else { return }
            try await OrbitSettingsSecureExport.writePrivateFile(data: data, to: destUrl)
            store.showToast(
                OrbitL10n.fmt("Exported audit chain to %@", destUrl.lastPathComponent),
                style: .success,
                actionLabel: OrbitL10n.tr("Reveal"),
                actionKind: .revealInFinder(destUrl.path)
            )
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func exportDiagnosticBundleViaSavePanel(hostId: String) async {
        guard let desktop = store.session?.desktop else { return }
        let safeHost = (hostCard?.displayName ?? hostId)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbit-diagnostics-\(safeHost).json"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destUrl = panel.url else { return }

        isExporting = true
        errorMessage = nil
        defer { isExporting = false }

        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.exportDiagnosticBundleJson(hostId: hostId)
            }
            guard let data = raw.data(using: .utf8) else { return }
            try await OrbitSettingsSecureExport.writePrivateFile(data: data, to: destUrl)
            store.showToast(
                OrbitL10n.fmt("Exported diagnostics to %@", destUrl.lastPathComponent),
                style: .success,
                actionLabel: OrbitL10n.tr("Reveal"),
                actionKind: .revealInFinder(destUrl.path)
            )
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
