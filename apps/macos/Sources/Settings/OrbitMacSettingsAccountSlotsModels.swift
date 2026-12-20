import AppKit
import Foundation
import SwiftUI

// MARK: - Shared Account Slots & Hermes Bridge Wire DTOs

struct OrbitWireProviderLoginMethodOption: Decodable, Equatable, Sendable {
    let id: String
    let label: String
    let isolation_kind: String
    let accepts_code_input: Bool?
    let requires_plugin: String?
    let is_custom: Bool?
}

struct OrbitWireProviderMultiAccountCapability: Decodable, Equatable, Sendable {
    let provider: String
    let supported: Bool
    let max_slots: Int
    let isolation_kind: String
    let supported_isolation_kinds: [String]?
    let reason: String?
    let alternatives: [String]?
    let login_methods: [OrbitWireProviderLoginMethodOption]?
}

struct OrbitWireProviderAccountSlot: Decodable, Equatable, Identifiable, Sendable {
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

    /// Best-available monotonic change timestamp (ms since Unix epoch) using cached static
    /// `ISO8601DateFormatter`s so out-of-band login polling allocates zero ICU formatters.
    var freshnessTimestampMs: Int64 {
        let candidates: [Int64?] = [
            updated_at_ms,
            last_verified_at_ms,
            token_expires_at_ms,
            OrbitSettingsFormatters.parseIso8601Date(updated_at).map { Int64($0.timeIntervalSince1970 * 1000.0) },
            OrbitSettingsFormatters.parseIso8601Date(last_used_at).map { Int64($0.timeIntervalSince1970 * 1000.0) },
            OrbitSettingsFormatters.parseIso8601Date(created_at).map { Int64($0.timeIntervalSince1970 * 1000.0) },
        ]
        return candidates.compactMap { $0 }.max() ?? 0
    }

    var identityFingerprint: String {
        "\(principal_hash ?? "")::\(account_email ?? "")"
    }

    var toDomainSlotRecord: OrbitAccountSlotRecord {
        let state = OrbitAccountSlotAuthState(rawValue: auth_state ?? "unknown") ?? .unknown
        let cooldownMs = OrbitSettingsFormatters.parseIso8601Date(cooldown_until).map {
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
        let createdMs = OrbitSettingsFormatters.parseIso8601Date(created_at).map {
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

struct OrbitWireAccountFailoverPolicy: Codable, Equatable, Sendable {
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

struct OrbitWireAccountSlotsSnapshotView: Decodable, Equatable, Sendable {
    let slots: [OrbitWireProviderAccountSlot]
    let capabilities: [OrbitWireProviderMultiAccountCapability]
    let policy: OrbitWireAccountFailoverPolicy

    enum CodingKeys: String, CodingKey {
        case slots, capabilities, policy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slots = try c.decodeIfPresent([OrbitWireProviderAccountSlot].self, forKey: .slots) ?? []
        capabilities = try c.decodeIfPresent([OrbitWireProviderMultiAccountCapability].self, forKey: .capabilities) ?? []
        policy = try c.decodeIfPresent(OrbitWireAccountFailoverPolicy.self, forKey: .policy) ?? OrbitWireAccountFailoverPolicy()
    }
}

struct OrbitWireAccountLoginSession: Decodable, Equatable, Sendable {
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

struct OrbitWireHermesBridgeBundle: Decodable, Equatable, Sendable {
    let host_id: String
    let host_name: String
    let mcp_http_url: String
    let mcp_yaml_snippet: String
    let acp_toolset_yaml_snippet: String
    let soul_md_template: String
    let skill_md_template: String
}

struct OrbitHermesBridgeExportSheet: View {
    let bundle: OrbitWireHermesBridgeBundle
    let onDismiss: () -> Void

    private enum SnippetTab: String, CaseIterable, Identifiable {
        case mcpYaml = "MCP YAML"
        case acpToolset = "Bridge Toolset"
        case soulMd = "SOUL.md"
        case skillMd = "SKILL.md"
        var id: String { rawValue }
    }

    private let l10n = OrbitLocalizationState.shared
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
        let _ = l10n.revision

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
                    OrbitSettingsPasteboard.copy(activeSnippet)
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
