import AppKit
import Foundation
import SwiftUI

// MARK: - CLI Harnesses & Host Runtime Wire DTOs

struct WireCliHarnessStatus: Decodable, Equatable, Identifiable, Sendable {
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

struct WireCliHarnessUpdateItemResult: Decodable, Equatable, Identifiable, Sendable {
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

struct WireCliHarnessUpdateReport: Decodable, Equatable, Sendable {
    let results: [WireCliHarnessUpdateItemResult]
    let upgraded_count: Int
    let up_to_date_count: Int
    let failed_count: Int
    let skipped_count: Int
    let models_refreshed: Bool
}

struct WireOrchestrationConfig: Codable, Equatable, Sendable {
    var mcp_inject_enabled: Bool = true
    var idle_cleanup_enabled: Bool = true
    var idle_timeout_secs: UInt64 = 3600
    var resume_on_startup: Bool = false
    var resume_prompt: String = "Resume working."
    var installed_skills: [String] = []
    var auto_cluster_enabled: Bool = false
    var keep_awake_while_running: Bool = true
    var default_session_mode: String? = nil
    var default_session_mode_updated_at_ms: Int64 = 0
    var max_concurrent_subagents: UInt32 = 8
    var max_subagent_depth: UInt32 = 4
    var subagent_stall_warn_secs: UInt64 = 300
    var subagent_stall_pause_secs: UInt64 = 1800
    var subagent_loop_warn_threshold: UInt32 = 5

    init() {}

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
        default_session_mode_updated_at_ms = try c.decodeIfPresent(Int64.self, forKey: .default_session_mode_updated_at_ms) ?? 0
        max_concurrent_subagents = try c.decodeIfPresent(UInt32.self, forKey: .max_concurrent_subagents) ?? 8
        max_subagent_depth = try c.decodeIfPresent(UInt32.self, forKey: .max_subagent_depth) ?? 4
        subagent_stall_warn_secs = try c.decodeIfPresent(UInt64.self, forKey: .subagent_stall_warn_secs) ?? 300
        subagent_stall_pause_secs = try c.decodeIfPresent(UInt64.self, forKey: .subagent_stall_pause_secs) ?? 1800
        subagent_loop_warn_threshold = try c.decodeIfPresent(UInt32.self, forKey: .subagent_loop_warn_threshold) ?? 5
    }
}

// MARK: - Tab 1: CLI Harnesses Section Content

struct OrbitCliHarnessesSectionContent: View {
    let harnesses: [WireCliHarnessStatus]
    let cachedHarnessesJson: String
    let hostDetail: FfiHostDetail?
    let isUpdatingHarnesses: Bool
    let updatingHarnessId: String?
    let isRefreshingModels: Bool
    @Binding var showUninstalledHarnesses: Bool
    @Binding var updateReport: WireCliHarnessUpdateReport?
    let highlightedSettingId: String?
    let onUpdateHarnesses: ([String]) -> Void
    let onRefreshModels: () -> Void
    let onCopyInstallHint: (String) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision

        Section {
            HStack(spacing: 10) {
                Button {
                    onUpdateHarnesses([])
                } label: {
                    Label(OrbitL10n.tr("Update All CLIs"), systemImage: "arrow.up.circle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isUpdatingHarnesses || harnesses.filter(\.can_update).isEmpty)

                Button(action: onRefreshModels) {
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
                    OrbitSettingsStatusBadge(text: OrbitL10n.fmt("%d upgraded", report.upgraded_count), tone: report.upgraded_count > 0 ? .success : .neutral)
                    OrbitSettingsStatusBadge(text: OrbitL10n.fmt("%d up to date", report.up_to_date_count), tone: .info)
                    if report.failed_count > 0 {
                        OrbitSettingsStatusBadge(text: OrbitL10n.fmt("%d failed", report.failed_count), tone: .danger)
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
                Text(
                    cachedHarnessesJson.isEmpty
                        ? OrbitL10n.tr("Probing installed CLI harnesses…")
                        : OrbitL10n.tr("No installed CLI harnesses detected on this host.")
                )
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
                                    OrbitSettingsStatusBadge(text: ver, tone: .neutral)
                                }
                                OrbitSettingsStatusBadge(
                                    text: item.installed ? OrbitL10n.tr("Installed") : OrbitL10n.tr("Not Installed"),
                                    tone: item.installed ? .success : .neutral
                                )
                                if modelCount > 0 {
                                    OrbitSettingsStatusBadge(text: OrbitL10n.fmt("%d models", modelCount), tone: .info)
                                }
                                if item.can_update && item.installed {
                                    OrbitSettingsStatusBadge(text: OrbitL10n.tr("Updatable"), tone: .warning)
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
                                onUpdateHarnesses([item.harness_id])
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
                                onCopyInstallHint(hint)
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
        .orbitSettingsScrollAnchor("settings.agentInstalledClis", highlightedId: highlightedSettingId)
    }
}

// MARK: - Tab 3: Runtime & Orchestration Config Section Content

struct OrbitRuntimeConfigSectionContent: View {
    let hasHydratedRuntimeConfig: Bool
    var isHydratingRuntime: Bool = false
    var runtimeHydrationError: String? = nil
    @Binding var runtimeConfig: WireOrchestrationConfig
    let isSavingRuntime: Bool
    let highlightedSettingId: String?
    var onRetryHydrateRuntime: (() -> Void)? = nil
    let onSaveRuntimeConfig: () -> Void

    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision

        if !hasHydratedRuntimeConfig {
            Section {
                if isHydratingRuntime {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Loading host runtime configuration…"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    OrbitSettingsFeedbackBanner(
                        message: runtimeHydrationError
                            ?? OrbitL10n.tr("Could not load live host runtime settings. Retry before saving to avoid overwriting daemon settings."),
                        tone: runtimeHydrationError == nil ? .warning : .danger,
                        onRetry: onRetryHydrateRuntime
                    )
                }
            } header: {
                Text(OrbitL10n.tr("Runtime Configuration"))
            }
        }

        Section {
            Toggle(OrbitL10n.tr("Inject Built-In Orbit MCP Tool Server"), isOn: $runtimeConfig.mcp_inject_enabled)
                .orbitSettingsScrollAnchor("settings.agentMcpInjector", highlightedId: highlightedSettingId)
            Toggle(OrbitL10n.tr("Prevent Host Sleep While Agents Run (Keep Awake)"), isOn: $runtimeConfig.keep_awake_while_running)
                .orbitSettingsScrollAnchor("settings.agentKeepAwake", highlightedId: highlightedSettingId)
            Toggle(OrbitL10n.tr("Automatically Collect Idle Agent Runtimes"), isOn: $runtimeConfig.idle_cleanup_enabled)
                .orbitSettingsScrollAnchor("settings.agentIdleCleanup", highlightedId: highlightedSettingId)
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
                .orbitSettingsScrollAnchor("settings.agentAutoResume", highlightedId: highlightedSettingId)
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
                Button(OrbitL10n.tr("Save Runtime Config"), action: onSaveRuntimeConfig)
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasHydratedRuntimeConfig || isSavingRuntime)
            }
        } header: {
            Text(OrbitL10n.tr("Subagent Concurrency Limits"))
        }
    }
}

// MARK: - Tab 4: Personal Router & Bridge Section Content

struct OrbitPersonalRouterSectionContent: View {
    let currentPrimaryHostId: String?
    let fleetRouterHosts: [RouterHostCapabilities]
    let routerSnapshot: RouterStatusSnapshot?
    let isSavingRouter: Bool
    @Binding var routerDraftEnabled: Bool
    @Binding var routerDraftProvider: ProviderKind
    @Binding var routerDraftAcpId: String
    @Binding var routerDraftModel: String
    @Binding var routerDraftEffort: ReasoningEffort?
    @Binding var routerDraftScope: RouterScope
    @Binding var routerDraftPreReview: RouterPreReviewMode
    @Binding var routerDraftShareHermesMemory: Bool
    @Binding var routerDraftSoulPrompt: String
    @Binding var routerDraftWebhookUrl: String
    @Binding var routerDraftWebhookSecret: String
    @Binding var routerClearWebhookSecret: Bool
    let highlightedSettingId: String?
    let onSetPrimaryRouterHost: (RouterHostCapabilities) -> Void
    let onExportBridgeConfig: () -> Void
    let onSaveRouterConfig: (Bool) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision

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
                                    OrbitSettingsStatusBadge(text: OrbitL10n.tr("Primary Router Host"), tone: .info)
                                }
                                if cap.hermesInstalled {
                                    OrbitSettingsStatusBadge(
                                        text: cap.hermesVersion.map { "Hermes \($0)" } ?? "Hermes",
                                        tone: .success
                                    )
                                }
                                if cap.hermesHasExistingMemory {
                                    OrbitSettingsStatusBadge(text: OrbitL10n.tr("Memory"), tone: .neutral)
                                }
                                if cap.hermesGatewayRunning {
                                    OrbitSettingsStatusBadge(text: OrbitL10n.tr("Gateway"), tone: .info)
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
                                onSetPrimaryRouterHost(cap)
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
        .orbitSettingsScrollAnchor("settings.personalAgentChooseHost", highlightedId: highlightedSettingId)

        Section {
            Toggle(OrbitL10n.tr("Enable Personal Router on This Host"), isOn: $routerDraftEnabled)

            Picker(OrbitL10n.tr("Engine"), selection: $routerDraftProvider) {
                ForEach(OrbitSettingsProviderCatalog.allSelectableProviders) { opt in
                    Text(opt.label).tag(opt.protocolKind)
                }
            }
            .orbitSettingsScrollAnchor("settings.personalAgentEngineLabel", highlightedId: highlightedSettingId)

            if routerDraftProvider == .acp {
                TextField(OrbitL10n.tr("Custom Agent ID"), text: $routerDraftAcpId)
            }

            TextField(OrbitL10n.tr("Model Override (blank = provider default)"), text: $routerDraftModel)
                .orbitSettingsScrollAnchor("settings.hermesSource", highlightedId: highlightedSettingId)

            Picker(OrbitL10n.tr("Reasoning Effort"), selection: $routerDraftEffort) {
                Text(OrbitL10n.tr("Default")).tag(ReasoningEffort?.none)
                Text(OrbitL10n.tr("composer.effortOff", defaultValue: "Off")).tag(Optional(ReasoningEffort.off))
                Text(OrbitL10n.tr("composer.effortLow", defaultValue: "Low")).tag(Optional(ReasoningEffort.low))
                Text(OrbitL10n.tr("composer.effortMedium", defaultValue: "Medium")).tag(Optional(ReasoningEffort.medium))
                Text(OrbitL10n.tr("composer.effortHigh", defaultValue: "High")).tag(Optional(ReasoningEffort.high))
                Text(OrbitL10n.tr("composer.effortXhigh", defaultValue: "Extra High")).tag(Optional(ReasoningEffort.xhigh))
                Text(OrbitL10n.tr("composer.effortMax", defaultValue: "Max")).tag(Optional(ReasoningEffort.max))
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
            HStack(spacing: 8) {
                SecureField(
                    routerClearWebhookSecret
                        ? OrbitL10n.tr("Saved secret will be cleared on save")
                        : (routerSnapshot?.config.hasExternalWebhookSecret == true
                            ? OrbitL10n.tr("Saved secret (enter new value to replace)")
                            : OrbitL10n.tr("External Webhook Secret (optional)")),
                    text: $routerDraftWebhookSecret
                )
                .onChange(of: routerDraftWebhookSecret) { _, next in
                    if !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && routerClearWebhookSecret {
                        routerClearWebhookSecret = false
                    }
                }
                if routerSnapshot?.config.hasExternalWebhookSecret == true {
                    Button(
                        routerClearWebhookSecret ? OrbitL10n.tr("Keep Secret") : OrbitL10n.tr("Clear Secret"),
                        role: routerClearWebhookSecret ? nil : .destructive
                    ) {
                        routerClearWebhookSecret.toggle()
                        if routerClearWebhookSecret {
                            routerDraftWebhookSecret = ""
                        }
                    }
                    .controlSize(.small)
                    .disabled(isSavingRouter)
                }
            }

            HStack(spacing: 10) {
                Button(action: onExportBridgeConfig) {
                    Label(OrbitL10n.tr("Bridge YAML…"), systemImage: "doc.plaintext")
                }

                Spacer()

                Button(OrbitL10n.tr("Save")) {
                    onSaveRouterConfig(false)
                }
                .disabled(isSavingRouter)

                Button(OrbitL10n.tr("Save & Activate")) {
                    onSaveRouterConfig(true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSavingRouter)
            }
            .orbitSettingsScrollAnchor("settings.personalAgentAdvancedOptions", highlightedId: highlightedSettingId)
        } header: {
            HStack {
                Text(OrbitL10n.tr("Personal Router Configuration"))
                Spacer()
                if let snap = routerSnapshot {
                    OrbitSettingsStatusBadge(
                        text: OrbitL10n.fmt("%llu workers · %llu approvals", snap.managedWorkersCount, snap.pendingApprovalsCount),
                        tone: .neutral
                    )
                }
            }
        }
    }
}
