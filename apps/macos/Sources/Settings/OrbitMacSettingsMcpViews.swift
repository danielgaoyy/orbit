import AppKit
import Foundation
import SwiftUI

// MARK: - MCP Server Wire DTOs

enum OrbitWireMcpTransportPayload: Encodable {
    case stdio(command: String, args: [String])
    case streamableHttp(url: String, headerKeys: [String])

    enum CodingKeys: String, CodingKey {
        case kind, command, args, url, header_keys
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

struct OrbitWireUpsertExternalMcpServerRequest: Encodable {
    let host_id: String
    let scope: String
    let cwd: String?
    let name: String
    let transport: OrbitWireMcpTransportPayload
    let env: [String: String]
    let headers: [String: String]
    let keep_existing_secrets: Bool
    let enabled: Bool
    let create_only: Bool
}

struct OrbitWireMcpProbeTool: Decodable, Equatable, Identifiable, Sendable {
    var id: String { name }
    let name: String
    let description: String?
}

struct OrbitWireMcpProbeResult: Decodable, Equatable, Sendable {
    let ok: Bool
    let server_name: String?
    let server_version: String?
    let protocol_version: String?
    let tools: [OrbitWireMcpProbeTool]?
    let latency_ms: UInt64?
    let error: String?
}

// MARK: - Tab 2: External MCP Servers Section Content

struct OrbitMcpServersSectionContent: View {
    let workspaces: [String]
    @Binding var mcpProjectScopeEnabled: Bool
    @Binding var mcpProjectCwd: String
    let mcpServers: [FfiExternalMcpServerRecord]
    let probingServerId: String?
    let liveProbeByServerId: [String: OrbitWireMcpProbeResult]
    @Binding var expandedToolsServerId: String?
    let highlightedSettingId: String?
    let onAddServer: () -> Void
    let onToggleServer: (FfiExternalMcpServerRecord, Bool) -> Void
    let onProbeServer: (FfiExternalMcpServerRecord) -> Void
    let onEditServer: (FfiExternalMcpServerRecord) -> Void
    let onDeleteServer: (FfiExternalMcpServerRecord) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision

        Section {
            HStack(spacing: 10) {
                Picker(OrbitL10n.tr("Scope"), selection: $mcpProjectScopeEnabled) {
                    Text(OrbitL10n.tr("Global (~/.orbit)")).tag(false)
                    Text(OrbitL10n.tr("Project (.mcp.json)")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 300)
                .orbitSettingsScrollAnchor("devTools.scope", highlightedId: highlightedSettingId)

                Spacer()

                Button(action: onAddServer) {
                    Label(OrbitL10n.tr("Add Server"), systemImage: "plus")
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .orbitSettingsScrollAnchor("devTools.addServer", highlightedId: highlightedSettingId)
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
        .orbitSettingsScrollAnchor("settings.subTabMcp", highlightedId: highlightedSettingId)

        Section {
            if mcpServers.isEmpty {
                Text(OrbitL10n.tr("No external MCP servers configured for this scope."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(mcpServers, id: \.id) { server in
                    mcpServerRow(server: server)
                }
            }
        } header: {
            Text(OrbitL10n.fmt("Configured MCP Servers (%d)", mcpServers.count))
        }
    }

    private func mcpServerRow(server: FfiExternalMcpServerRecord) -> some View {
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
                    set: { enabled in onToggleServer(server, enabled) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(server.name)
                            .font(.system(size: 13, weight: .semibold))
                        OrbitSettingsStatusBadge(text: Self.mcpScopeLabel(server.scope))
                        OrbitSettingsStatusBadge(
                            text: Self.mcpTransportKindBadge(server.transport),
                            tone: .info
                        )
                        if let probeOk {
                            OrbitSettingsStatusBadge(
                                text: probeOk
                                    ? OrbitL10n.fmt("OK · %d tools · %llums", tools.count, probeLatency ?? 0)
                                    : OrbitL10n.tr("Probe Failed"),
                                tone: probeOk ? .success : .danger
                            )
                        }
                    }
                    Text(Self.mcpTransportDetail(server.transport))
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
                    onProbeServer(server)
                } label: {
                    if probingServerId == server.id {
                        OrbitMacActivitySpinner(.compact)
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
                        onEditServer(server)
                    }
                    .controlSize(.small)

                    Button(role: .destructive) {
                        onDeleteServer(server)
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

    static func mcpScopeLabel(_ scope: FfiMcpServerScope) -> String {
        switch scope {
        case .orbitUser: return "Orbit User"
        case .projectDotMcp: return ".mcp.json"
        case .claudeUser: return "Claude"
        case .codexUser: return "Codex"
        case .antigravityUser: return "Antigravity"
        }
    }

    static func mcpTransportKindBadge(_ transport: FfiMcpTransportKind) -> String {
        switch transport {
        case .stdio: return "stdio"
        case .streamableHttp: return "HTTP"
        }
    }

    static func mcpTransportDetail(_ transport: FfiMcpTransportKind) -> String {
        switch transport {
        case let .stdio(command, args):
            return ([command] + args).joined(separator: " ")
        case let .streamableHttp(url, _):
            return url
        }
    }
}

// MARK: - Zero-Data-Loss MCP Server Editor Sheet (Displays Existing Masked Env & Header Keys)

struct McpServerEditorSheet: View {
    let hostId: String
    let existing: FfiExternalMcpServerRecord?
    let defaultProjectCwd: String
    let onSave: @MainActor (OrbitWireUpsertExternalMcpServerRequest) async throws -> Void
    let onCancel: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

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
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    private var savedMaskedEnvPairs: [(key: String, masked: String)] {
        guard let existing else { return [] }
        var map = existing.maskedEnv
        for key in existing.envKeys where map[key] == nil {
            map[key] = "••••••"
        }
        return map.keys.sorted().map { ($0, map[$0] ?? "••••••") }
    }

    private var existingHttpHeaderKeys: [String] {
        guard let existing else { return [] }
        if case let .streamableHttp(_, keys) = existing.transport {
            return keys
        }
        return []
    }

    private var savedMaskedHeaderPairs: [(key: String, masked: String)] {
        guard let existing else { return [] }
        var map = existing.maskedHeaders
        for key in existingHttpHeaderKeys where map[key] == nil {
            map[key] = "••••••"
        }
        return map.keys.sorted().map { ($0, map[$0] ?? "••••••") }
    }

    init(
        hostId: String,
        existing: FfiExternalMcpServerRecord?,
        defaultProjectCwd: String,
        onSave: @escaping @MainActor (OrbitWireUpsertExternalMcpServerRequest) async throws -> Void,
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
        } else {
            _transportType = State(initialValue: "stdio")
            _command = State(initialValue: "")
            _argsText = State(initialValue: "")
            _httpUrl = State(initialValue: "")
        }
        _envText = State(initialValue: "")
        _headersText = State(initialValue: "")
    }

    var body: some View {
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("Add MCP Server") : OrbitL10n.tr("Edit MCP Server"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Form {
                if existing != nil {
                    LabeledContent(OrbitL10n.tr("Server Name")) {
                        Text(name)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent(OrbitL10n.tr("Scope")) {
                        OrbitSettingsStatusBadge(
                            text: scope == "project"
                                ? OrbitL10n.tr("Project (.mcp.json)")
                                : OrbitL10n.tr("Global (Orbit User)")
                        )
                    }
                } else {
                    TextField(OrbitL10n.tr("Server Name"), text: $name)
                        .disabled(existing != nil)
                    Picker(OrbitL10n.tr("Scope"), selection: $scope) {
                        Text(OrbitL10n.tr("Global (Orbit User)")).tag("user")
                        Text(OrbitL10n.tr("Project (.mcp.json)")).tag("project")
                    }
                    .disabled(existing != nil)
                }
                if scope == "project" {
                    TextField(OrbitL10n.tr("Project Directory"), text: $projectCwd)
                        .disabled(existing != nil)
                }
                Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)

                Picker(OrbitL10n.tr("Transport"), selection: $transportType) {
                    Text(OrbitL10n.tr("Stdio Process")).tag("stdio")
                    Text(OrbitL10n.tr("Streamable HTTP")).tag("streamable_http")
                }
                .pickerStyle(.segmented)

                if transportType == "stdio" {
                    TextField(OrbitL10n.tr("Command (e.g. npx, uvx, node)"), text: $command)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Arguments (one per line)"))
                            .font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $argsText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 60)
                    }
                    if !savedMaskedEnvPairs.isEmpty {
                        savedMaskedKeysBox(
                            title: OrbitL10n.tr("Saved Environment Keys"),
                            pairs: savedMaskedEnvPairs,
                            separator: "="
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(
                            savedMaskedEnvPairs.isEmpty
                                ? OrbitL10n.tr("Environment Variables (KEY=VALUE per line)")
                                : OrbitL10n.tr("New or Overridden Environment Variables (KEY=VALUE per line)")
                        )
                        .font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $envText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 60)
                    }
                } else {
                    TextField(OrbitL10n.tr("Endpoint URL (https://…)"), text: $httpUrl)
                    if !savedMaskedHeaderPairs.isEmpty {
                        savedMaskedKeysBox(
                            title: OrbitL10n.tr("Saved HTTP Header Keys"),
                            pairs: savedMaskedHeaderPairs,
                            separator: ": "
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(
                            savedMaskedHeaderPairs.isEmpty
                                ? OrbitL10n.tr("HTTP Headers (Header: Value per line)")
                                : OrbitL10n.tr("New or Overridden HTTP Headers (Header: Value per line)")
                        )
                        .font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $headersText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 68)
                    }
                }

                if existing != nil {
                    Toggle(OrbitL10n.tr("Preserve existing masked secrets not overridden above"), isOn: $keepExistingSecrets)
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let req = buildRequest()
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSave(req)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Save Server"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(!canSave || isSaving)
            }
        }
        .padding(20)
        .frame(width: 530, height: 600)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }

    private func savedMaskedKeysBox(
        title: String,
        pairs: [(key: String, masked: String)],
        separator: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Spacer()
                OrbitSettingsStatusBadge(
                    text: keepExistingSecrets ? OrbitL10n.tr("Preserved") : OrbitL10n.tr("Will Replace"),
                    tone: keepExistingSecrets ? .success : .warning
                )
            }
            ForEach(pairs, id: \.key) { pair in
                Text("\(pair.key)\(separator)\(pair.masked)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var canSave: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if scope == "project" && projectCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        if transportType == "stdio" {
            return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !httpUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func buildRequest() -> OrbitWireUpsertExternalMcpServerRequest {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let envMap = OrbitSettingsFormatters.parseKeyValueLines(envText, separator: "=")
        let headerMap = OrbitSettingsFormatters.parseKeyValueLines(headersText, separator: ":")
        let transport: OrbitWireMcpTransportPayload
        if transportType == "stdio" {
            let args = argsText.split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            transport = .stdio(command: command.trimmingCharacters(in: .whitespacesAndNewlines), args: args)
        } else {
            var mergedHeaderKeys = Set(headerMap.keys)
            if keepExistingSecrets {
                for existingKey in savedMaskedHeaderPairs.map(\.key) {
                    mergedHeaderKeys.insert(existingKey)
                }
            }
            transport = .streamableHttp(
                url: httpUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                headerKeys: Array(mergedHeaderKeys).sorted()
            )
        }
        let cwdCheck = projectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCwd = projectCwd.trimmingCharacters(in: .newlines)
        return OrbitWireUpsertExternalMcpServerRequest(
            host_id: hostId,
            scope: scope,
            cwd: scope == "project" && !cwdCheck.isEmpty ? cleanCwd : nil,
            name: cleanName,
            transport: transport,
            env: envMap,
            headers: headerMap,
            keep_existing_secrets: keepExistingSecrets,
            enabled: enabled,
            create_only: existing == nil
        )
    }
}
