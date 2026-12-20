import Foundation
import SwiftUI

// MARK: - Lifecycle Hooks Wire DTOs

enum OrbitWireHookAction: Codable, Equatable, Sendable {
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

struct OrbitWireLifecycleHookRule: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var scope: String
    var event: String
    var matcher: String?
    var action: OrbitWireHookAction
    var timeout_ms: UInt64
    var enabled: Bool
    var trusted: Bool
    var description: String?
}

struct OrbitWireHookExecutionRecord: Decodable, Equatable, Identifiable, Sendable {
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
    let hooks: [OrbitWireLifecycleHookRule]
    let recent_executions: [OrbitWireHookExecutionRecord]
    let project_hooks_trusted: Bool

    enum CodingKeys: String, CodingKey {
        case hooks, recent_executions, project_hooks_trusted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hooks = try c.decodeIfPresent([OrbitWireLifecycleHookRule].self, forKey: .hooks) ?? []
        recent_executions = try c.decodeIfPresent([OrbitWireHookExecutionRecord].self, forKey: .recent_executions) ?? []
        project_hooks_trusted = try c.decodeIfPresent(Bool.self, forKey: .project_hooks_trusted) ?? false
    }
}

// MARK: - Context Tab: Lifecycle Hooks (Project Trust, 8 Events, Zero-Data-Loss CRUD & Dry-Run Test)

struct OrbitLifecycleHooksTab: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var snapshot: WireLifecycleHooksSnapshot?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var isEditorOpen: Bool = false
    @State private var editingHook: OrbitWireLifecycleHookRule?
    @State private var testingHook: OrbitWireLifecycleHookRule?
    @State private var deleteTarget: OrbitWireLifecycleHookRule?
    @State private var isConfirmingTrustProjectHooks: Bool = false
    @State private var isLogsExpanded: Bool = false
    @State private var liveScopeKey: String = ""

    static let canonicalHookEvents: [(slug: String, label: String, samplePayload: String)] = [
        ("session_start", "Session Start", "{\n  \"provider\": \"codex\",\n  \"target\": \"codex\"\n}"),
        ("pre_prompt_submit", "Pre-Prompt Submit", "{\n  \"provider\": \"claude_code\",\n  \"prompt\": \"Dry-run prompt\"\n}"),
        ("pre_tool_use", "Pre-Tool Use", "{\n  \"tool_name\": \"shell\",\n  \"target\": \"Bash\",\n  \"tool_input\": { \"command\": \"cargo test\" }\n}"),
        ("post_tool_use", "Post-Tool Use", "{\n  \"tool_name\": \"shell\",\n  \"target\": \"Bash\",\n  \"status\": \"completed\",\n  \"exit_code\": 0\n}"),
        ("post_file_edit", "Post-File Edit", "{\n  \"path\": \"src/lib.rs\",\n  \"target\": \"src/lib.rs\"\n}"),
        ("notification", "Notification", "{\n  \"kind\": \"awaiting_permission\",\n  \"message\": \"Awaiting tool approval\"\n}"),
        ("turn_stop", "Turn Stop", "{\n  \"provider\": \"claude_code\",\n  \"target\": \"claude_code\"\n}"),
        ("session_end", "Session End", "{\n  \"provider\": \"claude_code\",\n  \"reason\": \"archived\"\n}"),
    ]

    private var effectiveProjectCwd: String? {
        (cwd.isEmpty || cwd == "~") ? nil : cwd
    }

    private var currentScopeKey: String {
        "\(hostId)::\(effectiveProjectCwd ?? "")"
    }

    private func isCurrentScope(hostId capturedHostId: String, cwd capturedCwd: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: capturedHostId, store: store)
            && liveScopeKey == "\(capturedHostId)::\(capturedCwd ?? "")"
    }

    var body: some View {
        let _ = l10n.revision

        VStack(spacing: 0) {
            if let errorMessage {
                OrbitSettingsFeedbackBanner(
                    message: errorMessage,
                    tone: .danger,
                    onRetry: { Task { @MainActor in await loadHooks() } },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                Form {
                    Section {
                        HStack(spacing: 10) {
                            if let projectCwd = effectiveProjectCwd {
                                let trusted = snapshot?.project_hooks_trusted ?? false
                                Image(systemName: trusted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(trusted ? palette.direct : palette.warning)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(
                                        trusted
                                            ? OrbitL10n.tr("Project Hooks Trusted")
                                            : OrbitL10n.tr("Project Hooks Untrusted (Blocked)")
                                    )
                                    .font(.system(size: 13, weight: .semibold))
                                    Text(OrbitPathLogic.compactPath(projectCwd))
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
                            } else {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(OrbitL10n.tr("Global Lifecycle Hooks"))
                                        .font(.system(size: 13, weight: .semibold))
                                    Text(OrbitL10n.tr("Manage global ~/.orbit/hooks.json rules across all 8 agent lifecycle events."))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }

                            Button {
                                editingHook = nil
                                isEditorOpen = true
                            } label: {
                                Label(OrbitL10n.tr("New Hook"), systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .orbitSettingsScrollAnchor("hooks.addHook", highlightedId: highlightedSettingId)
                        }
                    } header: {
                        Text(OrbitL10n.tr("Lifecycle Hooks & Security Posture"))
                    }
                    .orbitSettingsScrollAnchor("hooks.title", highlightedId: highlightedSettingId)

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
                            Text(
                                isLoading
                                    ? OrbitL10n.tr("Loading lifecycle hooks…")
                                    : OrbitL10n.tr("No lifecycle hooks configured across the 8 hook events yet.")
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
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
                                            OrbitSettingsStatusBadge(
                                                text: exec.decision.uppercased(),
                                                tone: exec.decision == "allow" ? .success : (exec.decision == "block" ? .danger : .warning)
                                            )
                                            Text(exec.hook_name).font(.system(size: 12, weight: .semibold))
                                            OrbitSettingsStatusBadge(text: exec.event)
                                            if let code = exec.exit_code {
                                                Text("exit \(code)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Text("\(exec.duration_ms)ms · \(OrbitSettingsFormatters.formatRelativeMs(exec.executed_at_ms))")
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
                    .orbitSettingsScrollAnchor("devTools.recentRuns", highlightedId: highlightedSettingId)
                }
                .formStyle(.grouped)
            }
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
        .onAppear {
            liveScopeKey = currentScopeKey
        }
        .onChange(of: currentScopeKey) { _, next in
            liveScopeKey = next
        }
        .task(id: "\(isSettingsVisible)::\(hostId)::\(cwd)") {
            liveScopeKey = currentScopeKey
            guard isSettingsVisible else { return }
            await loadHooks()
        }
        .sheet(isPresented: $isEditorOpen) {
            OrbitLifecycleHookEditorSheet(hasProjectCwd: effectiveProjectCwd != nil, existing: editingHook) { rule in
                try await upsertHook(rule)
                isEditorOpen = false
            } onCancel: {
                isEditorOpen = false
            }
        }
        .sheet(item: $testingHook) { hook in
            OrbitLifecycleHookTestSheet(store: store, hostId: hostId, cwd: effectiveProjectCwd, hook: hook) {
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

    private func hookRow(_ hook: OrbitWireLifecycleHookRule) -> some View {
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
                    Task { @MainActor in await toggleHookInline(updated) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(hook.name).font(.system(size: 13, weight: .semibold))
                    OrbitSettingsStatusBadge(text: hook.scope == "project_orbit" ? "Project" : "Global")
                    if let matcher = hook.matcher, !matcher.isEmpty {
                        OrbitSettingsStatusBadge(text: matcher, tone: .info)
                    }
                    OrbitSettingsStatusBadge(text: "\(hook.timeout_ms)ms")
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
        let capturedHostId = hostId
        let capturedCwd = effectiveProjectCwd
        isLoading = true
        errorMessage = nil
        defer {
            if isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) {
                isLoading = false
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listLifecycleHooksJson(hostId: capturedHostId, cwd: capturedCwd)
            }
            guard !Task.isCancelled, isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            if let data = raw.data(using: .utf8) {
                snapshot = try JSONDecoder().decode(WireLifecycleHooksSnapshot.self, from: data)
            }
        } catch {
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func setProjectTrust(_ trusted: Bool) async {
        guard let desktop = store.session?.desktop, let capturedCwd = effectiveProjectCwd else { return }
        let capturedHostId = hostId
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.setProjectHooksTrustJson(hostId: capturedHostId, cwd: capturedCwd, trusted: trusted)
            }
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            if let data = raw.data(using: .utf8),
               let updated = try? JSONDecoder().decode(WireLifecycleHooksSnapshot.self, from: data) {
                snapshot = updated
            } else {
                await loadHooks()
            }
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            store.showToast(
                trusted ? OrbitL10n.tr("Trusted project hooks") : OrbitL10n.tr("Revoked project hook trust"),
                style: trusted ? .success : .warning
            )
        } catch {
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func toggleHookInline(_ rule: OrbitWireLifecycleHookRule) async {
        let capturedHostId = hostId
        let capturedCwd = effectiveProjectCwd
        do {
            try await upsertHook(rule)
        } catch {
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upsertHook(_ rule: OrbitWireLifecycleHookRule) async throws {
        guard let desktop = store.session?.desktop else { return }
        let capturedHostId = hostId
        let capturedCwd = effectiveProjectCwd
        let data = try JSONEncoder().encode(rule)
        guard let hookJson = String(data: data, encoding: .utf8) else { return }
        let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.upsertLifecycleHookJson(hostId: capturedHostId, cwd: capturedCwd, hookJson: hookJson)
        }
        guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
        if let rData = raw.data(using: .utf8),
           let updated = try? JSONDecoder().decode(WireLifecycleHooksSnapshot.self, from: rData) {
            snapshot = updated
        } else {
            await loadHooks()
        }
        guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
        store.showToast(OrbitL10n.tr("Saved lifecycle hook"), style: .success)
    }

    private func deleteHook(_ hook: OrbitWireLifecycleHookRule) async {
        guard let desktop = store.session?.desktop else { return }
        let capturedHostId = hostId
        let capturedCwd = effectiveProjectCwd
        defer {
            if isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) {
                deleteTarget = nil
            }
        }
        let scopeJson = OrbitSettingsProviderCatalog.jsonQuoted(hook.scope)
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteLifecycleHookJson(
                    hostId: capturedHostId,
                    cwd: capturedCwd,
                    hookId: hook.id,
                    scopeJson: scopeJson
                )
            }
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            await loadHooks()
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            store.showToast(OrbitL10n.tr("Deleted lifecycle hook"), style: .info)
        } catch {
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
