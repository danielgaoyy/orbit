import AppKit
import Foundation
import SwiftUI

// MARK: - Shared Private Helpers (Extensions, MCP, IM Channels, Context, Skills, Hooks & Automations)

private enum ExtensionsContextHelper {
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

    @MainActor
    static func workspaceOptions(for hostId: String, store: OrbitMacAppStore) -> [String] {
        var result: [String] = []
        let active = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !active.isEmpty && active != "~" {
            result.append(active)
        }
        if let detail = store.fleet.detail(forHostId: hostId) {
            for project in detail.discoveredProjects where !project.path.isEmpty && !result.contains(project.path) {
                result.append(project.path)
            }
            for agent in detail.agents where !agent.cwd.isEmpty && agent.cwd != "~" && !result.contains(agent.cwd) {
                result.append(agent.cwd)
            }
        }
        return result
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    static func parseKeyValueLines(_ raw: String, separator: Character) -> [String: String] {
        var out: [String: String] = [:]
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            guard let idx = trimmed.firstIndex(of: separator) else { continue }
            let key = String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(trimmed[trimmed.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            out[key] = val
        }
        return out
    }

    static func formatKeyValueLines(_ map: [String: String], separator: String) -> String {
        map.keys.sorted().map { "\($0)\(separator)\(map[$0] ?? "")" }.joined(separator: "\n")
    }

    static func slugify(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var chars: [Character] = []
        var lastDash = false
        for ch in lower {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                chars.append(ch)
                lastDash = false
            } else if !lastDash && !chars.isEmpty {
                chars.append("-")
                lastDash = true
            }
        }
        return String(chars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func estimateTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, (text.utf8.count + 3) / 4)
    }

    static func chooseLocalPath(canChooseDirectories: Bool, canChooseFiles: Bool) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = canChooseDirectories
        panel.canChooseFiles = canChooseFiles
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    static func formatRelativeMs(_ ms: UInt64) -> String {
        guard ms > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

private enum ExtBadgeTone {
    case neutral
    case success
    case warning
    case danger
    case info
}

private struct ExtStatusBadge: View {
    let text: String
    var tone: ExtBadgeTone = .neutral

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

private struct ExtErrorBanner: View {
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
                Button { onDismiss() } label: {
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

private struct ExtEmptyHostPlaceholder: View {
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

// MARK: - Wire DTOs (Verified Against orbit-protocol & orbit-client-core)

private enum WireMcpTransportPayload: Encodable {
    case stdio(command: String, args: [String])
    case streamableHttp(url: String, headerKeys: [String])

    enum CodingKeys: String, CodingKey {
        case kind
        case command
        case args
        case url
        case header_keys
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .stdio(command, args):
            try c.encode("stdio", forKey: .kind)
            try c.encode(command, forKey: .command)
            try c.encode(args, forKey: .args)
        case let .streamableHttp(url, headerKeys):
            try c.encode("streamable_http", forKey: .kind)
            try c.encode(url, forKey: .url)
            try c.encode(headerKeys, forKey: .header_keys)
        }
    }
}

private struct WireUpsertExternalMcpServerRequest: Encodable {
    let host_id: String
    let scope: String
    let cwd: String?
    let name: String
    let transport: WireMcpTransportPayload
    let env: [String: String]
    let headers: [String: String]
    let keep_existing_secrets: Bool
    let enabled: Bool
    let create_only: Bool
}

private struct WireMcpProbeTool: Decodable, Equatable, Identifiable, Sendable {
    var id: String { name }
    let name: String
    let description: String?
}

private struct WireMcpProbeResult: Decodable, Equatable, Sendable {
    let ok: Bool
    let server_name: String?
    let server_version: String?
    let protocol_version: String?
    let tools: [WireMcpProbeTool]?
    let latency_ms: UInt64?
    let error: String?
}

private enum WireJsonValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([WireJsonValue])
    case object([String: WireJsonValue])

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
            return
        }
        do {
            self = .bool(try single.decode(Bool.self))
            return
        } catch is DecodingError {}
        do {
            self = .int(try single.decode(Int64.self))
            return
        } catch is DecodingError {}
        do {
            self = .double(try single.decode(Double.self))
            return
        } catch is DecodingError {}
        do {
            self = .string(try single.decode(String.self))
            return
        } catch is DecodingError {}
        do {
            self = .array(try single.decode([WireJsonValue].self))
            return
        } catch is DecodingError {}
        do {
            self = .object(try single.decode([String: WireJsonValue].self))
            return
        } catch is DecodingError {}
        throw DecodingError.dataCorruptedError(
            in: single,
            debugDescription: "Unsupported JSON value in plugin UI payload"
        )
    }

    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .null:
            try single.encodeNil()
        case let .bool(value):
            try single.encode(value)
        case let .int(value):
            try single.encode(value)
        case let .double(value):
            try single.encode(value)
        case let .string(value):
            try single.encode(value)
        case let .array(values):
            try single.encode(values)
        case let .object(dict):
            try single.encode(dict)
        }
    }
}

private indirect enum WirePluginUiNode: Decodable, Equatable, Sendable {
    case stack(direction: String, gap: Int, children: [WirePluginUiNode])
    case card(title: String, subtitle: String?, children: [WirePluginUiNode])
    case keyValue(label: String, value: String, tone: String)
    case badge(text: String, tone: String)
    case table(columns: [String], rows: [[String]])
    case markdown(content: String)
    case button(label: String, actionId: String, variant: String, payload: WireJsonValue?)
    case formInput(fieldId: String, label: String, placeholder: String?, value: String?)
    case unknown(type: String)

    enum CodingKeys: String, CodingKey {
        case type, direction, gap, children, title, subtitle, label, value, tone
        case text, columns, rows, content, action_id, variant, payload, field_id, placeholder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "stack":
            self = .stack(
                direction: try c.decodeIfPresent(String.self, forKey: .direction) ?? "vertical",
                gap: try c.decodeIfPresent(Int.self, forKey: .gap) ?? 8,
                children: try c.decodeIfPresent([WirePluginUiNode].self, forKey: .children) ?? []
            )
        case "card":
            self = .card(
                title: try c.decodeIfPresent(String.self, forKey: .title) ?? "",
                subtitle: try c.decodeIfPresent(String.self, forKey: .subtitle),
                children: try c.decodeIfPresent([WirePluginUiNode].self, forKey: .children) ?? []
            )
        case "key_value":
            self = .keyValue(
                label: try c.decodeIfPresent(String.self, forKey: .label) ?? "",
                value: try c.decodeIfPresent(String.self, forKey: .value) ?? "",
                tone: try c.decodeIfPresent(String.self, forKey: .tone) ?? "neutral"
            )
        case "badge":
            self = .badge(
                text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
                tone: try c.decodeIfPresent(String.self, forKey: .tone) ?? "neutral"
            )
        case "table":
            self = .table(
                columns: try c.decodeIfPresent([String].self, forKey: .columns) ?? [],
                rows: try c.decodeIfPresent([[String]].self, forKey: .rows) ?? []
            )
        case "markdown":
            self = .markdown(content: try c.decodeIfPresent(String.self, forKey: .content) ?? "")
        case "button":
            self = .button(
                label: try c.decodeIfPresent(String.self, forKey: .label) ?? "Action",
                actionId: try c.decodeIfPresent(String.self, forKey: .action_id) ?? "",
                variant: try c.decodeIfPresent(String.self, forKey: .variant) ?? "secondary",
                payload: try c.decodeIfPresent(WireJsonValue.self, forKey: .payload)
            )
        case "form_input":
            self = .formInput(
                fieldId: try c.decodeIfPresent(String.self, forKey: .field_id) ?? "",
                label: try c.decodeIfPresent(String.self, forKey: .label) ?? "",
                placeholder: try c.decodeIfPresent(String.self, forKey: .placeholder),
                value: try c.decodeIfPresent(String.self, forKey: .value)
            )
        default:
            self = .unknown(type: type)
        }
    }

    func collectInitialFormValues(into out: inout [String: String], depth: Int = 0) {
        guard depth <= 8 else { return }
        switch self {
        case let .formInput(fieldId, _, _, value):
            if !fieldId.isEmpty {
                out[fieldId] = value ?? ""
            }
        case let .stack(_, _, children), let .card(_, _, children):
            for child in children {
                child.collectInitialFormValues(into: &out, depth: depth + 1)
            }
        default:
            break
        }
    }
}

private struct WirePluginUiSpec: Decodable, Equatable, Sendable {
    let root: WirePluginUiNode
}

private struct WireImChannelRecord: Decodable, Equatable, Identifiable, Sendable {
    var id: String { channel_id }
    let channel_id: String
    let name: String
    let platform: String
    let enabled: Bool
    let transport_mode: String?
    let status: String
    let status_message: String?
    let webhook_path: String
    let app_id: String?
    let has_primary_secret: Bool
    let has_signing_secret: Bool
    let has_app_token: Bool?
    let masked_primary_secret: String?
    let masked_signing_secret: String?
    let masked_app_token: String?
    let public_key: String?
    let allowed_chat_ids: [String]?
    let allowed_user_ids: [String]?
    let default_workspace_cwd: String
    let default_provider: String
    let default_mode: String
    let forward_approvals: Bool?
    let routing_mode: String?
    let router_mirror_policy: String?
    let message_count: UInt64?
}

private struct WireImThreadBinding: Decodable, Equatable, Sendable {
    let channel_id: String
    let external_chat_id: String
    let external_thread_id: String
    let agent_id: String
}

private struct WireImChannelsSnapshot: Decodable, Equatable, Sendable {
    let channels: [WireImChannelRecord]
    let bindings: [WireImThreadBinding]
    let base_webhook_url: String

    enum CodingKeys: String, CodingKey {
        case channels, bindings, base_webhook_url
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channels = try c.decodeIfPresent([WireImChannelRecord].self, forKey: .channels) ?? []
        bindings = try c.decodeIfPresent([WireImThreadBinding].self, forKey: .bindings) ?? []
        base_webhook_url = try c.decodeIfPresent(String.self, forKey: .base_webhook_url) ?? ""
    }
}

private struct WireUpsertImChannelRequest: Encodable {
    let channel_id: String?
    let name: String
    let platform: String
    let enabled: Bool
    let transport_mode: String
    let app_id: String?
    let primary_secret: String?
    let signing_secret: String?
    let app_token: String?
    let public_key: String?
    let keep_existing_secrets: Bool
    let allowed_chat_ids: [String]
    let allowed_user_ids: [String]
    let default_workspace_cwd: String
    let default_provider: String
    let default_mode: String
    let forward_approvals: Bool
    let routing_mode: String
    let router_mirror_policy: String
}

private struct WireImChannelTestResult: Decodable, Equatable, Sendable {
    let ok: Bool
    let detail: String
}

private struct WireInstructionFileEntry: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let path: String
    let relative_path: String
    let filename: String
    let scope: String
    let provider_hint: String?
    let precedence_order: UInt32
    let exists: Bool
    let size_bytes: UInt64?
    let approx_tokens: UInt32?
    let etag: String?
    let preview: String?
    let imports: [String]?
}

private struct WireInstructionFilesSnapshot: Decodable, Equatable, Sendable {
    let host_id: String
    let cwd: String
    let files: [WireInstructionFileEntry]
    let total_tokens: UInt32
    let merged_preview: String
}

private struct WireInstructionFileContent: Decodable, Equatable, Sendable {
    let host_id: String
    let cwd: String
    let path: String
    let content: String
    let etag: String?
    let exists: Bool
}

private struct WireInstructionFileSaved: Decodable, Equatable, Sendable {
    let etag: String
    let size_bytes: UInt64
    let approx_tokens: UInt32
}

private struct WirePathScopedRule: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let scope: String
    let path: String
    let relative_path: String
    let trigger_mode: String
    let globs: [String]?
    let enabled: Bool?
    let body: String?
    let approx_tokens: UInt32?
    let etag: String?
}

private struct WirePathRulesSnapshot: Decodable, Equatable, Sendable {
    let host_id: String
    let cwd: String
    let rules: [WirePathScopedRule]
    let total_always_tokens: UInt32
    let token_budget_warning: Bool
}

private struct WireUpsertPathRuleRequest: Encodable {
    let host_id: String
    let cwd: String
    let scope: String
    let name: String
    let description: String
    let trigger_mode: String
    let globs: [String]
    let enabled: Bool
    let body: String
    let expected_etag: String?
}

private struct WireProjectMemoryItemJson: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let workspace_root: String
    let title: String
    let content: String
    let category: String
    let status: String
    let confidence: Float?
    let file_paths: [String]?
    let tags: [String]?
}

private struct WireProjectMemoryRecallHit: Decodable, Equatable, Identifiable, Sendable {
    var id: String { item.id }
    let item: WireProjectMemoryItemJson
    let score: Double
}

private struct WireUpsertProjectMemoryRequest: Encodable {
    let host_id: String
    let cwd: String
    let id: String?
    let title: String
    let content: String
    let category: String
    let status: String?
    let file_paths: [String]
    let tags: [String]
}

private struct WireManagedSkillContent: Decodable, Equatable, Sendable {
    let skill_id: String
    let content: String
    let etag: String
}

private struct WireUpsertManagedSkillRequest: Encodable {
    let host_id: String
    let scope: String
    let cwd: String?
    let slug: String
    let name: String
    let description: String
    let content: String
    let enabled: Bool
    let expected_etag: String?
    let create_only: Bool
}

private struct WireImportManagedSkillRequest: Encodable {
    let host_id: String
    let scope: String
    let cwd: String?
    let source_markdown_or_path: String
    let slug_override: String?
    let expected_etag: String?
    let create_only: Bool
}

private enum WireHookAction: Codable, Equatable, Sendable {
    case command(command: String, args: [String], env: [String: String])
    case httpWebhook(url: String, headers: [String: String])

    enum CodingKeys: String, CodingKey {
        case type, command, args, env, url, headers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        if type == "http_webhook" {
            self = .httpWebhook(
                url: try c.decodeIfPresent(String.self, forKey: .url) ?? "",
                headers: try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
            )
        } else {
            self = .command(
                command: try c.decodeIfPresent(String.self, forKey: .command) ?? "",
                args: try c.decodeIfPresent([String].self, forKey: .args) ?? [],
                env: try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .command(command, args, env):
            try c.encode("command", forKey: .type)
            try c.encode(command, forKey: .command)
            try c.encode(args, forKey: .args)
            try c.encode(env, forKey: .env)
        case let .httpWebhook(url, headers):
            try c.encode("http_webhook", forKey: .type)
            try c.encode(url, forKey: .url)
            try c.encode(headers, forKey: .headers)
        }
    }
}

private struct WireLifecycleHookRule: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var scope: String
    var event: String
    var matcher: String?
    var action: WireHookAction
    var timeout_ms: UInt64
    var enabled: Bool
    var trusted: Bool
    var description: String?
}

private struct WireHookExecutionRecord: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let hook_id: String
    let hook_name: String
    let event: String
    let matched_target: String?
    let decision: String
    let reason: String?
    let exit_code: Int32?
    let duration_ms: UInt64
    let stdout_preview: String?
    let stderr_preview: String?
    let executed_at_ms: UInt64
}

private struct WireLifecycleHooksSnapshot: Decodable, Equatable, Sendable {
    let hooks: [WireLifecycleHookRule]
    let recent_executions: [WireHookExecutionRecord]
    let project_hooks_trusted: Bool

    enum CodingKeys: String, CodingKey {
        case hooks, recent_executions, project_hooks_trusted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hooks = try c.decodeIfPresent([WireLifecycleHookRule].self, forKey: .hooks) ?? []
        recent_executions = try c.decodeIfPresent([WireHookExecutionRecord].self, forKey: .recent_executions) ?? []
        project_hooks_trusted = try c.decodeIfPresent(Bool.self, forKey: .project_hooks_trusted) ?? false
    }
}

private struct WireEventTriggerSummary: Decodable, Equatable, Identifiable, Sendable {
    var id: String { trigger_id }
    let trigger_id: String
    let name: String
    let source: String
    let enabled: Bool
    let trigger_count: UInt64?
}

private struct WireEventTriggersSnapshot: Decodable, Equatable, Sendable {
    let triggers: [WireEventTriggerSummary]
}

// MARK: - 7. OrbitMacSettingsPluginsMcpChannelsView (MCP Servers | WASM Plugins | IM Channels)

public struct OrbitMacSettingsPluginsMcpChannelsView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    private enum SubTab: String, CaseIterable, Identifiable {
        case mcpServers
        case wasmPlugins
        case imChannels

        var id: String { rawValue }
        var title: String {
            switch self {
            case .mcpServers: return OrbitL10n.tr("MCP Servers")
            case .wasmPlugins: return OrbitL10n.tr("WASM Plugins")
            case .imChannels: return OrbitL10n.tr("IM Channels")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette

    @State private var activeTab: SubTab = .mcpServers
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var lastResolvedHostId: String?

    // MCP State
    @State private var mcpProjectScopeEnabled: Bool = false
    @State private var mcpProjectCwd: String = ""
    @State private var mcpServers: [FfiExternalMcpServerRecord] = []
    @State private var probingServerId: String?
    @State private var liveProbeByServerId: [String: WireMcpProbeResult] = [:]
    @State private var expandedToolsServerId: String?
    @State private var isMcpEditorOpen: Bool = false
    @State private var editingMcpServer: FfiExternalMcpServerRecord?
    @State private var deleteMcpServerTarget: FfiExternalMcpServerRecord?

    // Plugins State
    @State private var plugins: [FfiInstalledPlugin] = []
    @State private var isInstallPluginSheetOpen: Bool = false
    @State private var inspectingPlugin: FfiInstalledPlugin?
    @State private var uninstallPluginTarget: FfiInstalledPlugin?

    // IM Channels State
    @State private var imSnapshot: WireImChannelsSnapshot?
    @State private var isImEditorOpen: Bool = false
    @State private var editingImChannel: WireImChannelRecord?
    @State private var testingImChannel: WireImChannelRecord?
    @State private var deleteImChannelTarget: WireImChannelRecord?

    public init(store: OrbitMacAppStore, hostId: String?) {
        self.store = store
        self.hostId = hostId
    }

    private var resolvedHostId: String? {
        ExtensionsContextHelper.resolveHostId(explicit: hostId, store: store)
    }

    private var effectiveMcpCwd: String? {
        guard mcpProjectScopeEnabled else { return nil }
        let trimmed = mcpProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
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
                        .frame(maxWidth: 420)
                        Spacer()
                        if isLoading {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.bar)

                    OrbitMacHairline()

                    if let errorMessage {
                        ExtErrorBanner(
                            message: errorMessage,
                            onRetry: { Task { @MainActor in await loadActiveTab(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }

                    Form {
                        switch activeTab {
                        case .mcpServers:
                            mcpServersSections(hostId: hid)
                        case .wasmPlugins:
                            wasmPluginsSections(hostId: hid)
                        case .imChannels:
                            imChannelsSections(hostId: hid)
                        }
                    }
                    .formStyle(.grouped)
                }
                .task(id: "\(hid)::\(activeTab.rawValue)::\(mcpProjectScopeEnabled)::\(mcpProjectCwd)") {
                    let workspaces = ExtensionsContextHelper.workspaceOptions(for: hid, store: store)
                    let hostChanged = lastResolvedHostId != hid
                    if hostChanged {
                        lastResolvedHostId = hid
                        mcpServers = []
                        liveProbeByServerId = [:]
                        expandedToolsServerId = nil
                        plugins = []
                        imSnapshot = nil
                        if mcpProjectCwd.isEmpty || !workspaces.contains(mcpProjectCwd) {
                            mcpProjectCwd = workspaces.first ?? ""
                        }
                    } else if mcpProjectCwd.isEmpty {
                        mcpProjectCwd = workspaces.first ?? ""
                    }
                    await loadActiveTab(hostId: hid)
                }
                .task(id: "\(hid)::\(activeTab == .imChannels)::\(hasConnectingImChannel)") {
                    guard activeTab == .imChannels, hasConnectingImChannel else { return }
                    while !Task.isCancelled && hasConnectingImChannel {
                        do {
                            try await Task.sleep(nanoseconds: 3_000_000_000)
                        } catch {
                            return
                        }
                        await loadImChannels(hostId: hid)
                    }
                }
            } else {
                ExtEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to configure MCP servers, WASM plugins, and IM channels.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $isMcpEditorOpen) {
            if let hid = resolvedHostId {
                McpServerEditorSheet(
                    hostId: hid,
                    existing: editingMcpServer,
                    defaultProjectCwd: effectiveMcpCwd ?? mcpProjectCwd
                ) { req in
                    Task { @MainActor in
                        await saveMcpServer(hostId: hid, req: req)
                        isMcpEditorOpen = false
                    }
                } onCancel: {
                    isMcpEditorOpen = false
                }
            }
        }
        .sheet(isPresented: $isInstallPluginSheetOpen) {
            if let hid = resolvedHostId {
                InstallPluginSheet(
                    isLocalHost: store.fleet.hosts.first(where: { $0.hostId == hid })?.isLocal ?? false
                ) { sourcePath, enable in
                    Task { @MainActor in
                        await installPlugin(hostId: hid, sourcePath: sourcePath, enable: enable)
                        isInstallPluginSheetOpen = false
                    }
                } onCancel: {
                    isInstallPluginSheetOpen = false
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { inspectingPlugin != nil },
            set: { if !$0 { inspectingPlugin = nil } }
        )) {
            if let plugin = inspectingPlugin, let hid = resolvedHostId {
                WasmPluginInspectorSheet(
                    store: store,
                    hostId: hid,
                    plugin: plugin,
                    cwd: ExtensionsContextHelper.workspaceOptions(for: hid, store: store).first
                ) {
                    inspectingPlugin = nil
                }
            }
        }
        .sheet(isPresented: $isImEditorOpen) {
            if let hid = resolvedHostId {
                ImChannelEditorSheet(
                    existing: editingImChannel,
                    workspaceOptions: ExtensionsContextHelper.workspaceOptions(for: hid, store: store)
                ) { req in
                    Task { @MainActor in
                        await saveImChannel(hostId: hid, req: req)
                        isImEditorOpen = false
                    }
                } onCancel: {
                    isImEditorOpen = false
                }
            }
        }
        .sheet(item: $testingImChannel) { channel in
            if let hid = resolvedHostId {
                ImChannelTestMessageSheet(store: store, hostId: hid, channel: channel) {
                    testingImChannel = nil
                }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete MCP Server?"),
            isPresented: Binding(
                get: { deleteMcpServerTarget != nil },
                set: { if !$0 { deleteMcpServerTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = deleteMcpServerTarget, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteMcpServer(hostId: hid, server: target) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteMcpServerTarget = nil }
        }
        .confirmationDialog(
            OrbitL10n.tr("Uninstall WASM Plugin?"),
            isPresented: Binding(
                get: { uninstallPluginTarget != nil },
                set: { if !$0 { uninstallPluginTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = uninstallPluginTarget, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Uninstall"), role: .destructive) {
                    Task { @MainActor in await uninstallPlugin(hostId: hid, pluginId: target.manifest.id) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { uninstallPluginTarget = nil }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete IM Channel?"),
            isPresented: Binding(
                get: { deleteImChannelTarget != nil },
                set: { if !$0 { deleteImChannelTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = deleteImChannelTarget, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteImChannel(hostId: hid, channelId: target.channel_id) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteImChannelTarget = nil }
        }
    }

    private var hasConnectingImChannel: Bool {
        (imSnapshot?.channels ?? []).contains {
            $0.enabled && ($0.status == "connecting" || $0.status == "reconnecting")
        }
    }

    // MARK: Tab 1 — MCP Servers

    @ViewBuilder
    private func mcpServersSections(hostId: String) -> some View {
        let workspaces = ExtensionsContextHelper.workspaceOptions(for: hostId, store: store)

        Section {
            HStack(spacing: 10) {
                Picker(OrbitL10n.tr("Scope"), selection: $mcpProjectScopeEnabled) {
                    Text(OrbitL10n.tr("Global (~/.orbit)")).tag(false)
                    Text(OrbitL10n.tr("Project (.mcp.json)")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 300)

                Spacer()

                Button {
                    editingMcpServer = nil
                    isMcpEditorOpen = true
                } label: {
                    Label(OrbitL10n.tr("Add Server"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if mcpProjectScopeEnabled {
                HStack(spacing: 8) {
                    if !workspaces.isEmpty {
                        Picker(OrbitL10n.tr("Workspace"), selection: $mcpProjectCwd) {
                            ForEach(workspaces, id: \.self) { path in
                                Text(OrbitPathLogic.compactPath(path)).tag(path)
                            }
                        }
                    } else {
                        TextField(OrbitL10n.tr("/path/to/project"), text: $mcpProjectCwd)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
        } header: {
            Text(OrbitL10n.tr("External MCP Server Scope"))
        }

        Section {
            if mcpServers.isEmpty {
                Text(OrbitL10n.tr("No external MCP servers configured for this scope."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(mcpServers, id: \.id) { server in
                    mcpServerRow(hostId: hostId, server: server)
                }
            }
        } header: {
            Text(OrbitL10n.fmt("Configured MCP Servers (%d)", mcpServers.count))
        }
    }

    private func mcpServerRow(hostId: String, server: FfiExternalMcpServerRecord) -> some View {
        let liveProbe = liveProbeByServerId[server.id]
        let probeOk = liveProbe?.ok ?? server.lastProbe?.ok
        let probeLatency = liveProbe?.latency_ms ?? server.lastProbe?.latencyMs
        let probeError = liveProbe?.error ?? server.lastProbe?.error
        let tools: [(name: String, desc: String)] = {
            if let liveTools = liveProbe?.tools {
                return liveTools.map { ($0.name, $0.description ?? "") }
            }
            return (server.lastProbe?.tools ?? []).map { ($0.name, $0.description) }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { server.enabled },
                    set: { enabled in
                        Task { @MainActor in await toggleMcpServer(hostId: hostId, server: server, enabled: enabled) }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(server.name)
                            .font(.system(size: 13, weight: .semibold))
                        ExtStatusBadge(text: mcpScopeLabel(server.scope))
                        ExtStatusBadge(
                            text: mcpTransportKindBadge(server.transport),
                            tone: .info
                        )
                        if let probeOk {
                            ExtStatusBadge(
                                text: probeOk
                                    ? OrbitL10n.fmt("OK · %d tools · %llums", tools.count, probeLatency ?? 0)
                                    : OrbitL10n.tr("Probe Failed"),
                                tone: probeOk ? .success : .danger
                            )
                        }
                    }
                    Text(mcpTransportDetail(server.transport))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let probeError, !probeError.isEmpty {
                        Text(probeError)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.danger)
                            .lineLimit(2)
                    }
                }

                Spacer()

                Button {
                    Task { @MainActor in await probeMcpServer(hostId: hostId, server: server) }
                } label: {
                    if probingServerId == server.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(OrbitL10n.tr("Probe"))
                    }
                }
                .controlSize(.small)
                .disabled(probingServerId == server.id)

                if !tools.isEmpty {
                    Button {
                        expandedToolsServerId = expandedToolsServerId == server.id ? nil : server.id
                    } label: {
                        Text(expandedToolsServerId == server.id ? OrbitL10n.tr("Hide Tools") : OrbitL10n.fmt("Tools (%d)", tools.count))
                    }
                    .controlSize(.small)
                }

                if server.editable {
                    Button(OrbitL10n.tr("Edit")) {
                        editingMcpServer = server
                        isMcpEditorOpen = true
                    }
                    .controlSize(.small)

                    Button(role: .destructive) {
                        deleteMcpServerTarget = server
                    } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                }
            }

            if expandedToolsServerId == server.id && !tools.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(tools, id: \.name) { tool in
                        HStack(alignment: .top, spacing: 8) {
                            Text(tool.name)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                            if !tool.desc.isEmpty {
                                Text(tool.desc)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: Tab 2 — WASM Plugins

    @ViewBuilder
    private func wasmPluginsSections(hostId: String) -> some View {
        Section {
            HStack {
                Text(OrbitL10n.tr("Sandboxed WebAssembly plugins providing custom MCP tools, lifecycle hooks, and live UI slots."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    isInstallPluginSheetOpen = true
                } label: {
                    Label(OrbitL10n.tr("Install Plugin…"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        } header: {
            Text(OrbitL10n.tr("WASM Extension Runtime"))
        }

        Section {
            let list = plugins
            if list.isEmpty {
                Text(OrbitL10n.tr("No WASM plugins installed on this host."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(list, id: \.manifest.id) { plugin in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Toggle("", isOn: Binding(
                                get: { plugin.enabled },
                                set: { enabled in
                                    Task { @MainActor in await togglePlugin(hostId: hostId, pluginId: plugin.manifest.id, enabled: enabled) }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(plugin.manifest.name)
                                        .font(.system(size: 13, weight: .semibold))
                                    ExtStatusBadge(text: "v\(plugin.manifest.version)")
                                    if !plugin.manifest.mcpOps.isEmpty {
                                        ExtStatusBadge(
                                            text: OrbitL10n.fmt("%d ops", plugin.manifest.mcpOps.count),
                                            tone: .info
                                        )
                                    }
                                    ForEach(plugin.manifest.uiSlots, id: \.title) { decl in
                                        ExtStatusBadge(text: "\(pluginSlotLabel(decl.slot)): \(decl.title)", tone: .success)
                                    }
                                }
                                if !plugin.manifest.description.isEmpty {
                                    Text(plugin.manifest.description)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                HStack(spacing: 6) {
                                    let caps = plugin.manifest.capabilities
                                    if caps.fsReadGlobs.isEmpty && caps.httpDomains.isEmpty && caps.hookEvents.isEmpty {
                                        Text(OrbitL10n.tr("Pure sandbox (no FS or network grants)"))
                                            .font(.system(size: 10))
                                            .foregroundStyle(palette.fgMuted)
                                    } else {
                                        if !caps.fsReadGlobs.isEmpty {
                                            Text("FS: \(caps.fsReadGlobs.joined(separator: ", "))")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(palette.warning)
                                        }
                                        if !caps.httpDomains.isEmpty {
                                            Text("HTTP: \(caps.httpDomains.joined(separator: ", "))")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(palette.accentSky)
                                        }
                                    }
                                }
                            }
                            Spacer()
                            Button(OrbitL10n.tr("Inspect & Run…")) {
                                inspectingPlugin = plugin
                            }
                            .controlSize(.small)

                            Button(role: .destructive) {
                                uninstallPluginTarget = plugin
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Installed Plugins"))
        }
    }

    // MARK: Tab 3 — IM Channels (Lark / Telegram / Slack / Discord)

    @ViewBuilder
    private func imChannelsSections(hostId: String) -> some View {
        let channels = imSnapshot?.channels ?? []
        let bindings = imSnapshot?.bindings ?? []
        let baseWebhook = imSnapshot?.base_webhook_url ?? ""

        Section {
            HStack {
                Text(OrbitL10n.tr("Connect Lark/Feishu, Telegram, Slack, or Discord bots to chat with agents and approve tool requests remotely."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    editingImChannel = nil
                    isImEditorOpen = true
                } label: {
                    Label(OrbitL10n.tr("Add Channel"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        } header: {
            Text(OrbitL10n.tr("Bidirectional IM Channels"))
        }

        Section {
            if channels.isEmpty {
                Text(OrbitL10n.tr("No IM channels configured on this host yet."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(channels) { ch in
                    let boundCount = bindings.filter { $0.channel_id == ch.channel_id }.count
                    let transport = ch.transport_mode ?? "long_connection"
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(imStatusDotColor(status: ch.status, enabled: ch.enabled))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(ch.name)
                                        .font(.system(size: 13, weight: .semibold))
                                    ExtStatusBadge(text: imPlatformLabel(ch.platform), tone: .info)
                                    ExtStatusBadge(
                                        text: ch.enabled ? imStatusLabel(ch.status) : OrbitL10n.tr("Disabled"),
                                        tone: imStatusTone(status: ch.status, enabled: ch.enabled)
                                    )
                                    ExtStatusBadge(text: transport == "webhook" ? "Webhook" : "Long-Conn")
                                    if ch.routing_mode == "personal_router" {
                                        ExtStatusBadge(text: OrbitL10n.tr("Personal Router"), tone: .info)
                                    }
                                    if ch.forward_approvals ?? true {
                                        ExtStatusBadge(text: OrbitL10n.tr("Approvals"), tone: .success)
                                    }
                                }
                                HStack(spacing: 8) {
                                    Text("\(ch.message_count ?? 0) msgs · \(boundCount) threads · \(OrbitPathLogic.compactPath(ch.default_workspace_cwd))")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                if let msg = ch.status_message, !msg.isEmpty {
                                    Text(msg)
                                        .font(.system(size: 11))
                                        .foregroundStyle(ch.status == "error" ? palette.danger : palette.fgSecondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer()
                            if transport == "webhook" && !baseWebhook.isEmpty {
                                Button(OrbitL10n.tr("Copy Webhook")) {
                                    ExtensionsContextHelper.copyToPasteboard("\(baseWebhook)\(ch.webhook_path)")
                                    store.showToast(OrbitL10n.tr("Copied webhook URL"), style: .success)
                                }
                                .controlSize(.small)
                            }
                            Button(OrbitL10n.tr("Test")) {
                                testingImChannel = ch
                            }
                            .controlSize(.small)
                            Button(OrbitL10n.tr("Edit")) {
                                editingImChannel = ch
                                isImEditorOpen = true
                            }
                            .controlSize(.small)
                            Button(role: .destructive) {
                                deleteImChannelTarget = ch
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        } header: {
            Text(OrbitL10n.fmt("Configured Channels (%d)", channels.count))
        }
    }

    // MARK: Formatting & RPCs

    private func mcpScopeLabel(_ scope: FfiMcpServerScope) -> String {
        switch scope {
        case .orbitUser: return "Orbit User"
        case .projectDotMcp: return ".mcp.json"
        case .claudeUser: return "Claude"
        case .codexUser: return "Codex"
        case .antigravityUser: return "Antigravity"
        }
    }

    private func mcpTransportKindBadge(_ transport: FfiMcpTransportKind) -> String {
        switch transport {
        case .stdio: return "stdio"
        case .streamableHttp: return "HTTP"
        }
    }

    private func mcpTransportDetail(_ transport: FfiMcpTransportKind) -> String {
        switch transport {
        case let .stdio(command, args):
            return ([command] + args).joined(separator: " ")
        case let .streamableHttp(url, _):
            return url
        }
    }

    private func pluginSlotLabel(_ slot: FfiOrbitPluginUiSlot) -> String {
        switch slot {
        case .sidePanelTab: return "Side Tab"
        case .stageCard: return "Stage Card"
        case .settingsPanel: return "Settings"
        }
    }

    private func imPlatformLabel(_ raw: String) -> String {
        switch raw {
        case "lark": return "Lark / Feishu"
        case "telegram": return "Telegram"
        case "slack": return "Slack"
        case "discord": return "Discord"
        default: return raw
        }
    }

    private func imStatusLabel(_ raw: String) -> String {
        switch raw {
        case "connected": return OrbitL10n.tr("Connected")
        case "connecting": return OrbitL10n.tr("Connecting")
        case "reconnecting": return OrbitL10n.tr("Reconnecting")
        case "error": return OrbitL10n.tr("Error")
        default: return OrbitL10n.tr("Disconnected")
        }
    }

    private func imStatusTone(status: String, enabled: Bool) -> ExtBadgeTone {
        guard enabled else { return .neutral }
        switch status {
        case "connected": return .success
        case "connecting", "reconnecting": return .warning
        case "error": return .danger
        default: return .neutral
        }
    }

    private func imStatusDotColor(status: String, enabled: Bool) -> Color {
        guard enabled else { return palette.fgFaint }
        switch status {
        case "connected": return palette.direct
        case "connecting", "reconnecting": return palette.warning
        case "error": return palette.danger
        default: return palette.fgMuted
        }
    }

    private func loadActiveTab(hostId: String) async {
        isLoading = true
        errorMessage = nil
        switch activeTab {
        case .mcpServers:
            await loadMcpServers(hostId: hostId)
        case .wasmPlugins:
            await loadPlugins(hostId: hostId)
        case .imChannels:
            await loadImChannels(hostId: hostId)
        }
        isLoading = false
    }

    private func loadMcpServers(hostId: String) async {
        guard let core = store.session?.core else { return }
        let cwd = effectiveMcpCwd
        do {
            let loaded = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listExternalMcpServers(hostId: hostId, cwd: cwd)
            }
            guard !Task.isCancelled, resolvedHostId == hostId else { return }
            mcpServers = loaded
        } catch is CancellationError {
            return
        } catch {
            guard resolvedHostId == hostId else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func toggleMcpServer(hostId: String, server: FfiExternalMcpServerRecord, enabled: Bool) async {
        guard let core = store.session?.core else { return }
        let cwd = effectiveMcpCwd
        do {
            mcpServers = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.toggleExternalMcpServer(hostId: hostId, serverId: server.id, enabled: enabled, cwd: cwd)
            }
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func probeMcpServer(hostId: String, server: FfiExternalMcpServerRecord) async {
        guard let desktop = store.session?.desktop else { return }
        probingServerId = server.id
        defer { probingServerId = nil }
        let cwd = effectiveMcpCwd
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.probeExternalMcpServerJson(hostId: hostId, serverId: server.id, cwd: cwd)
            }
            if let data = raw.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(WireMcpProbeResult.self, from: data)
                liveProbeByServerId[server.id] = decoded
                if decoded.ok {
                    expandedToolsServerId = server.id
                    store.showToast(
                        OrbitL10n.fmt("MCP server ready (%d tools)", decoded.tools?.count ?? 0),
                        style: .success
                    )
                } else {
                    store.showToast(decoded.error ?? OrbitL10n.tr("MCP probe failed"), style: .error)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveMcpServer(hostId: String, req: WireUpsertExternalMcpServerRequest) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let encoded = try JSONEncoder().encode(req)
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertExternalMcpServerJson(reqJson: json)
            }
            await loadMcpServers(hostId: hostId)
            store.showToast(OrbitL10n.tr("Saved MCP server"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deleteMcpServer(hostId: String, server: FfiExternalMcpServerRecord) async {
        guard let desktop = store.session?.desktop else { return }
        defer { deleteMcpServerTarget = nil }
        let cwd = effectiveMcpCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteExternalMcpServerJson(hostId: hostId, serverId: server.id, cwd: cwd)
            }
            await loadMcpServers(hostId: hostId)
            store.showToast(OrbitL10n.tr("Deleted MCP server"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func loadPlugins(hostId: String) async {
        guard let core = store.session?.core else { return }
        do {
            let list = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPlugins(hostId: hostId)
            }
            guard !Task.isCancelled, resolvedHostId == hostId else { return }
            plugins = list
            if hostId == store.fleet.selectedHostId {
                store.installedPlugins = list
            }
        } catch is CancellationError {
            return
        } catch {
            guard resolvedHostId == hostId else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func togglePlugin(hostId: String, pluginId: String, enabled: Bool) async {
        guard let core = store.session?.core else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setPluginEnabled(hostId: hostId, pluginId: pluginId, enabled: enabled)
            }
            await loadPlugins(hostId: hostId)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func installPlugin(hostId: String, sourcePath: String, enable: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.installPluginJson(hostId: hostId, sourcePath: sourcePath, enable: enable)
            }
            await loadPlugins(hostId: hostId)
            store.showToast(OrbitL10n.tr("Installed WASM plugin"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func uninstallPlugin(hostId: String, pluginId: String) async {
        guard let desktop = store.session?.desktop else { return }
        defer { uninstallPluginTarget = nil }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.uninstallPlugin(hostId: hostId, pluginId: pluginId)
            }
            await loadPlugins(hostId: hostId)
            store.showToast(OrbitL10n.tr("Uninstalled plugin"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func loadImChannels(hostId: String) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listImChannelsJson(hostId: hostId)
            }
            guard !Task.isCancelled, resolvedHostId == hostId else { return }
            if let data = raw.data(using: .utf8) {
                imSnapshot = try JSONDecoder().decode(WireImChannelsSnapshot.self, from: data)
            }
        } catch is CancellationError {
            return
        } catch {
            guard resolvedHostId == hostId else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func saveImChannel(hostId: String, req: WireUpsertImChannelRequest) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let encoded = try JSONEncoder().encode(req)
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertImChannelJson(hostId: hostId, reqJson: json)
            }
            if let data = raw.data(using: .utf8) {
                imSnapshot = try JSONDecoder().decode(WireImChannelsSnapshot.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Saved IM channel"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deleteImChannel(hostId: String, channelId: String) async {
        guard let desktop = store.session?.desktop else { return }
        defer { deleteImChannelTarget = nil }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteImChannelJson(hostId: hostId, channelId: channelId)
            }
            if let data = raw.data(using: .utf8) {
                imSnapshot = try JSONDecoder().decode(WireImChannelsSnapshot.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Deleted IM channel"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct McpServerEditorSheet: View {
    let hostId: String
    let existing: FfiExternalMcpServerRecord?
    let defaultProjectCwd: String
    let onSave: (WireUpsertExternalMcpServerRequest) -> Void
    let onCancel: () -> Void

    @State private var scope: String
    @State private var projectCwd: String
    @State private var name: String
    @State private var transportType: String
    @State private var command: String
    @State private var argsText: String
    @State private var envText: String
    @State private var httpUrl: String
    @State private var headersText: String
    @State private var enabled: Bool
    @State private var keepExistingSecrets: Bool

    init(
        hostId: String,
        existing: FfiExternalMcpServerRecord?,
        defaultProjectCwd: String,
        onSave: @escaping (WireUpsertExternalMcpServerRequest) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostId = hostId
        self.existing = existing
        self.defaultProjectCwd = defaultProjectCwd
        self.onSave = onSave
        self.onCancel = onCancel
        _scope = State(initialValue: existing?.scope == .projectDotMcp ? "project" : "user")
        _projectCwd = State(initialValue: defaultProjectCwd)
        _name = State(initialValue: existing?.name ?? "")
        _enabled = State(initialValue: existing?.enabled ?? true)
        _keepExistingSecrets = State(initialValue: existing != nil)

        if let existing {
            switch existing.transport {
            case let .stdio(cmd, args):
                _transportType = State(initialValue: "stdio")
                _command = State(initialValue: cmd)
                _argsText = State(initialValue: args.joined(separator: "\n"))
                _httpUrl = State(initialValue: "")
            case let .streamableHttp(url, _):
                _transportType = State(initialValue: "streamable_http")
                _command = State(initialValue: "")
                _argsText = State(initialValue: "")
                _httpUrl = State(initialValue: url)
            }
            _envText = State(initialValue: "")
            _headersText = State(initialValue: "")
        } else {
            _transportType = State(initialValue: "stdio")
            _command = State(initialValue: "")
            _argsText = State(initialValue: "")
            _envText = State(initialValue: "")
            _httpUrl = State(initialValue: "")
            _headersText = State(initialValue: "")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("Add MCP Server") : OrbitL10n.tr("Edit MCP Server"))
                .font(.headline)

            Form {
                TextField(OrbitL10n.tr("Server Name"), text: $name)
                Picker(OrbitL10n.tr("Scope"), selection: $scope) {
                    Text(OrbitL10n.tr("Global (Orbit User)")).tag("user")
                    Text(OrbitL10n.tr("Project (.mcp.json)")).tag("project")
                }
                if scope == "project" {
                    TextField(OrbitL10n.tr("Project Directory"), text: $projectCwd)
                }
                Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)

                Picker(OrbitL10n.tr("Transport"), selection: $transportType) {
                    Text("Stdio Process").tag("stdio")
                    Text("Streamable HTTP").tag("streamable_http")
                }
                .pickerStyle(.segmented)

                if transportType == "stdio" {
                    TextField(OrbitL10n.tr("Command (e.g. npx, uvx, node)"), text: $command)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Arguments (one per line)"))
                            .font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $argsText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 64)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Environment Variables (KEY=VALUE per line)"))
                            .font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $envText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 64)
                    }
                } else {
                    TextField(OrbitL10n.tr("Endpoint URL (https://…)"), text: $httpUrl)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("HTTP Headers (Header: Value per line)"))
                            .font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $headersText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 72)
                    }
                }

                if existing != nil {
                    Toggle(OrbitL10n.tr("Preserve existing masked secrets not overridden above"), isOn: $keepExistingSecrets)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Save Server")) {
                    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let envMap = ExtensionsContextHelper.parseKeyValueLines(envText, separator: "=")
                    let headerMap = ExtensionsContextHelper.parseKeyValueLines(headersText, separator: ":")
                    let transport: WireMcpTransportPayload
                    if transportType == "stdio" {
                        let args = argsText.split(whereSeparator: \.isNewline)
                            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        transport = .stdio(command: command.trimmingCharacters(in: .whitespacesAndNewlines), args: args)
                    } else {
                        transport = .streamableHttp(
                            url: httpUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                            headerKeys: Array(headerMap.keys).sorted()
                        )
                    }
                    let cwdTrimmed = projectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
                    let req = WireUpsertExternalMcpServerRequest(
                        host_id: hostId,
                        scope: scope,
                        cwd: scope == "project" && !cwdTrimmed.isEmpty ? cwdTrimmed : nil,
                        name: cleanName,
                        transport: transport,
                        env: envMap,
                        headers: headerMap,
                        keep_existing_secrets: keepExistingSecrets,
                        enabled: enabled,
                        create_only: existing == nil
                    )
                    onSave(req)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 520, height: 560)
    }

    private var canSave: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if transportType == "stdio" {
            return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !httpUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct InstallPluginSheet: View {
    let isLocalHost: Bool
    let onInstall: (String, Bool) -> Void
    let onCancel: () -> Void

    @State private var sourcePath: String = ""
    @State private var enableAfterInstall: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Install WASM Plugin"))
                .font(.headline)
            Text(OrbitL10n.tr("Provide a local plugin directory, manifest path, or remote archive URL accessible to this host."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("/path/to/plugin or https://…"), text: $sourcePath)
                    .textFieldStyle(.roundedBorder)
                if isLocalHost {
                    Button(OrbitL10n.tr("Browse…")) {
                        if let path = ExtensionsContextHelper.chooseLocalPath(canChooseDirectories: true, canChooseFiles: true) {
                            sourcePath = path
                        }
                    }
                }
            }
            Toggle(OrbitL10n.tr("Enable plugin immediately after install"), isOn: $enableAfterInstall)
            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Install")) {
                    onInstall(sourcePath.trimmingCharacters(in: .whitespacesAndNewlines), enableAfterInstall)
                }
                .buttonStyle(.borderedProminent)
                .disabled(sourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

private struct WasmPluginInspectorSheet: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let plugin: FfiInstalledPlugin
    let cwd: String?
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette

    @State private var selectedOp: String
    @State private var opArgsJson: String = "{}"
    @State private var opOutput: String = ""
    @State private var isRunningOp: Bool = false

    @State private var renderedUiSpec: WirePluginUiSpec?
    @State private var activeSlot: FfiOrbitPluginUiSlot?
    @State private var formValues: [String: String] = [:]
    @State private var isRenderingUi: Bool = false
    @State private var inspectorError: String?

    init(
        store: OrbitMacAppStore,
        hostId: String,
        plugin: FfiInstalledPlugin,
        cwd: String?,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.hostId = hostId
        self.plugin = plugin
        self.cwd = cwd
        self.onDismiss = onDismiss
        _selectedOp = State(initialValue: plugin.manifest.mcpOps.first?.name ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(plugin.manifest.name) v\(plugin.manifest.version)")
                        .font(.headline)
                    Text(plugin.manifest.id)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(OrbitL10n.tr("Done"), action: onDismiss)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            if let inspectorError {
                ExtErrorBanner(message: inspectorError, onDismiss: { self.inspectorError = nil })
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Capabilities Card
                    OrbitMacSurfaceCard(cornerRadius: 10) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(OrbitL10n.tr("Sandbox Capabilities & Permissions"))
                                .font(.system(size: 12, weight: .semibold))
                            let caps = plugin.manifest.capabilities
                            LabeledContent("WASM Entry", value: plugin.manifest.wasmEntry)
                            LabeledContent("FS Read Globs", value: caps.fsReadGlobs.isEmpty ? "None" : caps.fsReadGlobs.joined(separator: ", "))
                            LabeledContent("HTTP Domains", value: caps.httpDomains.isEmpty ? "None" : caps.httpDomains.joined(separator: ", "))
                            LabeledContent("Hook Events", value: caps.hookEvents.isEmpty ? "None" : caps.hookEvents.joined(separator: ", "))
                            if let fuel = caps.maxFuel {
                                LabeledContent("Fuel Cap", value: "\(fuel)")
                            }
                            if let mem = caps.maxMemoryBytes {
                                LabeledContent("Memory Cap", value: "\(mem / (1024 * 1024)) MB")
                            }
                        }
                        .font(.system(size: 12))
                        .padding(12)
                    }

                    // MCP Ops Runner
                    if !plugin.manifest.mcpOps.isEmpty {
                        OrbitMacSurfaceCard(cornerRadius: 10) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(OrbitL10n.tr("MCP Operations Runner"))
                                    .font(.system(size: 12, weight: .semibold))
                                HStack {
                                    Picker(OrbitL10n.tr("Operation"), selection: $selectedOp) {
                                        ForEach(plugin.manifest.mcpOps, id: \.name) { op in
                                            Text(op.name).tag(op.name)
                                        }
                                    }
                                    Button(OrbitL10n.tr("Invoke")) {
                                        Task { @MainActor in await invokeOp() }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(isRunningOp || selectedOp.isEmpty)
                                }
                                TextEditor(text: $opArgsJson)
                                    .font(.system(size: 11, design: .monospaced))
                                    .frame(height: 64)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                                    )
                                if !opOutput.isEmpty {
                                    Text(verbatim: opOutput)
                                        .font(.system(size: 11, design: .monospaced))
                                        .textSelection(.enabled)
                                        .padding(8)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                            .padding(12)
                        }
                    }

                    // Live UI Slots Preview
                    if !plugin.manifest.uiSlots.isEmpty {
                        OrbitMacSurfaceCard(cornerRadius: 10) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(OrbitL10n.tr("Live UI Slots"))
                                        .font(.system(size: 12, weight: .semibold))
                                    Spacer()
                                    if isRenderingUi { ProgressView().controlSize(.small) }
                                }
                                HStack(spacing: 8) {
                                    ForEach(plugin.manifest.uiSlots, id: \.title) { decl in
                                        Button(decl.title) {
                                            Task { @MainActor in await renderSlot(decl.slot, actionId: nil, buttonPayload: nil) }
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                if let spec = renderedUiSpec {
                                    PluginUiNodeView(node: spec.root, formValues: $formValues) { actionId, payload in
                                        if let slot = activeSlot {
                                            Task { @MainActor in
                                                await renderSlot(slot, actionId: actionId, buttonPayload: payload)
                                            }
                                        }
                                    }
                                    .padding(8)
                                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                            .padding(12)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 600, height: 540)
    }

    private func invokeOp() async {
        guard let desktop = store.session?.desktop else { return }
        isRunningOp = true
        inspectorError = nil
        defer { isRunningOp = false }
        let hid = hostId
        let pid = plugin.manifest.id
        let op = selectedOp
        let args = opArgsJson
        let targetCwd = cwd
        do {
            opOutput = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.invokePluginOpJson(hostId: hid, pluginId: pid, op: op, argsJson: args, cwd: targetCwd)
            }
        } catch {
            inspectorError = error.localizedDescription
        }
    }

    private func renderSlot(
        _ slot: FfiOrbitPluginUiSlot,
        actionId: String?,
        buttonPayload: WireJsonValue?
    ) async {
        guard let desktop = store.session?.desktop else { return }
        if actionId == nil && activeSlot != slot {
            formValues = [:]
        }
        isRenderingUi = true
        activeSlot = slot
        inspectorError = nil
        defer { isRenderingUi = false }
        let slug: String = {
            switch slot {
            case .sidePanelTab: return "side_panel_tab"
            case .stageCard: return "stage_card"
            case .settingsPanel: return "settings_panel"
            }
        }()
        let slotJson = ExtensionsContextHelper.jsonQuoted(slug)
        let hid = hostId
        let pid = plugin.manifest.id
        let targetCwd = cwd
        let currentFormValues = formValues
        do {
            let payloadJson: String?
            if actionId != nil {
                var merged: [String: WireJsonValue] = [:]
                if case let .object(dict)? = buttonPayload {
                    for (k, v) in dict {
                        merged[k] = v
                    }
                }
                merged["fields"] = .object(currentFormValues.mapValues { .string($0) })
                merged["payload"] = buttonPayload ?? .object([:])
                let encoded = try JSONEncoder().encode(WireJsonValue.object(merged))
                payloadJson = String(data: encoded, encoding: .utf8)
            } else {
                payloadJson = nil
            }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.renderPluginUiJson(
                    hostId: hid,
                    pluginId: pid,
                    slotJson: slotJson,
                    cwd: targetCwd,
                    actionId: actionId,
                    payloadJson: payloadJson
                )
            }
            if let data = raw.data(using: .utf8) {
                let spec = try JSONDecoder().decode(WirePluginUiSpec.self, from: data)
                renderedUiSpec = spec
                var seeded: [String: String] = [:]
                spec.root.collectInitialFormValues(into: &seeded)
                for (fieldId, initialValue) in seeded where formValues[fieldId] == nil {
                    formValues[fieldId] = initialValue
                }
            }
        } catch {
            inspectorError = error.localizedDescription
        }
    }
}

private struct PluginUiNodeView: View {
    let node: WirePluginUiNode
    @Binding var formValues: [String: String]
    let onAction: (String, WireJsonValue?) -> Void

    var body: some View {
        switch node {
        case let .stack(direction, gap, children):
            if direction == "horizontal" {
                HStack(spacing: CGFloat(gap)) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        PluginUiNodeView(node: child, formValues: $formValues, onAction: onAction)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: CGFloat(gap)) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        PluginUiNodeView(node: child, formValues: $formValues, onAction: onAction)
                    }
                }
            }
        case let .card(title, subtitle, children):
            OrbitMacSurfaceCard(cornerRadius: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    if !title.isEmpty { Text(title).font(.system(size: 12, weight: .semibold)) }
                    if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary) }
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        PluginUiNodeView(node: child, formValues: $formValues, onAction: onAction)
                    }
                }
                .padding(10)
            }
        case let .keyValue(label, value, _):
            LabeledContent(label, value: value).font(.system(size: 12))
        case let .badge(text, tone):
            ExtStatusBadge(text: text, tone: tone == "success" ? .success : (tone == "danger" ? .danger : (tone == "warning" ? .warning : .neutral)))
        case let .table(columns, rows):
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    ForEach(columns, id: \.self) { col in
                        Text(col).font(.system(size: 11, weight: .semibold)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell).font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        case let .markdown(content):
            Text(content).font(.system(size: 12)).textSelection(.enabled)
        case let .button(label, actionId, variant, payload):
            if variant == "primary" {
                Button(label) { onAction(actionId, payload) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Button(label) { onAction(actionId, payload) }
                    .controlSize(.small)
            }
        case let .formInput(fieldId, label, placeholder, value):
            VStack(alignment: .leading, spacing: 4) {
                if !label.isEmpty {
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                TextField(
                    placeholder ?? "",
                    text: Binding(
                        get: { formValues[fieldId] ?? value ?? "" },
                        set: { formValues[fieldId] = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
            }
        case let .unknown(type):
            Text("[\(type)]").font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct ImChannelEditorSheet: View {
    let existing: WireImChannelRecord?
    let workspaceOptions: [String]
    let onSave: (WireUpsertImChannelRequest) -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var platform: String
    @State private var enabled: Bool
    @State private var transportMode: String
    @State private var appId: String
    @State private var primarySecret: String = ""
    @State private var signingSecret: String = ""
    @State private var appToken: String = ""
    @State private var publicKey: String
    @State private var keepExistingSecrets: Bool
    @State private var allowedChatsText: String
    @State private var allowedUsersText: String
    @State private var defaultWorkspace: String
    @State private var defaultProvider: String
    @State private var defaultMode: String
    @State private var forwardApprovals: Bool
    @State private var routingMode: String
    @State private var mirrorPolicy: String

    init(
        existing: WireImChannelRecord?,
        workspaceOptions: [String],
        onSave: @escaping (WireUpsertImChannelRequest) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.existing = existing
        self.workspaceOptions = workspaceOptions
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: existing?.name ?? "")
        _platform = State(initialValue: existing?.platform ?? "lark")
        _enabled = State(initialValue: existing?.enabled ?? true)
        _transportMode = State(initialValue: existing?.transport_mode ?? "long_connection")
        _appId = State(initialValue: existing?.app_id ?? "")
        _publicKey = State(initialValue: existing?.public_key ?? "")
        _keepExistingSecrets = State(initialValue: existing != nil)
        _allowedChatsText = State(initialValue: (existing?.allowed_chat_ids ?? []).joined(separator: ", "))
        _allowedUsersText = State(initialValue: (existing?.allowed_user_ids ?? []).joined(separator: ", "))
        _defaultWorkspace = State(initialValue: existing?.default_workspace_cwd ?? workspaceOptions.first ?? "~")
        _defaultProvider = State(initialValue: existing?.default_provider ?? "claude_code")
        _defaultMode = State(initialValue: existing?.default_mode ?? "accept_edits")
        _forwardApprovals = State(initialValue: existing?.forward_approvals ?? true)
        _routingMode = State(initialValue: existing?.routing_mode ?? "per_thread_agent")
        _mirrorPolicy = State(initialValue: existing?.router_mirror_policy ?? "milestones_and_approvals")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing == nil ? OrbitL10n.tr("Add IM Channel") : OrbitL10n.tr("Edit IM Channel"))
                .font(.headline)

            Form {
                Section(OrbitL10n.tr("Platform & Transport")) {
                    TextField(OrbitL10n.tr("Channel Name"), text: $name)
                    Picker(OrbitL10n.tr("Platform"), selection: $platform) {
                        Text("Lark / Feishu").tag("lark")
                        Text("Telegram").tag("telegram")
                        Text("Slack").tag("slack")
                        Text("Discord").tag("discord")
                    }
                    .disabled(existing != nil)
                    Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)
                    Picker(OrbitL10n.tr("Transport Mode"), selection: $transportMode) {
                        Text(OrbitL10n.tr("Long Connection (NAT-Friendly)")).tag("long_connection")
                        Text(OrbitL10n.tr("HTTP Webhook")).tag("webhook")
                    }
                }

                Section(OrbitL10n.tr("Credentials")) {
                    if platform == "lark" {
                        TextField(OrbitL10n.tr("App ID (cli_…)"), text: $appId)
                    }
                    SecureField(
                        existing?.masked_primary_secret.map { "Saved: \($0) (enter new to replace)" }
                            ?? (platform == "lark" ? OrbitL10n.tr("App Secret") : OrbitL10n.tr("Bot Token")),
                        text: $primarySecret
                    )
                    if platform == "slack" && transportMode == "long_connection" {
                        SecureField(
                            existing?.masked_app_token.map { "Saved App Token: \($0)" } ?? "Slack App-Level Token (xapp-…)",
                            text: $appToken
                        )
                    }
                    if transportMode == "webhook" || platform == "slack" || platform == "lark" {
                        SecureField(
                            existing?.masked_signing_secret.map { "Saved Signing Secret: \($0)" } ?? OrbitL10n.tr("Signing / Verification Secret (optional)"),
                            text: $signingSecret
                        )
                    }
                    if platform == "discord" && transportMode == "webhook" {
                        TextField(OrbitL10n.tr("Discord Public Key (hex)"), text: $publicKey)
                    }
                    if existing != nil {
                        Toggle(OrbitL10n.tr("Keep existing saved secrets when left blank"), isOn: $keepExistingSecrets)
                    }
                }

                Section(OrbitL10n.tr("Routing & Allowlist")) {
                    TextField(OrbitL10n.tr("Allowed Chat IDs (comma-separated)"), text: $allowedChatsText)
                    TextField(OrbitL10n.tr("Allowed User IDs (comma-separated)"), text: $allowedUsersText)
                    TextField(OrbitL10n.tr("Default Workspace Directory"), text: $defaultWorkspace)
                    Picker(OrbitL10n.tr("Default Provider"), selection: $defaultProvider) {
                        Text("Claude Code").tag("claude_code")
                        Text("Codex").tag("codex")
                        Text("Antigravity").tag("antigravity")
                        Text("Gemini CLI").tag("gemini_cli")
                        Text("OpenCode").tag("opencode")
                    }
                    Picker(OrbitL10n.tr("Default Permission Mode"), selection: $defaultMode) {
                        Text(OrbitL10n.tr("Always Ask")).tag("default")
                        Text(OrbitL10n.tr("Accept Edits")).tag("accept_edits")
                        Text(OrbitL10n.tr("Auto")).tag("auto")
                        Text(OrbitL10n.tr("Full Access")).tag("full_access")
                    }
                    Picker(OrbitL10n.tr("Routing Mode"), selection: $routingMode) {
                        Text(OrbitL10n.tr("Per-Thread Coding Agent")).tag("per_thread_agent")
                        Text(OrbitL10n.tr("Route to Personal Router")).tag("personal_router")
                    }
                    if routingMode == "personal_router" {
                        Picker(OrbitL10n.tr("Router Mirror Policy"), selection: $mirrorPolicy) {
                            Text(OrbitL10n.tr("Reply Origin Only")).tag("reply_origin_only")
                            Text(OrbitL10n.tr("Milestones & Approvals")).tag("milestones_and_approvals")
                            Text(OrbitL10n.tr("Mirror All")).tag("mirror_all")
                        }
                    }
                    Toggle(OrbitL10n.tr("Forward Tool Approval Cards to IM"), isOn: $forwardApprovals)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Save Channel")) {
                    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanAppId = appId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanPrimary = primarySecret.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanSigning = signingSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanAppTok = appToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanPubKey = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let chats = allowedChatsText.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }
                    let users = allowedUsersText.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }
                    let req = WireUpsertImChannelRequest(
                        channel_id: existing?.channel_id,
                        name: cleanName,
                        platform: platform,
                        enabled: enabled,
                        transport_mode: transportMode,
                        app_id: cleanAppId.isEmpty ? nil : cleanAppId,
                        primary_secret: cleanPrimary.isEmpty ? nil : cleanPrimary,
                        signing_secret: cleanSigning.isEmpty ? nil : cleanSigning,
                        app_token: cleanAppTok.isEmpty ? nil : cleanAppTok,
                        public_key: cleanPubKey.isEmpty ? nil : cleanPubKey,
                        keep_existing_secrets: keepExistingSecrets,
                        allowed_chat_ids: chats,
                        allowed_user_ids: users,
                        default_workspace_cwd: defaultWorkspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "~" : defaultWorkspace.trimmingCharacters(in: .whitespacesAndNewlines),
                        default_provider: defaultProvider,
                        default_mode: defaultMode,
                        forward_approvals: forwardApprovals,
                        routing_mode: routingMode,
                        router_mirror_policy: mirrorPolicy
                    )
                    onSave(req)
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 540, height: 600)
    }
}

private struct ImChannelTestMessageSheet: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let channel: WireImChannelRecord
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var targetChatId: String
    @State private var message: String = "Hello from Orbit native macOS!"
    @State private var isSending: Bool = false
    @State private var result: WireImChannelTestResult?
    @State private var sendError: String?

    init(store: OrbitMacAppStore, hostId: String, channel: WireImChannelRecord, onDismiss: @escaping () -> Void) {
        self.store = store
        self.hostId = hostId
        self.channel = channel
        self.onDismiss = onDismiss
        _targetChatId = State(initialValue: channel.allowed_chat_ids?.first ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.fmt("Send Test Message · %@", channel.name))
                .font(.headline)
            TextField(OrbitL10n.tr("Target Chat / Channel ID"), text: $targetChatId)
                .textFieldStyle(.roundedBorder)
            TextField(OrbitL10n.tr("Message text"), text: $message)
                .textFieldStyle(.roundedBorder)

            if let sendError {
                ExtErrorBanner(message: sendError)
            }
            if let result {
                HStack(spacing: 8) {
                    ExtStatusBadge(
                        text: result.ok ? OrbitL10n.tr("Delivered") : OrbitL10n.tr("Failed"),
                        tone: result.ok ? .success : .danger
                    )
                    Text(result.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                }
            }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Close"), action: onDismiss)
                Button(OrbitL10n.tr("Send Test")) {
                    Task { @MainActor in await sendTest() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSending || targetChatId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func sendTest() async {
        guard let desktop = store.session?.desktop else { return }
        isSending = true
        sendError = nil
        result = nil
        defer { isSending = false }
        let hid = hostId
        let cid = channel.channel_id
        let chat = targetChatId.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = message.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.testImChannelJson(hostId: hid, channelId: cid, targetChatId: chat, message: body)
            }
            if let data = raw.data(using: .utf8) {
                result = try JSONDecoder().decode(WireImChannelTestResult.self, from: data)
            }
        } catch {
            sendError = error.localizedDescription
        }
    }
}

// MARK: - 8. OrbitMacSettingsContextSkillsHooksView (AGENTS.md & Rules | Memory | Skills | Lifecycle Hooks)

public struct OrbitMacSettingsContextSkillsHooksView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    private enum SubTab: String, CaseIterable, Identifiable {
        case instructionsAndRules
        case memory
        case skills
        case hooks

        var id: String { rawValue }
        var title: String {
            switch self {
            case .instructionsAndRules: return OrbitL10n.tr("AGENTS.md & Rules")
            case .memory: return OrbitL10n.tr("Memory")
            case .skills: return OrbitL10n.tr("Skills")
            case .hooks: return OrbitL10n.tr("Lifecycle Hooks")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette

    @State private var activeTab: SubTab = .instructionsAndRules
    @State private var selectedWorkspaceCwd: String = ""

    public init(store: OrbitMacAppStore, hostId: String?) {
        self.store = store
        self.hostId = hostId
    }

    private var resolvedHostId: String? {
        ExtensionsContextHelper.resolveHostId(explicit: hostId, store: store)
    }

    public var body: some View {
        Group {
            if let hid = resolvedHostId {
                let workspaces = ExtensionsContextHelper.workspaceOptions(for: hid, store: store)
                let isLocal = store.fleet.hosts.first(where: { $0.hostId == hid })?.isLocal ?? false

                VStack(spacing: 0) {
                    VStack(spacing: 8) {
                        HStack(spacing: 12) {
                            Picker("", selection: $activeTab) {
                                ForEach(SubTab.allCases) { tab in
                                    Text(tab.title).tag(tab)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: 520)
                            Spacer()
                        }

                        HStack(spacing: 8) {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                            Text(OrbitL10n.tr("Workspace"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                            if !workspaces.isEmpty {
                                Picker("", selection: $selectedWorkspaceCwd) {
                                    ForEach(workspaces, id: \.self) { path in
                                        Text(OrbitPathLogic.compactPath(path)).tag(path)
                                    }
                                    if !selectedWorkspaceCwd.isEmpty && !workspaces.contains(selectedWorkspaceCwd) {
                                        Text(OrbitPathLogic.compactPath(selectedWorkspaceCwd)).tag(selectedWorkspaceCwd)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 340)
                            } else {
                                TextField(OrbitL10n.tr("/path/to/workspace"), text: $selectedWorkspaceCwd)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(maxWidth: 340)
                            }
                            if isLocal {
                                Button(OrbitL10n.tr("Browse…")) {
                                    if let chosen = ExtensionsContextHelper.chooseLocalPath(canChooseDirectories: true, canChooseFiles: false) {
                                        selectedWorkspaceCwd = chosen
                                    }
                                }
                                .controlSize(.small)
                            }
                            Spacer()
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.bar)

                    OrbitMacHairline()

                    switch activeTab {
                    case .instructionsAndRules:
                        InstructionsAndPathRulesTab(store: store, hostId: hid, cwd: selectedWorkspaceCwd)
                    case .memory:
                        ProjectMemoryTab(store: store, hostId: hid, cwd: selectedWorkspaceCwd)
                    case .skills:
                        SkillsManagementTab(store: store, hostId: hid, cwd: selectedWorkspaceCwd)
                    case .hooks:
                        LifecycleHooksTab(store: store, hostId: hid, cwd: selectedWorkspaceCwd)
                    }
                }
                .task(id: hid) {
                    let workspaces = ExtensionsContextHelper.workspaceOptions(for: hid, store: store)
                    if selectedWorkspaceCwd.isEmpty || !workspaces.contains(selectedWorkspaceCwd) {
                        selectedWorkspaceCwd = workspaces.first ?? "~"
                    }
                }
            } else {
                ExtEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to edit AGENTS.md, path-scoped rules, project memory, skills, and lifecycle hooks.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Context Tab 1 — Split-Pane AGENTS.md Editor & Path-Scoped Rules CRUD

private struct InstructionsAndPathRulesTab: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String

    private enum Mode: String, CaseIterable, Identifiable {
        case instructions = "AGENTS.md & Instructions"
        case pathRules = "Path-Scoped Rules"
        var id: String { rawValue }
    }

    @Environment(\.orbitPalette) private var palette

    @State private var mode: Mode = .instructions
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    // Instructions Editor State
    @State private var instructionsSnapshot: WireInstructionFilesSnapshot?
    @State private var selectedFilePath: String?
    @State private var loadedContent: String = ""
    @State private var draftContent: String = ""
    @State private var currentEtag: String?
    @State private var fileExistsOnDisk: Bool = false
    @State private var isSavingFile: Bool = false
    @State private var etagConflictDetected: Bool = false

    // Path Rules State
    @State private var rulesSnapshot: WirePathRulesSnapshot?
    @State private var isRuleEditorOpen: Bool = false
    @State private var editingRule: WirePathScopedRule?
    @State private var deleteRuleTarget: WirePathScopedRule?

    private var isDirty: Bool { draftContent != loadedContent }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $mode) {
                    ForEach(Mode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)

                Spacer()

                if isLoading || isSavingFile {
                    ProgressView().controlSize(.small)
                }

                if mode == .instructions, let snap = instructionsSnapshot {
                    ExtStatusBadge(text: "~\(snap.total_tokens) tok total", tone: .info)
                    Button(OrbitL10n.tr("Copy Merged")) {
                        ExtensionsContextHelper.copyToPasteboard(snap.merged_preview)
                        store.showToast(OrbitL10n.tr("Copied merged instructions"), style: .success)
                    }
                    .controlSize(.small)
                } else if mode == .pathRules {
                    Button {
                        editingRule = nil
                        isRuleEditorOpen = true
                    } label: {
                        Label(OrbitL10n.tr("New Rule"), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)

            if let errorMessage {
                ExtErrorBanner(
                    message: errorMessage,
                    onRetry: { Task { @MainActor in await reload() } },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 18)
                .padding(.bottom, 8)
            }

            if mode == .instructions {
                instructionsSplitPane
            } else {
                pathRulesForm
            }
        }
        .task(id: "\(hostId)::\(cwd)::\(mode.rawValue)") {
            await reload()
        }
        .sheet(isPresented: $isRuleEditorOpen) {
            PathRuleEditorSheet(hostId: hostId, cwd: cwd, existing: editingRule) { req in
                Task { @MainActor in
                    await savePathRule(req)
                    isRuleEditorOpen = false
                }
            } onCancel: {
                isRuleEditorOpen = false
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Path-Scoped Rule?"),
            isPresented: Binding(
                get: { deleteRuleTarget != nil },
                set: { if !$0 { deleteRuleTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let rule = deleteRuleTarget {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deletePathRule(rule) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteRuleTarget = nil }
        }
    }

    private var instructionsSplitPane: some View {
        HSplitView {
            // Left precedence stack
            List(selection: $selectedFilePath) {
                let files = instructionsSnapshot?.files ?? []
                if files.isEmpty {
                    Text(OrbitL10n.tr("No instruction files found for this workspace."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(files) { file in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(file.filename)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                ExtStatusBadge(text: scopeDisplay(file.scope))
                            }
                            Text(file.relative_path)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack(spacing: 6) {
                                if !file.exists {
                                    ExtStatusBadge(text: OrbitL10n.tr("Not created"), tone: .warning)
                                } else {
                                    Text("~\(file.approx_tokens ?? 0) tok")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                if let imports = file.imports, !imports.isEmpty {
                                    Text("@\(imports.count)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(palette.accentSky)
                                }
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(file.path)
                    }
                }
            }
            .listStyle(.inset)
            .frame(minWidth: 210, idealWidth: 240, maxWidth: 290)
            .onChange(of: selectedFilePath) { _, nextPath in
                if let nextPath {
                    Task { @MainActor in await readInstructionFile(path: nextPath) }
                }
            }

            // Right Markdown editor
            VStack(spacing: 0) {
                if let path = selectedFilePath {
                    let meta = instructionsSnapshot?.files.first(where: { $0.path == path })
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(meta?.filename ?? OrbitPathLogic.basename(path))
                                    .font(.system(size: 13, weight: .semibold))
                                if isDirty {
                                    Circle().fill(palette.warning).frame(width: 6, height: 6)
                                }
                                if let scope = meta?.scope {
                                    ExtStatusBadge(text: scopeDisplay(scope))
                                }
                            }
                            Text(path)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        if !fileExistsOnDisk && draftContent.isEmpty {
                            Button(OrbitL10n.tr("Insert Template")) {
                                draftContent = "# AGENTS.md\n\n## Project Guidelines\n- Keep changes minimal and verified.\n- Run tests before reporting completion.\n"
                            }
                            .controlSize(.small)
                        }
                        Button(OrbitL10n.tr("Save")) {
                            Task { @MainActor in await saveInstructionFile(path: path, forceOverwrite: false) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(isSavingFile || (!isDirty && fileExistsOnDisk))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    if etagConflictDetected {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(palette.warning)
                            Text(OrbitL10n.tr("This file changed on disk since you opened it (ETag mismatch)."))
                                .font(.system(size: 12))
                            Spacer()
                            Button(OrbitL10n.tr("Reload Disk")) {
                                etagConflictDetected = false
                                Task { @MainActor in await readInstructionFile(path: path) }
                            }
                            .controlSize(.small)
                            Button(OrbitL10n.tr("Overwrite Disk"), role: .destructive) {
                                etagConflictDetected = false
                                Task { @MainActor in await saveInstructionFile(path: path, forceOverwrite: true) }
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(palette.warning.opacity(0.14))
                    }

                    OrbitMacHairline()

                    TextEditor(text: $draftContent)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(6)

                    OrbitMacHairline()

                    HStack(spacing: 12) {
                        let lineCount = max(1, draftContent.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
                        let kb = Double(draftContent.utf8.count) / 1024.0
                        let tokens = ExtensionsContextHelper.estimateTokens(draftContent)
                        Text(OrbitL10n.fmt("%d lines · %.1f KB · ~%d tokens", lineCount, kb, tokens))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let imports = meta?.imports, !imports.isEmpty {
                            Text("Imports: \(imports.joined(separator: ", "))")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.accentSky)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                } else {
                    VStack(spacing: 6) {
                        Text(OrbitL10n.tr("Select an instruction file to view or edit"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pathRulesForm: some View {
        let alwaysTokens = Int(rulesSnapshot?.total_always_tokens ?? 0)
        let hardCap = 24_000
        let warnCap = 8_000
        let fraction = min(1.0, Double(alwaysTokens) / Double(hardCap))
        let gaugeColor: Color = alwaysTokens >= hardCap ? palette.danger : (alwaysTokens >= warnCap ? palette.warning : palette.direct)
        let rules = rulesSnapshot?.rules ?? []
        let triggerModes = ["always", "glob_auto_attach", "agent_decided", "manual"]

        return Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(OrbitL10n.tr("Always-Applied Rules Token Budget"))
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text("\(alwaysTokens) / \(hardCap) tokens")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(gaugeColor)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(palette.subtleFill)
                            Capsule()
                                .fill(gaugeColor)
                                .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                        }
                    }
                    .frame(height: 6)
                    if alwaysTokens >= warnCap {
                        Text(OrbitL10n.tr("Consider converting large always-applied rules to Glob Auto-Attach to preserve context window."))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.warning)
                    }
                }
                .padding(.vertical, 3)
            } header: {
                Text(OrbitL10n.tr("Token Budget"))
            }

            if rules.isEmpty {
                Section {
                    Text(OrbitL10n.tr("No path-scoped rules discovered (.orbit/rules, .claude/rules, .cursor/rules)."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(triggerModes, id: \.self) { trigger in
                    let group = rules.filter { $0.trigger_mode == trigger }
                    if !group.isEmpty {
                        Section {
                            ForEach(group) { rule in
                                HStack(spacing: 10) {
                                    Toggle("", isOn: Binding(
                                        get: { rule.enabled ?? true },
                                        set: { nextEnabled in
                                            let req = WireUpsertPathRuleRequest(
                                                host_id: hostId,
                                                cwd: cwd,
                                                scope: rule.scope,
                                                name: rule.name,
                                                description: rule.description ?? "",
                                                trigger_mode: rule.trigger_mode,
                                                globs: rule.globs ?? [],
                                                enabled: nextEnabled,
                                                body: rule.body ?? "",
                                                expected_etag: rule.etag
                                            )
                                            Task { @MainActor in await savePathRule(req) }
                                        }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(rule.name).font(.system(size: 13, weight: .semibold))
                                            ExtStatusBadge(text: ruleScopeBadge(rule.scope))
                                            ExtStatusBadge(text: "~\(rule.approx_tokens ?? 0) tok", tone: .info)
                                        }
                                        if let globs = rule.globs, !globs.isEmpty {
                                            Text(globs.joined(separator: ", "))
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        } else if let desc = rule.description, !desc.isEmpty {
                                            Text(desc)
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Button(OrbitL10n.tr("Edit")) {
                                        editingRule = rule
                                        isRuleEditorOpen = true
                                    }
                                    .controlSize(.small)
                                    Button(role: .destructive) {
                                        deleteRuleTarget = rule
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.vertical, 2)
                            }
                        } header: {
                            Text("\(triggerDisplayName(trigger)) (\(group.count))")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func scopeDisplay(_ raw: String) -> String {
        switch raw {
        case "global_user": return "Global"
        case "repo_root": return "Repo"
        case "ancestor_dir": return "Ancestor"
        case "workspace_dir": return "Local"
        case "local_override": return "Override"
        default: return raw
        }
    }

    private func ruleScopeBadge(_ raw: String) -> String {
        switch raw {
        case "project_orbit": return ".orbit"
        case "project_claude": return ".claude"
        case "project_cursor": return ".cursor"
        case "user_global": return "Global"
        default: return raw
        }
    }

    private func triggerDisplayName(_ raw: String) -> String {
        switch raw {
        case "always": return OrbitL10n.tr("Always Applied")
        case "glob_auto_attach": return OrbitL10n.tr("Glob Auto-Attach")
        case "agent_decided": return OrbitL10n.tr("Agent Decided")
        case "manual": return OrbitL10n.tr("Manual (@mention)")
        default: return raw
        }
    }

    private func reload() async {
        guard !cwd.isEmpty else { return }
        if mode == .instructions {
            await loadInstructionsList()
        } else {
            await loadPathRules()
        }
    }

    private func loadInstructionsList() async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        errorMessage = nil
        let payload = ["host_id": hostId, "cwd": cwd]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listInstructionFilesJson(reqJson: reqJson)
            }
            if let data = raw.data(using: .utf8) {
                let snap = try JSONDecoder().decode(WireInstructionFilesSnapshot.self, from: data)
                instructionsSnapshot = snap
                if selectedFilePath == nil || !snap.files.contains(where: { $0.path == selectedFilePath }) {
                    selectedFilePath = snap.files.first(where: \.exists)?.path ?? snap.files.first?.path
                }
                if let path = selectedFilePath {
                    await readInstructionFile(path: path)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func readInstructionFile(path: String) async {
        guard let desktop = store.session?.desktop else { return }
        etagConflictDetected = false
        let payload = ["host_id": hostId, "cwd": cwd, "path": path]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.readInstructionFileJson(reqJson: reqJson)
            }
            if let data = raw.data(using: .utf8) {
                let contentView = try JSONDecoder().decode(WireInstructionFileContent.self, from: data)
                loadedContent = contentView.content
                draftContent = contentView.content
                currentEtag = contentView.etag
                fileExistsOnDisk = contentView.exists
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveInstructionFile(path: String, forceOverwrite: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        isSavingFile = true
        errorMessage = nil
        defer { isSavingFile = false }
        var payload: [String: Any] = [
            "host_id": hostId,
            "cwd": cwd,
            "path": path,
            "content": draftContent,
        ]
        if !forceOverwrite, let etag = currentEtag {
            payload["expected_etag"] = etag
        }
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.saveInstructionFileJson(reqJson: reqJson)
            }
            if let data = raw.data(using: .utf8) {
                let saved = try JSONDecoder().decode(WireInstructionFileSaved.self, from: data)
                currentEtag = saved.etag
                loadedContent = draftContent
                fileExistsOnDisk = true
                etagConflictDetected = false
            }
            store.showToast(OrbitL10n.tr("Saved instruction file"), style: .success)
            await loadInstructionsList()
        } catch {
            let msg = error.localizedDescription
            if msg.lowercased().contains("etag") || msg.lowercased().contains("conflict") || msg.lowercased().contains("modified") {
                etagConflictDetected = true
            } else {
                errorMessage = msg
                store.showToast(msg, style: .error)
            }
        }
    }

    private func loadPathRules() async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        errorMessage = nil
        let hid = hostId
        let targetCwd = cwd
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listPathRulesJson(hostId: hid, cwd: targetCwd)
            }
            if let data = raw.data(using: .utf8) {
                rulesSnapshot = try JSONDecoder().decode(WirePathRulesSnapshot.self, from: data)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func savePathRule(_ req: WireUpsertPathRuleRequest) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let data = try JSONEncoder().encode(req)
            guard let json = String(data: data, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertPathRuleJson(reqJson: json)
            }
            if let rData = raw.data(using: .utf8),
               let snap = try? JSONDecoder().decode(WirePathRulesSnapshot.self, from: rData) {
                rulesSnapshot = snap
            } else {
                await loadPathRules()
            }
            store.showToast(OrbitL10n.tr("Saved path-scoped rule"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deletePathRule(_ rule: WirePathScopedRule) async {
        guard let desktop = store.session?.desktop else { return }
        defer { deleteRuleTarget = nil }
        let payload = ["host_id": hostId, "cwd": cwd, "path": rule.path]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deletePathRuleJson(reqJson: reqJson)
            }
            await loadPathRules()
            store.showToast(OrbitL10n.tr("Deleted path-scoped rule"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct PathRuleEditorSheet: View {
    let hostId: String
    let cwd: String
    let existing: WirePathScopedRule?
    let onSave: (WireUpsertPathRuleRequest) -> Void
    let onCancel: () -> Void

    @State private var scope: String
    @State private var name: String
    @State private var description: String
    @State private var triggerMode: String
    @State private var globsText: String
    @State private var enabled: Bool
    @State private var bodyText: String

    init(
        hostId: String,
        cwd: String,
        existing: WirePathScopedRule?,
        onSave: @escaping (WireUpsertPathRuleRequest) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostId = hostId
        self.cwd = cwd
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _scope = State(initialValue: existing?.scope ?? "project_orbit")
        _name = State(initialValue: existing?.name ?? "")
        _description = State(initialValue: existing?.description ?? "")
        _triggerMode = State(initialValue: existing?.trigger_mode ?? "glob_auto_attach")
        _globsText = State(initialValue: (existing?.globs ?? []).joined(separator: "\n"))
        _enabled = State(initialValue: existing?.enabled ?? true)
        _bodyText = State(initialValue: existing?.body ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("New Path-Scoped Rule") : OrbitL10n.tr("Edit Path-Scoped Rule"))
                .font(.headline)

            Form {
                TextField(OrbitL10n.tr("Rule Name (slug)"), text: $name)
                TextField(OrbitL10n.tr("Description"), text: $description)
                Picker(OrbitL10n.tr("Scope"), selection: $scope) {
                    Text(".orbit/rules").tag("project_orbit")
                    Text(".claude/rules").tag("project_claude")
                    Text(".cursor/rules").tag("project_cursor")
                    Text(OrbitL10n.tr("User Global")).tag("user_global")
                }
                Picker(OrbitL10n.tr("Trigger Mode"), selection: $triggerMode) {
                    Text(OrbitL10n.tr("Always Applied")).tag("always")
                    Text(OrbitL10n.tr("Glob Auto-Attach")).tag("glob_auto_attach")
                    Text(OrbitL10n.tr("Agent Decided")).tag("agent_decided")
                    Text(OrbitL10n.tr("Manual")).tag("manual")
                }
                if triggerMode == "glob_auto_attach" {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("File Globs (one per line, e.g. src/**/*.swift)"))
                            .font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $globsText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 56)
                    }
                }
                Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(OrbitL10n.tr("Rule Instructions (Markdown)"))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("~\(ExtensionsContextHelper.estimateTokens(bodyText)) tokens")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    TextEditor(text: $bodyText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 140)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Save Rule")) {
                    let globs = globsText.split(whereSeparator: \.isNewline)
                        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let req = WireUpsertPathRuleRequest(
                        host_id: hostId,
                        cwd: cwd,
                        scope: scope,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                        trigger_mode: triggerMode,
                        globs: globs,
                        enabled: enabled,
                        body: bodyText,
                        expected_etag: existing?.etag
                    )
                    onSave(req)
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 540, height: 560)
    }
}

// MARK: Context Tab 2 — Project Memory (Debounced Semantic Recall, Confirm & CRUD)

private struct ProjectMemoryTab: View {
    private struct MemoryDeleteTarget: Equatable {
        let id: String
        let title: String
    }

    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String

    @Environment(\.orbitPalette) private var palette

    @State private var memories: [FfiProjectMemoryItem] = []
    @State private var recallHits: [WireProjectMemoryRecallHit] = []
    @State private var recallQuery: String = ""
    @State private var categoryFilter: FfiMemoryCategory? = nil
    @State private var statusFilter: FfiMemoryStatus? = nil
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var isEditorOpen: Bool = false
    @State private var editingMemory: FfiProjectMemoryItem?
    @State private var deleteTarget: MemoryDeleteTarget?

    private var isRecallActive: Bool {
        !recallQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            if let errorMessage {
                ExtErrorBanner(
                    message: errorMessage,
                    onRetry: { Task { @MainActor in await loadMemories() } },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            Form {
                Section {
                    HStack(spacing: 8) {
                        TextField(OrbitL10n.tr("Semantic memory recall search…"), text: $recallQuery)
                            .textFieldStyle(.roundedBorder)
                        if isLoading { ProgressView().controlSize(.small) }
                        Button {
                            editingMemory = nil
                            isEditorOpen = true
                        } label: {
                            Label(OrbitL10n.tr("Add Memory"), systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    HStack(spacing: 10) {
                        Picker(OrbitL10n.tr("Category"), selection: $categoryFilter) {
                            Text(OrbitL10n.tr("All Categories")).tag(FfiMemoryCategory?.none)
                            Text("Architecture").tag(Optional(FfiMemoryCategory.architecture))
                            Text("Convention").tag(Optional(FfiMemoryCategory.convention))
                            Text("Debugging").tag(Optional(FfiMemoryCategory.debugging))
                            Text("Workflow").tag(Optional(FfiMemoryCategory.workflow))
                            Text("Decision").tag(Optional(FfiMemoryCategory.decision))
                            Text("Preference").tag(Optional(FfiMemoryCategory.preference))
                        }
                        .frame(maxWidth: 220)

                        Picker(OrbitL10n.tr("Status"), selection: $statusFilter) {
                            Text(OrbitL10n.tr("All Statuses")).tag(FfiMemoryStatus?.none)
                            Text(OrbitL10n.tr("Confirmed")).tag(Optional(FfiMemoryStatus.confirmed))
                            Text(OrbitL10n.tr("Hypothesis")).tag(Optional(FfiMemoryStatus.hypothesis))
                            Text(OrbitL10n.tr("Needs Revalidation")).tag(Optional(FfiMemoryStatus.needsRevalidation))
                        }
                        .frame(maxWidth: 220)
                    }
                } header: {
                    Text(OrbitL10n.tr("Recall & Filters"))
                }

                if isRecallActive {
                    Section {
                        if recallHits.isEmpty {
                            Text(OrbitL10n.tr("No semantic recall matches for this query."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(recallHits) { hit in
                                recallHitRow(hit)
                            }
                        }
                    } header: {
                        Text(OrbitL10n.fmt("Semantic Recall Results (%d)", recallHits.count))
                    }
                } else {
                    Section {
                        if memories.isEmpty {
                            Text(OrbitL10n.tr("No project memories stored for this workspace yet."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(memories, id: \.id) { item in
                                memoryRow(item)
                            }
                        }
                    } header: {
                        Text(OrbitL10n.fmt("Project Memories (%d)", memories.count))
                    }
                }
            }
            .formStyle(.grouped)
        }
        .task(id: "\(hostId)::\(cwd)::\(String(describing: categoryFilter))::\(String(describing: statusFilter))") {
            await loadMemories()
        }
        .task(id: "\(hostId)::\(cwd)::\(recallQuery)") {
            let trimmed = recallQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                recallHits = []
                return
            }
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await runSemanticRecall(query: trimmed)
        }
        .sheet(isPresented: $isEditorOpen) {
            ProjectMemoryEditorSheet(hostId: hostId, cwd: cwd, existing: editingMemory) { req in
                Task { @MainActor in
                    await upsertMemory(req)
                    isEditorOpen = false
                }
            } onCancel: {
                isEditorOpen = false
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Project Memory?"),
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = deleteTarget {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteMemory(target.id) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteTarget = nil }
        } message: {
            if let target = deleteTarget, !target.title.isEmpty {
                Text(target.title)
            }
        }
    }

    private func memoryRow(_ item: FfiProjectMemoryItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                ExtStatusBadge(text: categoryLabel(item.category), tone: .info)
                ExtStatusBadge(text: statusLabel(item.status), tone: statusTone(item.status))
                Spacer()
                if item.status != .confirmed {
                    Button(OrbitL10n.tr("Confirm")) {
                        Task { @MainActor in await confirmMemory(item.id) }
                    }
                    .controlSize(.small)
                }
                Button(OrbitL10n.tr("Edit")) {
                    editingMemory = item
                    isEditorOpen = true
                }
                .controlSize(.small)
                Button(role: .destructive) {
                    deleteTarget = MemoryDeleteTarget(id: item.id, title: item.title)
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
            }
            Text(item.content)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(3)
            if !item.filePaths.isEmpty || !item.tags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.filePaths.prefix(3), id: \.self) { path in
                        Text(path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                    }
                    ForEach(item.tags.prefix(4), id: \.self) { tag in
                        Text("#\(tag)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(palette.accentSky)
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func recallHitRow(_ hit: WireProjectMemoryRecallHit) -> some View {
        let pct = Int(min(100, max(0, (hit.score * 100).rounded())))
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(hit.item.title).font(.system(size: 13, weight: .semibold))
                ExtStatusBadge(text: "\(pct)% match", tone: .success)
                ExtStatusBadge(text: hit.item.category, tone: .info)
                ExtStatusBadge(text: hit.item.status, tone: hit.item.status == "confirmed" ? .success : .warning)
                Spacer()
                if hit.item.status != "confirmed" {
                    Button(OrbitL10n.tr("Confirm")) {
                        Task { @MainActor in await confirmMemory(hit.item.id) }
                    }
                    .controlSize(.small)
                }
                Button(role: .destructive) {
                    deleteTarget = MemoryDeleteTarget(id: hit.item.id, title: hit.item.title)
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
            }
            Text(hit.item.content)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(3)
        }
        .padding(.vertical, 3)
    }

    private func categoryLabel(_ c: FfiMemoryCategory) -> String {
        switch c {
        case .architecture: return "Architecture"
        case .convention: return "Convention"
        case .debugging: return "Debugging"
        case .workflow: return "Workflow"
        case .decision: return "Decision"
        case .preference: return "Preference"
        }
    }

    private func statusLabel(_ s: FfiMemoryStatus) -> String {
        switch s {
        case .confirmed: return OrbitL10n.tr("Confirmed")
        case .hypothesis: return OrbitL10n.tr("Hypothesis")
        case .needsRevalidation: return OrbitL10n.tr("Needs Revalidation")
        }
    }

    private func statusTone(_ s: FfiMemoryStatus) -> ExtBadgeTone {
        switch s {
        case .confirmed: return .success
        case .hypothesis: return .info
        case .needsRevalidation: return .warning
        }
    }

    private func loadMemories() async {
        guard let core = store.session?.core, !cwd.isEmpty else { return }
        isLoading = true
        errorMessage = nil
        let hid = hostId
        let targetCwd = cwd
        let status = statusFilter
        let category = categoryFilter
        do {
            memories = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listProjectMemories(
                    hostId: hid,
                    cwd: targetCwd,
                    status: status,
                    category: category,
                    query: nil,
                    limit: 100
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func runSemanticRecall(query: String) async {
        guard let desktop = store.session?.desktop, !cwd.isEmpty else { return }
        isLoading = true
        errorMessage = nil
        let hid = hostId
        let targetCwd = cwd
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.recallProjectMemoryJson(
                    hostId: hid,
                    cwd: targetCwd,
                    query: query,
                    limit: 30,
                    includeUnconfirmed: true
                )
            }
            if let data = raw.data(using: .utf8) {
                recallHits = try JSONDecoder().decode([WireProjectMemoryRecallHit].self, from: data)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func confirmMemory(_ memoryId: String) async {
        guard let core = store.session?.core else { return }
        let hid = hostId
        let targetCwd = cwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.confirmProjectMemory(hostId: hid, cwd: targetCwd, memoryId: memoryId)
            }
            await loadMemories()
            if isRecallActive {
                await runSemanticRecall(query: recallQuery.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            store.showToast(OrbitL10n.tr("Memory confirmed"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upsertMemory(_ req: WireUpsertProjectMemoryRequest) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let encoded = try JSONEncoder().encode(req)
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertProjectMemoryJson(reqJson: json)
            }
            await loadMemories()
            store.showToast(OrbitL10n.tr("Saved project memory"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deleteMemory(_ memoryId: String) async {
        guard let core = store.session?.core else { return }
        defer { deleteTarget = nil }
        let hid = hostId
        let targetCwd = cwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteProjectMemory(hostId: hid, cwd: targetCwd, memoryId: memoryId)
            }
            memories.removeAll { $0.id == memoryId }
            recallHits.removeAll { $0.item.id == memoryId }
            store.showToast(OrbitL10n.tr("Deleted memory"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct ProjectMemoryEditorSheet: View {
    let hostId: String
    let cwd: String
    let existing: FfiProjectMemoryItem?
    let onSave: (WireUpsertProjectMemoryRequest) -> Void
    let onCancel: () -> Void

    @State private var title: String
    @State private var content: String
    @State private var category: String
    @State private var status: String
    @State private var filePathsText: String
    @State private var tagsText: String

    init(
        hostId: String,
        cwd: String,
        existing: FfiProjectMemoryItem?,
        onSave: @escaping (WireUpsertProjectMemoryRequest) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostId = hostId
        self.cwd = cwd
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _title = State(initialValue: existing?.title ?? "")
        _content = State(initialValue: existing?.content ?? "")
        _category = State(initialValue: Self.categorySlug(existing?.category ?? .convention))
        _status = State(initialValue: Self.statusSlug(existing?.status ?? .confirmed))
        _filePathsText = State(initialValue: (existing?.filePaths ?? []).joined(separator: ", "))
        _tagsText = State(initialValue: (existing?.tags ?? []).joined(separator: ", "))
    }

    private static func categorySlug(_ c: FfiMemoryCategory) -> String {
        switch c {
        case .architecture: return "architecture"
        case .convention: return "convention"
        case .debugging: return "debugging"
        case .workflow: return "workflow"
        case .decision: return "decision"
        case .preference: return "preference"
        }
    }

    private static func statusSlug(_ s: FfiMemoryStatus) -> String {
        switch s {
        case .confirmed: return "confirmed"
        case .hypothesis: return "hypothesis"
        case .needsRevalidation: return "needs_revalidation"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("Add Project Memory") : OrbitL10n.tr("Edit Project Memory"))
                .font(.headline)
            Form {
                TextField(OrbitL10n.tr("Title"), text: $title)
                Picker(OrbitL10n.tr("Category"), selection: $category) {
                    Text("Architecture").tag("architecture")
                    Text("Convention").tag("convention")
                    Text("Debugging").tag("debugging")
                    Text("Workflow").tag("workflow")
                    Text("Decision").tag("decision")
                    Text("Preference").tag("preference")
                }
                Picker(OrbitL10n.tr("Status"), selection: $status) {
                    Text(OrbitL10n.tr("Confirmed")).tag("confirmed")
                    Text(OrbitL10n.tr("Hypothesis")).tag("hypothesis")
                    Text(OrbitL10n.tr("Needs Revalidation")).tag("needs_revalidation")
                }
                TextField(OrbitL10n.tr("Related File Paths (comma-separated)"), text: $filePathsText)
                TextField(OrbitL10n.tr("Tags (comma-separated)"), text: $tagsText)
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Memory Content"))
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $content)
                        .font(.system(size: 12))
                        .frame(minHeight: 120)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Save Memory")) {
                    let paths = filePathsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    let tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    let req = WireUpsertProjectMemoryRequest(
                        host_id: hostId,
                        cwd: cwd,
                        id: existing?.id,
                        title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                        content: content.trimmingCharacters(in: .whitespacesAndNewlines),
                        category: category,
                        status: status,
                        file_paths: paths,
                        tags: tags
                    )
                    onSave(req)
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520, height: 500)
    }
}

// MARK: Context Tab 3 — Orchestration Skills & Managed Skills CRUD / Import / Fork

private struct SkillsManagementTab: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String

    @Environment(\.orbitPalette) private var palette

    @State private var skills: [FfiManagedSkillRecord] = []
    @State private var searchQuery: String = ""
    @State private var sourceFilter: String = "all"
    @State private var isLoading: Bool = false
    @State private var isSyncingOrchestration: Bool = false
    @State private var errorMessage: String?

    @State private var isCreateOrEditSheetOpen: Bool = false
    @State private var editorInitialSkill: FfiManagedSkillRecord?
    @State private var editorInitialContent: String = ""
    @State private var editorInitialEtag: String?
    @State private var editorIsFork: Bool = false
    @State private var isImportSheetOpen: Bool = false
    @State private var deleteTarget: FfiManagedSkillRecord?

    private static let bundledOrchestrationSkills: [(id: String, name: String, slash: String, desc: String)] = [
        ("orbit-orchestrate", "Orbit Orchestrate", "/orbit", "Decompose complex work across specialist subagents."),
        ("orbit-handoff", "Orbit Handoff", "/orbit-handoff", "Summarize session context cleanly for seamless handoff."),
        ("orbit-committee", "Orbit Committee", "/orbit-committee", "Multi-model committee review and consensus synthesis."),
        ("orbit-advisor", "Orbit Advisor", "/orbit-advisor", "High-rigor second opinion on architecture & safety."),
    ]

    private var filteredSkills: [FfiManagedSkillRecord] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return skills.filter { skill in
            if sourceFilter != "all" && skillSourceSlug(skill.source) != sourceFilter {
                return false
            }
            guard !q.isEmpty else { return true }
            return skill.name.lowercased().contains(q)
                || skill.slug.lowercased().contains(q)
                || skill.description.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let errorMessage {
                ExtErrorBanner(
                    message: errorMessage,
                    onRetry: { Task { @MainActor in await loadSkills() } },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            Form {
                Section {
                    HStack {
                        Text(OrbitL10n.tr("Sync Orbit's built-in orchestration skills to Claude Code, Codex, and Antigravity skill folders on this host."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            Task { @MainActor in await syncAllBundledOrchestrationSkills() }
                        } label: {
                            if isSyncingOrchestration {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(OrbitL10n.tr("Sync All Bundled"), systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .controlSize(.small)
                        .disabled(isSyncingOrchestration)
                    }
                    ForEach(Self.bundledOrchestrationSkills, id: \.id) { bundled in
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.accentSky)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(bundled.name).font(.system(size: 13, weight: .medium))
                                    ExtStatusBadge(text: bundled.slash, tone: .info)
                                }
                                Text(bundled.desc).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text(OrbitL10n.tr("Bundled Orchestration Skills"))
                }

                Section {
                    HStack(spacing: 8) {
                        TextField(OrbitL10n.tr("Search skills…"), text: $searchQuery)
                            .textFieldStyle(.roundedBorder)
                        Picker(OrbitL10n.tr("Source"), selection: $sourceFilter) {
                            Text(OrbitL10n.tr("All Sources")).tag("all")
                            Text("Orbit User").tag("orbit_user")
                            Text("Orbit Project").tag("orbit_project")
                            Text("Claude").tag("claude_user")
                            Text("Codex").tag("codex_user")
                            Text("Antigravity").tag("antigravity_user")
                            Text("Built-in").tag("builtin")
                        }
                        .labelsHidden()
                        .frame(width: 145)

                        Button(OrbitL10n.tr("Import…")) {
                            isImportSheetOpen = true
                        }
                        .controlSize(.small)

                        Button {
                            editorInitialSkill = nil
                            editorInitialContent = "# Skill Title\n\nDescribe when and how the agent should apply this skill.\n"
                            editorInitialEtag = nil
                            editorIsFork = false
                            isCreateOrEditSheetOpen = true
                        } label: {
                            Label(OrbitL10n.tr("New Skill"), systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if filteredSkills.isEmpty {
                        Text(isLoading
                             ? OrbitL10n.tr("Loading managed skills…")
                             : OrbitL10n.tr("No managed skills match your filter."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredSkills, id: \.id) { skill in
                            HStack(spacing: 10) {
                                Toggle("", isOn: Binding(
                                    get: { skill.enabled },
                                    set: { next in
                                        Task { @MainActor in await toggleSkill(skill, enabled: next) }
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(skill.name).font(.system(size: 13, weight: .semibold))
                                        ExtStatusBadge(text: skillSourceLabel(skill.source))
                                        ExtStatusBadge(text: "~\(skill.approxTokens) tok", tone: .info)
                                        if skill.isCommand {
                                            ExtStatusBadge(text: "/\(skill.slug)", tone: .success)
                                        }
                                    }
                                    if !skill.description.isEmpty {
                                        Text(skill.description)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                if skill.editable {
                                    Button(OrbitL10n.tr("Edit")) {
                                        Task { @MainActor in await openSkillEditor(skill, isFork: false) }
                                    }
                                    .controlSize(.small)
                                    Button(role: .destructive) {
                                        deleteTarget = skill
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .controlSize(.small)
                                } else {
                                    Button(OrbitL10n.tr("Fork to Orbit")) {
                                        Task { @MainActor in await openSkillEditor(skill, isFork: true) }
                                    }
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                } header: {
                    Text(OrbitL10n.fmt("Managed Skills (%d)", filteredSkills.count))
                }
            }
            .formStyle(.grouped)
        }
        .task(id: "\(hostId)::\(cwd)") {
            await loadSkills()
        }
        .sheet(isPresented: $isCreateOrEditSheetOpen) {
            ManagedSkillEditorSheet(
                hostId: hostId,
                cwd: cwd,
                existing: editorInitialSkill,
                initialContent: editorInitialContent,
                initialEtag: editorInitialEtag,
                isFork: editorIsFork
            ) { req in
                Task { @MainActor in
                    await upsertSkill(req)
                    isCreateOrEditSheetOpen = false
                }
            } onCancel: {
                isCreateOrEditSheetOpen = false
            }
        }
        .sheet(isPresented: $isImportSheetOpen) {
            ImportManagedSkillSheet(hostId: hostId, cwd: cwd) { req in
                Task { @MainActor in
                    await importSkill(req)
                    isImportSheetOpen = false
                }
            } onCancel: {
                isImportSheetOpen = false
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Managed Skill?"),
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = deleteTarget {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteSkill(target) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteTarget = nil }
        }
    }

    private func skillSourceSlug(_ s: FfiSkillSource) -> String {
        switch s {
        case .orbitUser: return "orbit_user"
        case .orbitProject: return "orbit_project"
        case .claudeUser: return "claude_user"
        case .claudeProject: return "claude_project"
        case .codexUser: return "codex_user"
        case .antigravityUser: return "antigravity_user"
        case .builtin: return "builtin"
        }
    }

    private func skillSourceLabel(_ s: FfiSkillSource) -> String {
        switch s {
        case .orbitUser: return "Orbit User"
        case .orbitProject: return "Orbit Project"
        case .claudeUser: return "Claude User"
        case .claudeProject: return "Claude Project"
        case .codexUser: return "Codex"
        case .antigravityUser: return "Antigravity"
        case .builtin: return "Built-in"
        }
    }

    private func loadSkills() async {
        guard let core = store.session?.core else { return }
        isLoading = true
        errorMessage = nil
        let hid = hostId
        let targetCwd: String? = cwd.isEmpty ? nil : cwd
        do {
            skills = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listManagedSkills(hostId: hid, cwd: targetCwd)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func syncAllBundledOrchestrationSkills() async {
        guard let desktop = store.session?.desktop else { return }
        isSyncingOrchestration = true
        defer { isSyncingOrchestration = false }
        let hid = hostId
        let ids = Self.bundledOrchestrationSkills.map(\.id)
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.syncOrchestrationSkills(hostId: hid, skillIds: ids)
            }
            await loadSkills()
            store.showToast(OrbitL10n.tr("Synced bundled orchestration skills"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func toggleSkill(_ skill: FfiManagedSkillRecord, enabled: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        let hid = hostId
        let targetCwd: String? = cwd.isEmpty ? nil : cwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.toggleManagedSkillJson(hostId: hid, skillId: skill.id, enabled: enabled, cwd: targetCwd)
            }
            await loadSkills()
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func openSkillEditor(_ skill: FfiManagedSkillRecord, isFork: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        let hid = hostId
        let targetCwd: String? = cwd.isEmpty ? nil : cwd
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.readManagedSkillJson(hostId: hid, skillId: skill.id, cwd: targetCwd)
            }
            if let data = raw.data(using: .utf8) {
                let view = try JSONDecoder().decode(WireManagedSkillContent.self, from: data)
                editorInitialSkill = skill
                editorInitialContent = view.content
                editorInitialEtag = isFork ? nil : view.etag
                editorIsFork = isFork
                isCreateOrEditSheetOpen = true
            }
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upsertSkill(_ req: WireUpsertManagedSkillRequest) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let data = try JSONEncoder().encode(req)
            guard let json = String(data: data, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertManagedSkillJson(reqJson: json)
            }
            await loadSkills()
            store.showToast(OrbitL10n.tr("Saved managed skill"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func importSkill(_ req: WireImportManagedSkillRequest) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let data = try JSONEncoder().encode(req)
            guard let json = String(data: data, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.importManagedSkillJson(reqJson: json)
            }
            await loadSkills()
            store.showToast(OrbitL10n.tr("Imported skill"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deleteSkill(_ skill: FfiManagedSkillRecord) async {
        guard let desktop = store.session?.desktop else { return }
        defer { deleteTarget = nil }
        let hid = hostId
        let targetCwd: String? = cwd.isEmpty ? nil : cwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteManagedSkillJson(hostId: hid, skillId: skill.id, cwd: targetCwd)
            }
            await loadSkills()
            store.showToast(OrbitL10n.tr("Deleted skill"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct ManagedSkillEditorSheet: View {
    let hostId: String
    let cwd: String
    let existing: FfiManagedSkillRecord?
    let initialEtag: String?
    let isFork: Bool
    let onSave: (WireUpsertManagedSkillRequest) -> Void
    let onCancel: () -> Void

    @State private var scope: String
    @State private var name: String
    @State private var slug: String
    @State private var description: String
    @State private var enabled: Bool
    @State private var content: String

    init(
        hostId: String,
        cwd: String,
        existing: FfiManagedSkillRecord?,
        initialContent: String,
        initialEtag: String?,
        isFork: Bool,
        onSave: @escaping (WireUpsertManagedSkillRequest) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostId = hostId
        self.cwd = cwd
        self.existing = existing
        self.initialEtag = initialEtag
        self.isFork = isFork
        self.onSave = onSave
        self.onCancel = onCancel
        _scope = State(initialValue: existing?.source == .orbitProject ? "project" : "user")
        _name = State(initialValue: isFork ? "\(existing?.name ?? "Skill") (Custom)" : (existing?.name ?? ""))
        _slug = State(initialValue: isFork ? "\(existing?.slug ?? "skill")-custom" : (existing?.slug ?? ""))
        _description = State(initialValue: existing?.description ?? "")
        _enabled = State(initialValue: existing?.enabled ?? true)
        _content = State(initialValue: initialContent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isFork ? OrbitL10n.tr("Fork Skill to Orbit") : (existing == nil ? OrbitL10n.tr("New Managed Skill") : OrbitL10n.tr("Edit Managed Skill")))
                .font(.headline)

            Form {
                Picker(OrbitL10n.tr("Target Scope"), selection: $scope) {
                    Text(OrbitL10n.tr("User (~/.orbit/skills)")).tag("user")
                    Text(OrbitL10n.tr("Project (.orbit/skills)")).tag("project")
                }
                TextField(OrbitL10n.tr("Name"), text: $name)
                    .onChange(of: name) { _, next in
                        if existing == nil {
                            slug = ExtensionsContextHelper.slugify(next)
                        }
                    }
                TextField(OrbitL10n.tr("Slug"), text: $slug)
                TextField(OrbitL10n.tr("Description"), text: $description)
                Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)
                VStack(alignment: .leading, spacing: 4) {
                    Text("SKILL.md").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $content)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 170)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Save Skill")) {
                    let cleanSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
                    let req = WireUpsertManagedSkillRequest(
                        host_id: hostId,
                        scope: scope,
                        cwd: scope == "project" && !cwd.isEmpty ? cwd : nil,
                        slug: cleanSlug,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                        content: content,
                        enabled: enabled,
                        expected_etag: initialEtag,
                        create_only: existing == nil || isFork
                    )
                    onSave(req)
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: 560)
    }
}

private struct ImportManagedSkillSheet: View {
    let hostId: String
    let cwd: String
    let onImport: (WireImportManagedSkillRequest) -> Void
    let onCancel: () -> Void

    @State private var scope: String = "user"
    @State private var slugOverride: String = ""
    @State private var sourceMarkdownOrPath: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Import Managed Skill"))
                .font(.headline)
            Form {
                Picker(OrbitL10n.tr("Target Scope"), selection: $scope) {
                    Text(OrbitL10n.tr("User (~/.orbit/skills)")).tag("user")
                    Text(OrbitL10n.tr("Project (.orbit/skills)")).tag("project")
                }
                TextField(OrbitL10n.tr("Slug Override (optional)"), text: $slugOverride)
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Paste SKILL.md Markdown or Host File Path"))
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $sourceMarkdownOrPath)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 160)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Import")) {
                    let cleanSlug = slugOverride.trimmingCharacters(in: .whitespacesAndNewlines)
                    let req = WireImportManagedSkillRequest(
                        host_id: hostId,
                        scope: scope,
                        cwd: scope == "project" && !cwd.isEmpty ? cwd : nil,
                        source_markdown_or_path: sourceMarkdownOrPath.trimmingCharacters(in: .whitespacesAndNewlines),
                        slug_override: cleanSlug.isEmpty ? nil : cleanSlug,
                        expected_etag: nil,
                        create_only: false
                    )
                    onImport(req)
                }
                .buttonStyle(.borderedProminent)
                .disabled(sourceMarkdownOrPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520, height: 460)
    }
}

// MARK: Context Tab 4 — Lifecycle Hooks (Project Trust, 8 Events, CRUD & Dry-Run Test with Stdout/Stderr)

private struct LifecycleHooksTab: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String

    @Environment(\.orbitPalette) private var palette

    @State private var snapshot: WireLifecycleHooksSnapshot?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var isEditorOpen: Bool = false
    @State private var editingHook: WireLifecycleHookRule?
    @State private var testingHook: WireLifecycleHookRule?
    @State private var deleteTarget: WireLifecycleHookRule?
    @State private var isConfirmingTrustProjectHooks: Bool = false
    @State private var isLogsExpanded: Bool = false

    fileprivate static let canonicalHookEvents: [(slug: String, label: String, samplePayload: String)] = [
        ("session_start", "Session Start", "{\n  \"provider\": \"codex\",\n  \"target\": \"codex\"\n}"),
        ("pre_prompt_submit", "Pre-Prompt Submit", "{\n  \"provider\": \"claude_code\",\n  \"prompt\": \"Dry-run prompt\"\n}"),
        ("pre_tool_use", "Pre-Tool Use", "{\n  \"tool_name\": \"shell\",\n  \"target\": \"Bash\",\n  \"tool_input\": { \"command\": \"cargo test\" }\n}"),
        ("post_tool_use", "Post-Tool Use", "{\n  \"tool_name\": \"shell\",\n  \"target\": \"Bash\",\n  \"status\": \"completed\",\n  \"exit_code\": 0\n}"),
        ("post_file_edit", "Post-File Edit", "{\n  \"path\": \"src/lib.rs\",\n  \"target\": \"src/lib.rs\"\n}"),
        ("notification", "Notification", "{\n  \"kind\": \"awaiting_permission\",\n  \"message\": \"Awaiting tool approval\"\n}"),
        ("turn_stop", "Turn Stop", "{\n  \"provider\": \"claude_code\",\n  \"target\": \"claude_code\"\n}"),
        ("session_end", "Session End", "{\n  \"provider\": \"claude_code\",\n  \"reason\": \"archived\"\n}"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            if let errorMessage {
                ExtErrorBanner(
                    message: errorMessage,
                    onRetry: { Task { @MainActor in await loadHooks() } },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            Form {
                if !cwd.isEmpty {
                    let trusted = snapshot?.project_hooks_trusted ?? false
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: trusted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(trusted ? palette.direct : palette.warning)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(trusted
                                     ? OrbitL10n.tr("Project Hooks Trusted")
                                     : OrbitL10n.tr("Project Hooks Untrusted (Blocked)"))
                                    .font(.system(size: 13, weight: .semibold))
                                Text(OrbitPathLogic.compactPath(cwd))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(trusted ? OrbitL10n.tr("Revoke Trust") : OrbitL10n.tr("Trust Project Hooks")) {
                                if trusted {
                                    Task { @MainActor in await setProjectTrust(false) }
                                } else {
                                    isConfirmingTrustProjectHooks = true
                                }
                            }
                            .controlSize(.small)

                            Button {
                                editingHook = nil
                                isEditorOpen = true
                            } label: {
                                Label(OrbitL10n.tr("New Hook"), systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    } header: {
                        Text(OrbitL10n.tr("Project Hooks Security Posture"))
                    }
                }

                let hooks = snapshot?.hooks ?? []
                ForEach(Self.canonicalHookEvents, id: \.slug) { ev in
                    let group = hooks.filter { $0.event == ev.slug }
                    if !group.isEmpty {
                        Section {
                            ForEach(group) { hook in
                                hookRow(hook)
                            }
                        } header: {
                            Text("\(ev.label) (\(group.count))")
                        }
                    }
                }

                if hooks.isEmpty {
                    Section {
                        HStack {
                            Text(isLoading
                                 ? OrbitL10n.tr("Loading lifecycle hooks…")
                                 : OrbitL10n.tr("No lifecycle hooks configured across the 8 hook events yet."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(OrbitL10n.tr("Add First Hook")) {
                                editingHook = nil
                                isEditorOpen = true
                            }
                            .controlSize(.small)
                        }
                    }
                }

                let executions = snapshot?.recent_executions ?? []
                Section {
                    DisclosureGroup(
                        OrbitL10n.fmt("Recent Hook Executions (%d)", executions.count),
                        isExpanded: $isLogsExpanded
                    ) {
                        if executions.isEmpty {
                            Text(OrbitL10n.tr("No recent hook runs recorded."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(executions) { exec in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        ExtStatusBadge(
                                            text: exec.decision.uppercased(),
                                            tone: exec.decision == "allow" ? .success : (exec.decision == "block" ? .danger : .warning)
                                        )
                                        Text(exec.hook_name).font(.system(size: 12, weight: .semibold))
                                        ExtStatusBadge(text: exec.event)
                                        if let code = exec.exit_code {
                                            Text("exit \(code)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text("\(exec.duration_ms)ms · \(ExtensionsContextHelper.formatRelativeMs(exec.executed_at_ms))")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    if let out = exec.stdout_preview, !out.isEmpty {
                                        Text("stdout: \(out)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(3)
                                    }
                                    if let err = exec.stderr_preview, !err.isEmpty {
                                        Text("stderr: \(err)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.danger)
                                            .lineLimit(3)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .confirmationDialog(
                OrbitL10n.tr("Trust Project Hooks?"),
                isPresented: $isConfirmingTrustProjectHooks,
                titleVisibility: .visible
            ) {
                Button(OrbitL10n.tr("Trust Project Hooks"), role: .destructive) {
                    Task { @MainActor in await setProjectTrust(true) }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    isConfirmingTrustProjectHooks = false
                }
            } message: {
                Text(
                    OrbitL10n.fmt(
                        "Trusting .orbit/hooks.json in %@ allows repository-defined shell commands and webhooks to run automatically on agent lifecycle events. Only trust repositories you have audited.",
                        OrbitPathLogic.compactPath(cwd)
                    )
                )
            }
        }
        .task(id: "\(hostId)::\(cwd)") {
            await loadHooks()
        }
        .sheet(isPresented: $isEditorOpen) {
            LifecycleHookEditorSheet(hasProjectCwd: !cwd.isEmpty, existing: editingHook) { rule in
                Task { @MainActor in
                    await upsertHook(rule)
                    isEditorOpen = false
                }
            } onCancel: {
                isEditorOpen = false
            }
        }
        .sheet(item: $testingHook) { hook in
            LifecycleHookTestSheet(store: store, hostId: hostId, cwd: cwd.isEmpty ? nil : cwd, hook: hook) {
                testingHook = nil
                Task { @MainActor in await loadHooks() }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Lifecycle Hook?"),
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let hook = deleteTarget {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteHook(hook) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteTarget = nil }
        }
    }

    private func hookRow(_ hook: WireLifecycleHookRule) -> some View {
        let preview: String = {
            switch hook.action {
            case let .command(cmd, args, _): return ([cmd] + args).joined(separator: " ")
            case let .httpWebhook(url, _): return "POST \(url)"
            }
        }()

        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { hook.enabled },
                set: { next in
                    var updated = hook
                    updated.enabled = next
                    Task { @MainActor in await upsertHook(updated) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(hook.name).font(.system(size: 13, weight: .semibold))
                    ExtStatusBadge(text: hook.scope == "project_orbit" ? "Project" : "Global")
                    if let matcher = hook.matcher, !matcher.isEmpty {
                        ExtStatusBadge(text: matcher, tone: .info)
                    }
                    ExtStatusBadge(text: "\(hook.timeout_ms)ms")
                }
                Text(preview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(OrbitL10n.tr("Test")) {
                testingHook = hook
            }
            .controlSize(.small)
            Button(OrbitL10n.tr("Edit")) {
                editingHook = hook
                isEditorOpen = true
            }
            .controlSize(.small)
            Button(role: .destructive) {
                deleteTarget = hook
            } label: {
                Image(systemName: "trash")
            }
            .controlSize(.small)
        }
        .padding(.vertical, 3)
    }

    private func loadHooks() async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        errorMessage = nil
        let hid = hostId
        let targetCwd: String? = cwd.isEmpty ? nil : cwd
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listLifecycleHooksJson(hostId: hid, cwd: targetCwd)
            }
            if let data = raw.data(using: .utf8) {
                snapshot = try JSONDecoder().decode(WireLifecycleHooksSnapshot.self, from: data)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func setProjectTrust(_ trusted: Bool) async {
        guard let desktop = store.session?.desktop, !cwd.isEmpty else { return }
        let hid = hostId
        let targetCwd = cwd
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.setProjectHooksTrustJson(hostId: hid, cwd: targetCwd, trusted: trusted)
            }
            if let data = raw.data(using: .utf8),
               let updated = try? JSONDecoder().decode(WireLifecycleHooksSnapshot.self, from: data) {
                snapshot = updated
            } else {
                await loadHooks()
            }
            store.showToast(
                trusted ? OrbitL10n.tr("Trusted project hooks") : OrbitL10n.tr("Revoked project hook trust"),
                style: trusted ? .success : .warning
            )
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upsertHook(_ rule: WireLifecycleHookRule) async {
        guard let desktop = store.session?.desktop else { return }
        let hid = hostId
        let targetCwd: String? = cwd.isEmpty ? nil : cwd
        do {
            let data = try JSONEncoder().encode(rule)
            guard let hookJson = String(data: data, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertLifecycleHookJson(hostId: hid, cwd: targetCwd, hookJson: hookJson)
            }
            if let rData = raw.data(using: .utf8),
               let updated = try? JSONDecoder().decode(WireLifecycleHooksSnapshot.self, from: rData) {
                snapshot = updated
            } else {
                await loadHooks()
            }
            store.showToast(OrbitL10n.tr("Saved lifecycle hook"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deleteHook(_ hook: WireLifecycleHookRule) async {
        guard let desktop = store.session?.desktop else { return }
        defer { deleteTarget = nil }
        let hid = hostId
        let targetCwd: String? = cwd.isEmpty ? nil : cwd
        let scopeJson = ExtensionsContextHelper.jsonQuoted(hook.scope)
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteLifecycleHookJson(
                    hostId: hid,
                    cwd: targetCwd,
                    hookId: hook.id,
                    scopeJson: scopeJson
                )
            }
            await loadHooks()
            store.showToast(OrbitL10n.tr("Deleted lifecycle hook"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct LifecycleHookEditorSheet: View {
    let hasProjectCwd: Bool
    let existing: WireLifecycleHookRule?
    let onSave: (WireLifecycleHookRule) -> Void
    let onCancel: () -> Void

    @State private var scope: String
    @State private var event: String
    @State private var name: String
    @State private var description: String
    @State private var matcher: String
    @State private var timeoutMs: String
    @State private var enabled: Bool
    @State private var actionKind: String
    @State private var command: String
    @State private var argsText: String
    @State private var envText: String
    @State private var webhookUrl: String
    @State private var headersText: String

    init(
        hasProjectCwd: Bool,
        existing: WireLifecycleHookRule?,
        onSave: @escaping (WireLifecycleHookRule) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hasProjectCwd = hasProjectCwd
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _scope = State(initialValue: existing?.scope ?? (hasProjectCwd ? "project_orbit" : "user_global"))
        _event = State(initialValue: existing?.event ?? "pre_tool_use")
        _name = State(initialValue: existing?.name ?? "")
        _description = State(initialValue: existing?.description ?? "")
        _matcher = State(initialValue: existing?.matcher ?? "")
        _timeoutMs = State(initialValue: "\(existing?.timeout_ms ?? 10_000)")
        _enabled = State(initialValue: existing?.enabled ?? true)

        if let existing {
            switch existing.action {
            case let .command(cmd, args, env):
                _actionKind = State(initialValue: "command")
                _command = State(initialValue: cmd)
                _argsText = State(initialValue: args.joined(separator: "\n"))
                _envText = State(initialValue: ExtensionsContextHelper.formatKeyValueLines(env, separator: "="))
                _webhookUrl = State(initialValue: "")
                _headersText = State(initialValue: "")
            case let .httpWebhook(url, headers):
                _actionKind = State(initialValue: "http_webhook")
                _command = State(initialValue: "")
                _argsText = State(initialValue: "")
                _envText = State(initialValue: "")
                _webhookUrl = State(initialValue: url)
                _headersText = State(initialValue: ExtensionsContextHelper.formatKeyValueLines(headers, separator: ": "))
            }
        } else {
            _actionKind = State(initialValue: "command")
            _command = State(initialValue: "")
            _argsText = State(initialValue: "")
            _envText = State(initialValue: "")
            _webhookUrl = State(initialValue: "")
            _headersText = State(initialValue: "")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("New Lifecycle Hook") : OrbitL10n.tr("Edit Lifecycle Hook"))
                .font(.headline)

            Form {
                TextField(OrbitL10n.tr("Hook Name"), text: $name)
                Picker(OrbitL10n.tr("Scope"), selection: $scope) {
                    Text(OrbitL10n.tr("User Global")).tag("user_global")
                    if hasProjectCwd {
                        Text(OrbitL10n.tr("Project (.orbit/hooks.json)")).tag("project_orbit")
                    }
                }
                Picker(OrbitL10n.tr("Lifecycle Event"), selection: $event) {
                    ForEach(LifecycleHooksTab.canonicalHookEvents, id: \.slug) { ev in
                        Text(ev.label).tag(ev.slug)
                    }
                }
                TextField(OrbitL10n.tr("Matcher (regex/glob, optional)"), text: $matcher)
                TextField(OrbitL10n.tr("Timeout (ms, 100–30000)"), text: $timeoutMs)
                TextField(OrbitL10n.tr("Description (optional)"), text: $description)
                Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)

                Picker(OrbitL10n.tr("Action Type"), selection: $actionKind) {
                    Text(OrbitL10n.tr("Shell Command")).tag("command")
                    Text(OrbitL10n.tr("HTTP Webhook")).tag("http_webhook")
                }
                .pickerStyle(.segmented)

                if actionKind == "command" {
                    TextField(OrbitL10n.tr("Executable (e.g. rustfmt, sh)"), text: $command)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Arguments (one per line)")).font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $argsText).font(.system(size: 12, design: .monospaced)).frame(minHeight: 56)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Environment (KEY=VALUE per line)")).font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $envText).font(.system(size: 12, design: .monospaced)).frame(minHeight: 56)
                    }
                } else {
                    TextField(OrbitL10n.tr("Webhook URL (https://…)"), text: $webhookUrl)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("HTTP Headers (Header: Value per line)")).font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $headersText).font(.system(size: 12, design: .monospaced)).frame(minHeight: 64)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                Button(OrbitL10n.tr("Save Hook")) {
                    let parsedTimeout = UInt64(timeoutMs.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 10_000
                    let boundedTimeout = min(30_000, max(100, parsedTimeout))
                    let action: WireHookAction
                    if actionKind == "command" {
                        let args = argsText.split(whereSeparator: \.isNewline)
                            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        let env = ExtensionsContextHelper.parseKeyValueLines(envText, separator: "=")
                        action = .command(command: command.trimmingCharacters(in: .whitespacesAndNewlines), args: args, env: env)
                    } else {
                        let headers = ExtensionsContextHelper.parseKeyValueLines(headersText, separator: ":")
                        action = .httpWebhook(url: webhookUrl.trimmingCharacters(in: .whitespacesAndNewlines), headers: headers)
                    }
                    let cleanMatcher = matcher.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
                    let rule = WireLifecycleHookRule(
                        id: existing?.id ?? "hk_\(UUID().uuidString.prefix(8).lowercased())",
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        scope: scope,
                        event: event,
                        matcher: cleanMatcher.isEmpty ? nil : cleanMatcher,
                        action: action,
                        timeout_ms: boundedTimeout,
                        enabled: enabled,
                        trusted: existing?.trusted ?? true,
                        description: cleanDesc.isEmpty ? nil : cleanDesc
                    )
                    onSave(rule)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 540, height: 600)
    }

    private var canSubmit: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if actionKind == "command" {
            return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !webhookUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct LifecycleHookTestSheet: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String?
    let hook: WireLifecycleHookRule
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var samplePayloadJson: String
    @State private var isRunning: Bool = false
    @State private var testRecord: WireHookExecutionRecord?
    @State private var testError: String?

    init(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String?,
        hook: WireLifecycleHookRule,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.hostId = hostId
        self.cwd = cwd
        self.hook = hook
        self.onDismiss = onDismiss
        let defaultSample = LifecycleHooksTab.canonicalHookEvents
            .first(where: { $0.slug == hook.event })?.samplePayload ?? "{}"
        _samplePayloadJson = State(initialValue: defaultSample)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.fmt("Test Hook · %@", hook.name))
                        .font(.headline)
                    Text(hook.event)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(OrbitL10n.tr("Close"), action: onDismiss)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Sample Event Payload (JSON)"))
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $samplePayloadJson)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: 110)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
            }

            HStack {
                Button {
                    Task { @MainActor in await runDryRunTest() }
                } label: {
                    if isRunning {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(OrbitL10n.tr("Run Dry-Run Test"), systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRunning)
                Spacer()
            }

            if let testError {
                ExtErrorBanner(message: testError)
            }

            if let rec = testRecord {
                OrbitMacSurfaceCard(cornerRadius: 10) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ExtStatusBadge(
                                text: rec.decision.uppercased(),
                                tone: rec.decision == "allow" ? .success : (rec.decision == "block" ? .danger : .warning)
                            )
                            if let code = rec.exit_code {
                                ExtStatusBadge(text: "exit \(code)", tone: code == 0 ? .success : .danger)
                            }
                            ExtStatusBadge(text: "\(rec.duration_ms) ms", tone: .info)
                            Spacer()
                        }
                        if let reason = rec.reason, !reason.isEmpty {
                            Text(reason).font(.system(size: 12)).foregroundStyle(palette.fgPrimary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("stdout").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary)
                            ScrollView {
                                Text(verbatim: (rec.stdout_preview?.isEmpty == false) ? (rec.stdout_preview ?? "") : "(empty)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(height: 70)
                            .padding(6)
                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("stderr").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary)
                            ScrollView {
                                Text(verbatim: (rec.stderr_preview?.isEmpty == false) ? (rec.stderr_preview ?? "") : "(empty)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle((rec.stderr_preview?.isEmpty == false) ? palette.danger : palette.fgMuted)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(height: 70)
                            .padding(6)
                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    .padding(12)
                }
            }
        }
        .padding(20)
        .frame(width: 560, height: 540)
    }

    private func runDryRunTest() async {
        guard let desktop = store.session?.desktop else { return }
        isRunning = true
        testError = nil
        defer { isRunning = false }
        let hid = hostId
        let targetCwd = cwd
        let hookId = hook.id
        let payload = samplePayloadJson
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.testLifecycleHookJson(
                    hostId: hid,
                    cwd: targetCwd,
                    hookId: hookId,
                    samplePayloadJson: payload
                )
            }
            if let data = raw.data(using: .utf8) {
                testRecord = try JSONDecoder().decode(WireHookExecutionRecord.self, from: data)
            }
        } catch {
            testError = error.localizedDescription
        }
    }
}

// MARK: - 9. OrbitMacSettingsAutomationsOverviewView (Settings Summary + Workbench Launcher)

public struct OrbitMacSettingsAutomationsOverviewView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    let onOpenFullAutomations: () -> Void

    @Environment(\.orbitPalette) private var palette

    @State private var eventTriggers: [WireEventTriggerSummary] = []
    @State private var isLoadingTriggers: Bool = false
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        hostId: String?,
        onOpenFullAutomations: @escaping () -> Void
    ) {
        self.store = store
        self.hostId = hostId
        self.onOpenFullAutomations = onOpenFullAutomations
    }

    private var resolvedHostId: String? {
        ExtensionsContextHelper.resolveHostId(explicit: hostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    public var body: some View {
        Group {
            if let hid = resolvedHostId {
                let schedules = hostDetail?.schedules ?? []
                let goals = hostDetail?.goalRuns ?? []
                let timers = hostDetail?.conditionalTimers ?? []
                let monitors = hostDetail?.monitorWatches ?? []
                let workflows = hostDetail?.workflowRuns ?? []

                let activeSchedules = schedules.filter { $0.status == .active }.count
                let enabledTriggers = eventTriggers.filter(\.enabled).count
                let activeGoals = goals.filter { $0.status == .running || $0.status == .verifying || $0.status == .paused }.count
                let armedTimers = timers.filter { $0.state == .armed }.count
                let runningWorkflows = workflows.filter { $0.status == .running || $0.status == .pending }.count

                Form {
                    Section {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(OrbitL10n.tr("Automations Workbench"))
                                    .font(.system(size: 14, weight: .semibold))
                                Text(OrbitL10n.tr("Create cron schedules, webhook/GitHub event triggers, conditional timers, autonomous goals, and Best-of-N / Batch / DAG workflows."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                onOpenFullAutomations()
                            } label: {
                                Label(OrbitL10n.tr("Open Automations Workbench →"), systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 4)

                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5),
                            spacing: 8
                        ) {
                            overviewStatTile(label: OrbitL10n.tr("Schedules"), active: activeSchedules, total: schedules.count)
                            overviewStatTile(label: OrbitL10n.tr("Triggers"), active: enabledTriggers, total: eventTriggers.count)
                            overviewStatTile(label: OrbitL10n.tr("Goals"), active: activeGoals, total: goals.count)
                            overviewStatTile(label: OrbitL10n.tr("Timers"), active: armedTimers, total: timers.count)
                            overviewStatTile(label: OrbitL10n.tr("Workflows"), active: runningWorkflows, total: workflows.count)
                        }
                        .padding(.vertical, 4)

                        if let errorMessage {
                            ExtErrorBanner(message: errorMessage, onDismiss: { self.errorMessage = nil })
                        }
                    } header: {
                        HStack {
                            Text(OrbitL10n.tr("Host Automations Summary"))
                            Spacer()
                            if let name = hostDetail?.host.displayName {
                                ExtStatusBadge(text: name, tone: .info)
                            }
                            if isLoadingTriggers {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }

                    Section {
                        if schedules.isEmpty {
                            Text(OrbitL10n.tr("No scheduled jobs configured on this host."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(schedules.prefix(4)) { schedule in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(schedule.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                        Text(schedule.cronExpr)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    ExtStatusBadge(
                                        text: schedule.status == .active ? OrbitL10n.tr("Active") : OrbitL10n.tr("Paused"),
                                        tone: schedule.status == .active ? .success : .warning
                                    )
                                    Button(OrbitL10n.tr("Run")) {
                                        Task { @MainActor in await store.runScheduleOnce(schedule, hostId: hid) }
                                    }
                                    .controlSize(.small)
                                    Button(schedule.status == .active ? OrbitL10n.tr("Pause") : OrbitL10n.tr("Resume")) {
                                        Task { @MainActor in await store.toggleSchedulePaused(schedule, hostId: hid) }
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    } header: {
                        Text(OrbitL10n.fmt("Schedules (%d)", schedules.count))
                    }

                    Section {
                        if eventTriggers.isEmpty {
                            Text(OrbitL10n.tr("No webhook or polling event triggers configured."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(eventTriggers.prefix(4)) { trigger in
                                HStack {
                                    Text(trigger.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    ExtStatusBadge(text: trigger.source, tone: .info)
                                    Spacer()
                                    ExtStatusBadge(
                                        text: trigger.enabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Disabled"),
                                        tone: trigger.enabled ? .success : .neutral
                                    )
                                }
                            }
                        }
                    } header: {
                        Text(OrbitL10n.fmt("Event Triggers (%d)", eventTriggers.count))
                    }

                    Section {
                        if goals.isEmpty && timers.isEmpty && monitors.isEmpty && workflows.isEmpty {
                            Text(OrbitL10n.tr("No active goals, timers, monitors, or workflows."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(goals.prefix(3), id: \.goalId) { goal in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(goal.objective).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                        Text("Goal · Iter \(goal.currentIteration)/\(goal.maxIterations)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(goal.status == .paused ? OrbitL10n.tr("Resume") : OrbitL10n.tr("Pause")) {
                                        let action: FfiGoalControlAction = goal.status == .paused ? .resume : .pause
                                        Task { @MainActor in
                                            await store.controlGoalRun(hostId: hid, goalId: goal.goalId, action: action)
                                        }
                                    }
                                    .controlSize(.small)
                                }
                            }
                            ForEach(timers.prefix(3), id: \.timerId) { timer in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(timer.prompt).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                        Text("Timer · \(timer.conditionLabel)")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    ExtStatusBadge(
                                        text: timer.state == .armed ? OrbitL10n.tr("Armed") : OrbitL10n.tr("Resolved"),
                                        tone: timer.state == .armed ? .warning : .neutral
                                    )
                                }
                            }
                            ForEach(workflows.prefix(3), id: \.runId) { workflow in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(workflow.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                        Text("Workflow · \(workflow.steps.count) steps")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    ExtStatusBadge(
                                        text: workflowStatusLabel(workflow.status),
                                        tone: workflow.status == .running ? .info : (workflow.status == .succeeded ? .success : .neutral)
                                    )
                                }
                            }
                        }
                    } header: {
                        Text(OrbitL10n.tr("Live Runs & Workflows"))
                    }
                }
                .formStyle(.grouped)
                .task(id: hid) {
                    await loadOverview(hostId: hid)
                }
            } else {
                ExtEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to inspect schedules, triggers, goals, timers, and workflows.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func overviewStatTile(label: String, active: Int, total: Int) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 9) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                Text("\(active)/\(total)")
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(active > 0 ? palette.fgPrimary : palette.fgSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func workflowStatusLabel(_ s: FfiWorkflowRunStatus) -> String {
        switch s {
        case .pending: return OrbitL10n.tr("Pending")
        case .running: return OrbitL10n.tr("Running")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .partialFailure: return OrbitL10n.tr("Partial")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    private func loadOverview(hostId: String) async {
        guard let core = store.session?.core, let desktop = store.session?.desktop else { return }
        isLoadingTriggers = true
        errorMessage = nil
        await store.fleet.refreshHostDetail(hostId: hostId, core: core)
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listEventTriggersJson(hostId: hostId)
            }
            if let data = raw.data(using: .utf8) {
                let snap = try JSONDecoder().decode(WireEventTriggersSnapshot.self, from: data)
                eventTriggers = snap.triggers
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoadingTriggers = false
    }
}
