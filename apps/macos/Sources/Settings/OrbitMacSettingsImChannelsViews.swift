import AppKit
import Foundation
import SwiftUI

// MARK: - Bidirectional IM Channels Wire DTOs, Sections & Zero-Data-Loss Editor Sheet

struct OrbitWireImChannelRecord: Decodable, Equatable, Identifiable, Sendable {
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

struct OrbitWireImThreadBinding: Decodable, Equatable, Sendable {
    let channel_id: String
    let external_chat_id: String
    let external_thread_id: String
    let agent_id: String
}

struct OrbitWireImChannelsSnapshot: Decodable, Equatable, Sendable {
    let channels: [OrbitWireImChannelRecord]
    let bindings: [OrbitWireImThreadBinding]
    let base_webhook_url: String

    enum CodingKeys: String, CodingKey {
        case channels, bindings, base_webhook_url
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channels = try c.decodeIfPresent([OrbitWireImChannelRecord].self, forKey: .channels) ?? []
        bindings = try c.decodeIfPresent([OrbitWireImThreadBinding].self, forKey: .bindings) ?? []
        base_webhook_url = try c.decodeIfPresent(String.self, forKey: .base_webhook_url) ?? ""
    }
}

struct OrbitWireUpsertImChannelRequest: Encodable {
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

struct OrbitImChannelsSectionContent: View {
    @Bindable var store: OrbitMacAppStore
    let snapshot: OrbitWireImChannelsSnapshot?
    let highlightedSettingId: String?
    let onAdd: () -> Void
    let onTest: (OrbitWireImChannelRecord) -> Void
    let onEdit: (OrbitWireImChannelRecord) -> Void
    let onDelete: (OrbitWireImChannelRecord) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision
        let channels = snapshot?.channels ?? []
        let bindings = snapshot?.bindings ?? []
        let baseWebhook = snapshot?.base_webhook_url ?? ""

        Section {
            HStack {
                Text(OrbitL10n.tr("Connect Lark/Feishu, Telegram, Slack, or Discord bots to chat with agents and approve tool requests remotely."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onAdd) {
                    Label(OrbitL10n.tr("Add Channel"), systemImage: "plus")
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .orbitSettingsScrollAnchor("im.addChannel", highlightedId: highlightedSettingId)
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
                                    OrbitSettingsStatusBadge(text: imPlatformLabel(ch.platform), tone: .info)
                                    OrbitSettingsStatusBadge(
                                        text: ch.enabled ? imStatusLabel(ch.status) : OrbitL10n.tr("Disabled"),
                                        tone: imStatusTone(status: ch.status, enabled: ch.enabled)
                                    )
                                    OrbitSettingsStatusBadge(text: transport == "webhook" ? "Webhook" : "Long-Conn")
                                    if ch.routing_mode == "personal_router" {
                                        OrbitSettingsStatusBadge(text: OrbitL10n.tr("Personal Router"), tone: .info)
                                    }
                                    if ch.forward_approvals ?? true {
                                        OrbitSettingsStatusBadge(text: OrbitL10n.tr("Approvals"), tone: .success)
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
                                    OrbitSettingsPasteboard.copy("\(baseWebhook)\(ch.webhook_path)")
                                    store.showToast(OrbitL10n.tr("Copied webhook URL"), style: .success)
                                }
                                .controlSize(.small)
                            }
                            Button(OrbitL10n.tr("Test")) {
                                onTest(ch)
                            }
                            .controlSize(.small)
                            Button(OrbitL10n.tr("Edit")) {
                                onEdit(ch)
                            }
                            .controlSize(.small)
                            Button(role: .destructive) {
                                onDelete(ch)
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
        .orbitSettingsScrollAnchor("im.configuredChannels", highlightedId: highlightedSettingId)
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

    private func imStatusTone(status: String, enabled: Bool) -> OrbitSettingsBadgeTone {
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
}

struct OrbitImChannelEditorSheet: View {
    let existing: OrbitWireImChannelRecord?
    let workspaceOptions: [String]
    let onSave: @MainActor (OrbitWireUpsertImChannelRequest) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared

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
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    init(
        existing: OrbitWireImChannelRecord?,
        workspaceOptions: [String],
        onSave: @escaping @MainActor (OrbitWireUpsertImChannelRequest) async throws -> Void,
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
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 12) {
            Text(existing == nil ? OrbitL10n.tr("Add IM Channel") : OrbitL10n.tr("Edit IM Channel"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Form {
                Section(OrbitL10n.tr("Platform & Transport")) {
                    TextField(OrbitL10n.tr("Channel Name"), text: $name)
                    Picker(OrbitL10n.tr("Platform"), selection: $platform) {
                        Text(OrbitL10n.tr("im.larkLabel", defaultValue: "Lark / Feishu")).tag("lark")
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
                    if !workspaceOptions.isEmpty {
                        Picker(OrbitL10n.tr("Quick Workspace"), selection: $defaultWorkspace) {
                            ForEach(workspaceOptions, id: \.self) { path in
                                Text(OrbitPathLogic.compactPath(path)).tag(path)
                            }
                            if !defaultWorkspace.isEmpty && !workspaceOptions.contains(defaultWorkspace) {
                                Text(defaultWorkspace).tag(defaultWorkspace)
                            }
                        }
                    }
                    Picker(OrbitL10n.tr("Default Provider"), selection: $defaultProvider) {
                        ForEach(OrbitSettingsProviderCatalog.allSelectableProviders) { opt in
                            Text(opt.label).tag(opt.slug)
                        }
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
                        Text(OrbitL10n.tr("Save Channel"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 540, height: 610)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }

    private func buildRequest() -> OrbitWireUpsertImChannelRequest {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAppId = appId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrimary = primarySecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSigning = signingSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAppTok = appToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPubKey = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let chats = allowedChatsText.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }
        let users = allowedUsersText.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }
        let wsCheck = defaultWorkspace.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedWorkspace = wsCheck.isEmpty ? "~" : defaultWorkspace.trimmingCharacters(in: .newlines)
        return OrbitWireUpsertImChannelRequest(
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
            default_workspace_cwd: resolvedWorkspace,
            default_provider: defaultProvider,
            default_mode: defaultMode,
            forward_approvals: forwardApprovals,
            routing_mode: routingMode,
            router_mirror_policy: mirrorPolicy
        )
    }
}

struct OrbitImChannelTestMessageSheet: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let channel: OrbitWireImChannelRecord
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared
    @State private var targetChatId: String
    @State private var message: String = "Hello from Orbit native macOS!"
    @State private var isSending: Bool = false
    @State private var result: WireImChannelTestResult?
    @State private var sendError: String?

    init(store: OrbitMacAppStore, hostId: String, channel: OrbitWireImChannelRecord, onDismiss: @escaping () -> Void) {
        self.store = store
        self.hostId = hostId
        self.channel = channel
        self.onDismiss = onDismiss
        _targetChatId = State(initialValue: channel.allowed_chat_ids?.first ?? "")
    }

    var body: some View {
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.fmt("Send Test Message · %@", channel.name))
                .font(.headline)
            TextField(OrbitL10n.tr("Target Chat / Channel ID"), text: $targetChatId)
                .textFieldStyle(.roundedBorder)
            TextField(OrbitL10n.tr("Message text"), text: $message)
                .textFieldStyle(.roundedBorder)

            if let sendError {
                OrbitSettingsFeedbackBanner(message: sendError, tone: .danger) {
                    self.sendError = nil
                }
            }
            if let result {
                HStack(spacing: 8) {
                    OrbitSettingsStatusBadge(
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
                Button {
                    Task { @MainActor in await sendTest() }
                } label: {
                    if isSending {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Send Test"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(
                    isSending
                        || targetChatId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(20)
        .frame(width: 440)
        .orbitSheetBackdropDismissDisabled(isSending)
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
