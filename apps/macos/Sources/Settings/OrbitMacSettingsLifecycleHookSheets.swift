import Foundation
import SwiftUI

// MARK: - Zero-Data-Loss Lifecycle Hook Editor & Dry-Run Test Sheets

struct OrbitLifecycleHookEditorSheet: View {
    let hasProjectCwd: Bool
    let existing: OrbitWireLifecycleHookRule?
    let onSave: @MainActor (OrbitWireLifecycleHookRule) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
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
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    init(
        hasProjectCwd: Bool,
        existing: OrbitWireLifecycleHookRule?,
        onSave: @escaping @MainActor (OrbitWireLifecycleHookRule) async throws -> Void,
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
                _envText = State(initialValue: OrbitSettingsFormatters.formatKeyValueLines(env, separator: "="))
                _webhookUrl = State(initialValue: "")
                _headersText = State(initialValue: "")
            case let .httpWebhook(url, headers):
                _actionKind = State(initialValue: "http_webhook")
                _command = State(initialValue: "")
                _argsText = State(initialValue: "")
                _envText = State(initialValue: "")
                _webhookUrl = State(initialValue: url)
                _headersText = State(initialValue: OrbitSettingsFormatters.formatKeyValueLines(headers, separator: ": "))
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
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("New Lifecycle Hook") : OrbitL10n.tr("Edit Lifecycle Hook"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Form {
                TextField(OrbitL10n.tr("Hook Name"), text: $name)
                Picker(OrbitL10n.tr("Scope"), selection: $scope) {
                    Text(OrbitL10n.tr("User Global")).tag("user_global")
                    if hasProjectCwd || scope == "project_orbit" {
                        Text(OrbitL10n.tr("Project (.orbit/hooks.json)")).tag("project_orbit")
                    }
                }
                .disabled(existing != nil || !hasProjectCwd)
                Picker(OrbitL10n.tr("Lifecycle Event"), selection: $event) {
                    ForEach(OrbitLifecycleHooksTab.canonicalHookEvents, id: \.slug) { ev in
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
            .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let rule = buildRule()
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSave(rule)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Save Hook"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(!canSubmit || isSaving)
            }
        }
        .padding(20)
        .frame(width: 540, height: 610)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }

    private var canSubmit: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if actionKind == "command" {
            return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !webhookUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func buildRule() -> OrbitWireLifecycleHookRule {
        let parsedTimeout = UInt64(timeoutMs.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 10_000
        let boundedTimeout = min(30_000, max(100, parsedTimeout))
        let action: OrbitWireHookAction
        if actionKind == "command" {
            let args = argsText.split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let env = OrbitSettingsFormatters.parseKeyValueLines(envText, separator: "=")
            action = .command(command: command.trimmingCharacters(in: .whitespacesAndNewlines), args: args, env: env)
        } else {
            let headers = OrbitSettingsFormatters.parseKeyValueLines(headersText, separator: ":")
            action = .httpWebhook(url: webhookUrl.trimmingCharacters(in: .whitespacesAndNewlines), headers: headers)
        }
        let cleanMatcher = matcher.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        return OrbitWireLifecycleHookRule(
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
    }
}

struct OrbitLifecycleHookTestSheet: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String?
    let hook: OrbitWireLifecycleHookRule
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared
    @State private var samplePayloadJson: String
    @State private var isRunning: Bool = false
    @State private var testRecord: OrbitWireHookExecutionRecord?
    @State private var testError: String?

    init(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String?,
        hook: OrbitWireLifecycleHookRule,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.hostId = hostId
        self.cwd = cwd
        self.hook = hook
        self.onDismiss = onDismiss
        let defaultSample = OrbitLifecycleHooksTab.canonicalHookEvents
            .first(where: { $0.slug == hook.event })?.samplePayload ?? "{}"
        _samplePayloadJson = State(initialValue: defaultSample)
    }

    var body: some View {
        let _ = l10n.revision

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
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Label(OrbitL10n.tr("Run Dry-Run Test"), systemImage: "play.fill")
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isRunning)
                Spacer()
            }

            if let testError {
                OrbitSettingsFeedbackBanner(message: testError, tone: .danger) {
                    self.testError = nil
                }
            }

            if let rec = testRecord {
                OrbitMacSurfaceCard(cornerRadius: 10) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            OrbitSettingsStatusBadge(
                                text: rec.decision.uppercased(),
                                tone: rec.decision == "allow" ? .success : (rec.decision == "block" ? .danger : .warning)
                            )
                            if let code = rec.exit_code {
                                OrbitSettingsStatusBadge(text: "exit \(code)", tone: code == 0 ? .success : .danger)
                            }
                            OrbitSettingsStatusBadge(text: "\(rec.duration_ms) ms", tone: .info)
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
                testRecord = try JSONDecoder().decode(OrbitWireHookExecutionRecord.self, from: data)
            }
        } catch {
            testError = error.localizedDescription
        }
    }
}
