import AppKit
import Foundation
import SwiftUI

// MARK: - Zero-Data-Loss Install WASM Plugin Sheet & Interactive WASM Plugin Inspector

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
        if let val = try? single.decode(Bool.self) { self = .bool(val); return }
        if let val = try? single.decode(Int64.self) { self = .int(val); return }
        if let val = try? single.decode(Double.self) { self = .double(val); return }
        if let val = try? single.decode(String.self) { self = .string(val); return }
        if let val = try? single.decode([WireJsonValue].self) { self = .array(val); return }
        if let val = try? single.decode([String: WireJsonValue].self) { self = .object(val); return }
        throw DecodingError.dataCorruptedError(
            in: single,
            debugDescription: "Unsupported JSON value in plugin UI payload"
        )
    }

    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .null: try single.encodeNil()
        case let .bool(v): try single.encode(v)
        case let .int(v): try single.encode(v)
        case let .double(v): try single.encode(v)
        case let .string(v): try single.encode(v)
        case let .array(v): try single.encode(v)
        case let .object(v): try single.encode(v)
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

struct OrbitInstallPluginSheet: View {
    let isLocalHost: Bool
    let onInstall: @MainActor (String, Bool) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var sourcePath: String = ""
    @State private var enableAfterInstall: Bool = true
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    var body: some View {
        let _ = l10n.revision
        let trimmedSource = sourcePath.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Install WASM Plugin"))
                .font(.headline)
            Text(OrbitL10n.tr("Provide a local plugin directory, manifest path, or remote archive URL accessible to this host."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("/path/to/plugin or https://…"), text: $sourcePath)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isSaving)
                if isLocalHost {
                    Button(OrbitL10n.tr("Browse…")) {
                        Task { @MainActor in
                            if let path = await OrbitSettingsFilePanel.chooseOpenPath(
                                canChooseDirectories: true,
                                canChooseFiles: true
                            ) {
                                sourcePath = path
                            }
                        }
                    }
                    .disabled(isSaving)
                }
            }
            Toggle(OrbitL10n.tr("Enable plugin immediately after install"), isOn: $enableAfterInstall)
                .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let cleanSource = sourcePath.trimmingCharacters(in: .newlines)
                    let enable = enableAfterInstall
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onInstall(cleanSource, enable)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(OrbitL10n.tr("Install"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(trimmedSource.isEmpty || isSaving)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

struct OrbitWasmPluginInspectorSheet: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let plugin: FfiInstalledPlugin
    let cwd: String?
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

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
        let _ = l10n.revision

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
                OrbitSettingsFeedbackBanner(message: inspectorError, tone: .danger) {
                    self.inspectorError = nil
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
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
        let slotJson = OrbitSettingsProviderCatalog.jsonQuoted(slug)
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
            OrbitSettingsStatusBadge(
                text: text,
                tone: tone == "success" ? .success : (tone == "danger" ? .danger : (tone == "warning" ? .warning : .neutral))
            )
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
