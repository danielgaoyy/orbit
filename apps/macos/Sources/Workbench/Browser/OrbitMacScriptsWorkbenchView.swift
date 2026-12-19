import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Scoped Workspace Services / Scripts Workbench View

struct OrbitMacScriptsWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @Environment(\.colorScheme) private var colorScheme
    @State private var busyScriptNames: Set<String> = []
    @State private var expandedLogScripts: Set<String> = []
    @State private var tunnelingScriptNames: Set<String> = []

    private var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private func resolvedScripts(for sc: OrbitInspectorTabScopeContext) -> [FfiWorkspaceScriptInfo] {
        if let wsId = sc.workspaceId, !wsId.isEmpty {
            return store.workspaceScripts(hostId: sc.hostId, workspaceId: wsId)
        }
        if sc.hostId == store.resolvedWorkbenchHostId() {
            return store.activeWorkspaceScripts
        }
        return []
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sc = scope
        let scripts = resolvedScripts(for: sc)
        let runningCount = scripts.filter { $0.status == .running }.count

        VStack(spacing: 0) {
            OrbitInspectorPaneHeader(palette: palette) {
                Image(systemName: "play.square.stack")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)

                Text(OrbitL10n.tr("Workspace Services"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)

                if !scripts.isEmpty {
                    Text("\(runningCount)/\(scripts.count)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(runningCount > 0 ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((runningCount > 0 ? palette.direct : palette.fgMuted).opacity(0.12), in: Capsule())
                }

                Spacer()
            }

            if scripts.isEmpty {
                OrbitInspectorStateView(
                    kind: .empty(systemImage: "play.square.stack"),
                    title: OrbitL10n.tr("No workspace services configured"),
                    detail: OrbitL10n.tr("Define dev servers or background tasks in .orbit/workspace.toml or package scripts."),
                    palette: palette
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(scripts, id: \.name) { script in
                            scriptRowCard(script: script, scope: sc, palette: palette)
                        }
                    }
                    .padding(12)
                }
                .background(palette.canvas)
            }
        }
        .background(palette.canvas)
        .task(id: "\(sc.hostId)::\(sc.workspaceId ?? "")") {
            if !sc.hostId.isEmpty, let wsId = sc.workspaceId {
                store.requestWorkspaceScripts(hostId: sc.hostId, workspaceId: wsId)
            } else {
                await store.refreshWorkspaceScripts()
            }
        }
    }

    @ViewBuilder
    private func scriptRowCard(
        script: FfiWorkspaceScriptInfo,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        let isBusy = busyScriptNames.contains(script.name)
        let isLogExpanded = expandedLogScripts.contains(script.name)
        let statusColor: Color = {
            switch script.status {
            case .running: return palette.direct
            case .failed: return palette.danger
            case .stopped: return palette.fgFaint
            }
        }()

        OrbitMacSurfaceCard(cornerRadius: 9, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)

                    Text(script.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let port = script.port {
                        Text(":\(port)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(script.status == .running ? palette.direct : palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                (script.status == .running ? palette.direct.opacity(0.12) : palette.subtleFill),
                                in: Capsule()
                            )
                    }

                    Spacer(minLength: 4)

                    if script.status == .running {
                        Button(OrbitL10n.tr("Restart")) {
                            restartScript(script.name, port: script.port, scope: scope)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(isBusy)

                        OrbitMacPillButton(
                            title: OrbitL10n.tr("Stop"),
                            systemImage: "stop.fill",
                            tint: palette.danger
                        ) {
                            stopScript(script.name, port: script.port, scope: scope)
                        }
                        .disabled(isBusy)
                    } else {
                        OrbitMacPillButton(
                            title: isBusy ? OrbitL10n.tr("Starting…") : OrbitL10n.tr("Start"),
                            systemImage: "play.fill",
                            isProminent: true
                        ) {
                            startScript(script.name, scope: scope)
                        }
                        .disabled(isBusy)
                    }
                }

                Text(script.command)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    if let proxyUrl = script.proxyUrl, !proxyUrl.isEmpty, script.status == .running {
                        Button {
                            if !scope.isLocalHost, let port = script.port {
                                openTunneledPreview(scriptName: script.name, port: port, hostId: scope.hostId)
                            } else {
                                store.openInspectorTab(.browser, title: script.name, targetId: proxyUrl)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "globe")
                                    .font(.system(size: 10))
                                Text(proxyUrl.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: ""))
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        OrbitInspectorIconButton(
                            systemName: "doc.on.doc",
                            palette: palette,
                            size: 20,
                            iconSize: 10,
                            tooltip: OrbitL10n.tr("Copy URL")
                        ) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(proxyUrl, forType: .string)
                            store.showToast(OrbitL10n.tr("Copied service URL"), style: .info)
                        }
                    }

                    if !scope.isLocalHost, let port = script.port, script.status == .running {
                        let isTunneling = tunnelingScriptNames.contains(script.name)
                        Button {
                            openTunneledPreview(scriptName: script.name, port: port, hostId: scope.hostId)
                        } label: {
                            HStack(spacing: 4) {
                                if isTunneling {
                                    ProgressView().controlSize(.mini).scaleEffect(0.6)
                                } else {
                                    Image(systemName: "network.badge.shield.half.filled")
                                        .font(.system(size: 10))
                                }
                                Text(OrbitL10n.tr("Tunnel Preview"))
                                    .font(.system(size: 11, weight: .medium))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(isTunneling)
                    }

                    Spacer(minLength: 4)

                    if let tid = script.terminalId, !tid.isEmpty {
                        Button {
                            if isLogExpanded {
                                expandedLogScripts.remove(script.name)
                            } else {
                                expandedLogScripts.insert(script.name)
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: isLogExpanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                Text(OrbitL10n.tr("Tail"))
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(palette.fgSecondary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            store.openInspectorTab(.terminal, title: script.name, targetId: tid)
                        } label: {
                            Label(OrbitL10n.tr("Terminal"), systemImage: "terminal")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if let err = script.lastError, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.danger)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                if isLogExpanded, let tid = script.terminalId, !tid.isEmpty {
                    OrbitScriptAnsiLogTailView(
                        store: store,
                        hostId: scope.hostId,
                        terminalId: tid,
                        palette: palette
                    )
                }
            }
            .padding(10)
        }
    }

    private func startScript(_ name: String, scope: OrbitInspectorTabScopeContext) {
        guard let core = store.session?.core,
              !scope.hostId.isEmpty,
              let wsId = scope.workspaceId, !wsId.isEmpty else {
            store.startWorkspaceScript(name: name)
            return
        }
        busyScriptNames.insert(name)
        Task { @MainActor in
            defer { busyScriptNames.remove(name) }
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.startWorkspaceScript(hostId: scope.hostId, workspaceId: wsId, scriptName: name)
                }
                store.showToast("\(OrbitL10n.tr("Started")) \(name)", style: .success)
                store.requestWorkspaceScripts(hostId: scope.hostId, workspaceId: wsId)
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func stopScript(_ name: String, port: UInt16?, scope: OrbitInspectorTabScopeContext) {
        guard let core = store.session?.core,
              !scope.hostId.isEmpty,
              let wsId = scope.workspaceId, !wsId.isEmpty else {
            store.stopWorkspaceScript(name: name)
            return
        }
        busyScriptNames.insert(name)
        Task { @MainActor in
            defer { busyScriptNames.remove(name) }
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.stopWorkspaceScript(hostId: scope.hostId, workspaceId: wsId, scriptName: name)
                }
                if let port {
                    _ = await store.closeRemotePreviewTunnel(hostId: scope.hostId, port: port)
                }
                store.showToast("\(OrbitL10n.tr("Stopped")) \(name)", style: .info)
                store.requestWorkspaceScripts(hostId: scope.hostId, workspaceId: wsId)
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func restartScript(_ name: String, port: UInt16?, scope: OrbitInspectorTabScopeContext) {
        guard let core = store.session?.core,
              !scope.hostId.isEmpty,
              let wsId = scope.workspaceId, !wsId.isEmpty else {
            busyScriptNames.insert(name)
            Task { @MainActor in
                store.stopWorkspaceScript(name: name)
                try? await Task.sleep(nanoseconds: 500_000_000)
                store.startWorkspaceScript(name: name)
                try? await Task.sleep(nanoseconds: 600_000_000)
                busyScriptNames.remove(name)
            }
            return
        }
        busyScriptNames.insert(name)
        Task { @MainActor in
            defer { busyScriptNames.remove(name) }
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.stopWorkspaceScript(hostId: scope.hostId, workspaceId: wsId, scriptName: name)
                }
                if let port {
                    _ = await store.closeRemotePreviewTunnel(hostId: scope.hostId, port: port)
                }
                try? await Task.sleep(nanoseconds: 350_000_000)
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.startWorkspaceScript(hostId: scope.hostId, workspaceId: wsId, scriptName: name)
                }
                store.showToast("\(OrbitL10n.tr("Restarted")) \(name)", style: .success)
                store.requestWorkspaceScripts(hostId: scope.hostId, workspaceId: wsId)
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func openTunneledPreview(scriptName: String, port: UInt16, hostId: String) {
        guard !hostId.isEmpty else { return }
        tunnelingScriptNames.insert(scriptName)
        Task { @MainActor in
            defer { tunnelingScriptNames.remove(scriptName) }
            if let localUrl = await store.openRemotePreviewTunnel(hostId: hostId, port: port), !localUrl.isEmpty {
                store.openInspectorTab(.browser, title: scriptName, targetId: localUrl)
            }
        }
    }
}

private struct OrbitScriptAnsiLogTailView: View {
    let store: OrbitMacAppStore
    let hostId: String
    let terminalId: String
    let palette: OrbitPalette

    @State private var parsedLines: [OrbitParsedAnsiLogLine] = []

    var body: some View {
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible

        VStack(alignment: .leading, spacing: 2) {
            if parsedLines.isEmpty {
                Text(OrbitL10n.tr("No buffered output yet — open Terminal to stream live logs."))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(parsedLines.enumerated()), id: \.offset) { _, line in
                            Text(ansiAttributedString(line))
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 130)
            }
        }
        .padding(8)
        .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .task(id: "\(hostId)::\(terminalId)::\(isAppVisible)") {
            guard isAppVisible else { return }
            await refreshTail()
            while !Task.isCancelled && OrbitMacAppVisibilityState.shared.isVisible {
                do {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                } catch {
                    break
                }
                guard !Task.isCancelled && OrbitMacAppVisibilityState.shared.isVisible else { break }
                await refreshTail()
            }
        }
    }

    private func refreshTail() async {
        let surface = OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: terminalId)
        let localTail = surface?.recentPlainTail(maxLines: 40) ?? ""
        let rawText: String
        if !localTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawText = localTail
        } else {
            let remoteLines = await store.fetchHostTerminalScrollbackLines(hostId: hostId)
            rawText = remoteLines.suffix(40).joined(separator: "\n")
        }
        guard !Task.isCancelled else { return }
        let parsed = OrbitAnsiParser.parseLogLines(rawText)
        if parsed != parsedLines {
            parsedLines = parsed
        }
    }

    private func ansiAttributedString(_ line: OrbitParsedAnsiLogLine) -> AttributedString {
        guard let spans = line.spans, !spans.isEmpty else {
            var plain = AttributedString(line.plain.isEmpty ? " " : line.plain)
            plain.swiftUI.font = .system(size: 11, design: .monospaced)
            plain.swiftUI.foregroundColor = palette.fgPrimary
            return plain
        }
        var combined = AttributedString()
        for span in spans {
            var segment = AttributedString(span.text)
            var font = Font.system(size: 11, design: .monospaced)
            if span.style?.bold == true {
                font = font.bold()
            }
            if span.style?.italic == true {
                font = font.italic()
            }
            segment.swiftUI.font = font

            if let fg = span.style?.fg {
                let color = Color(hex: OrbitAnsiParser.resolveColorHex(fg, isDark: palette.isDark))
                segment.swiftUI.foregroundColor = span.style?.dim == true ? color.opacity(0.65) : color
            } else {
                segment.swiftUI.foregroundColor = span.style?.dim == true ? palette.fgMuted : palette.fgPrimary
            }
            if let bg = span.style?.bg {
                segment.swiftUI.backgroundColor = Color(hex: OrbitAnsiParser.resolveColorHex(bg, isDark: palette.isDark))
            }
            if span.style?.underline == true {
                segment.swiftUI.underlineStyle = .single
            }
            if span.style?.strike == true {
                segment.swiftUI.strikethroughStyle = .single
            }
            combined.append(segment)
        }
        return combined
    }
}

// MARK: - Workspace Plugins Popover (`<= 280pt` Width) & Declarative AST UI Renderer (`OrbitPluginAstNode`)

public enum OrbitPluginAstDirection: String, Decodable, Equatable, Sendable {
    case horizontal
    case vertical
}

public enum OrbitPluginAstTone: String, Decodable, Equatable, Sendable {
    case neutral
    case info
    case success
    case warning
    case danger
}

public enum OrbitPluginAstButtonVariant: String, Decodable, Equatable, Sendable {
    case secondary
    case primary
}

public enum OrbitPluginAnyJsonValue: Decodable, Equatable, Sendable {
    case object([String: OrbitPluginAnyJsonValue])
    case array([OrbitPluginAnyJsonValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([OrbitPluginAnyJsonValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: OrbitPluginAnyJsonValue].self) {
            self = .object(dict)
        } else {
            self = .null
        }
    }

    func toFoundationObject() -> Any {
        switch self {
        case .null: return NSNull()
        case let .bool(b): return b
        case let .number(n): return n
        case let .string(s): return s
        case let .array(arr): return arr.map { $0.toFoundationObject() }
        case let .object(dict): return dict.mapValues { $0.toFoundationObject() }
        }
    }
}

/// Safe declarative plugin UI AST matching Rust `orbit_protocol::plugins::OrbitPluginUiNode`.
public indirect enum OrbitPluginAstNode: Decodable, Equatable, Sendable {
    case stack(direction: OrbitPluginAstDirection, gap: Int, children: [OrbitPluginAstNode])
    case card(title: String, subtitle: String?, children: [OrbitPluginAstNode])
    case keyValue(label: String, value: String, tone: OrbitPluginAstTone)
    case badge(text: String, tone: OrbitPluginAstTone)
    case table(columns: [String], rows: [[String]])
    case markdown(content: String)
    case button(label: String, actionId: String, variant: OrbitPluginAstButtonVariant, payload: OrbitPluginAnyJsonValue)
    case formInput(fieldId: String, label: String, placeholder: String?, value: String?)

    private enum CodingKeys: String, CodingKey {
        case type, direction, gap, children, title, subtitle, label, value, tone
        case text, columns, rows, content
        case actionId = "action_id"
        case variant, payload
        case fieldId = "field_id"
        case placeholder
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .type)
        switch kind {
        case "stack":
            let dir = try c.decodeIfPresent(OrbitPluginAstDirection.self, forKey: .direction) ?? .vertical
            let gap = try c.decodeIfPresent(Int.self, forKey: .gap) ?? 8
            let children = try c.decodeIfPresent([OrbitPluginAstNode].self, forKey: .children) ?? []
            self = .stack(direction: dir, gap: gap, children: children)
        case "card":
            let title = try c.decode(String.self, forKey: .title)
            let subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
            let children = try c.decodeIfPresent([OrbitPluginAstNode].self, forKey: .children) ?? []
            self = .card(title: title, subtitle: subtitle, children: children)
        case "key_value":
            let label = try c.decode(String.self, forKey: .label)
            let value = try c.decode(String.self, forKey: .value)
            let tone = try c.decodeIfPresent(OrbitPluginAstTone.self, forKey: .tone) ?? .neutral
            self = .keyValue(label: label, value: value, tone: tone)
        case "badge":
            let text = try c.decode(String.self, forKey: .text)
            let tone = try c.decodeIfPresent(OrbitPluginAstTone.self, forKey: .tone) ?? .neutral
            self = .badge(text: text, tone: tone)
        case "table":
            let columns = try c.decodeIfPresent([String].self, forKey: .columns) ?? []
            let rows = try c.decodeIfPresent([[String]].self, forKey: .rows) ?? []
            self = .table(columns: columns, rows: rows)
        case "markdown":
            let content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
            self = .markdown(content: content)
        case "button":
            let label = try c.decode(String.self, forKey: .label)
            let actionId = try c.decode(String.self, forKey: .actionId)
            let variant = try c.decodeIfPresent(OrbitPluginAstButtonVariant.self, forKey: .variant) ?? .secondary
            let payload = try c.decodeIfPresent(OrbitPluginAnyJsonValue.self, forKey: .payload) ?? .null
            self = .button(label: label, actionId: actionId, variant: variant, payload: payload)
        case "form_input":
            let fieldId = try c.decode(String.self, forKey: .fieldId)
            let label = try c.decode(String.self, forKey: .label)
            let placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
            let value = try c.decodeIfPresent(String.self, forKey: .value)
            self = .formInput(fieldId: fieldId, label: label, placeholder: placeholder, value: value)
        default:
            self = .markdown(content: "Unsupported plugin UI node: \(kind)")
        }
    }

    func collectInitialFormValues(into out: inout [String: String], depth: Int = 0) {
        guard depth <= 8 else { return }
        switch self {
        case let .formInput(fieldId, _, _, value):
            out[fieldId] = value ?? ""
        case let .stack(_, _, children), let .card(_, _, children):
            for child in children {
                child.collectInitialFormValues(into: &out, depth: depth + 1)
            }
        default:
            break
        }
    }
}

public struct OrbitPluginAstSpec: Decodable, Equatable, Sendable {
    public let root: OrbitPluginAstNode
}

public struct OrbitMacWorkspacePluginsPopover: View {
    @Bindable var store: OrbitMacAppStore

    @Environment(\.colorScheme) private var colorScheme
    @State private var plugins: [FfiInstalledPlugin] = []
    @State private var selectedPluginId: String? = nil
    @State private var isLoadingList: Bool = false

    public init(store: OrbitMacAppStore) {
        self.store = store
    }

    private var palette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    private var hostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var workspacePlugins: [FfiInstalledPlugin] {
        let source = plugins.isEmpty ? store.installedPlugins : plugins
        return source.filter { plugin in
            plugin.enabled && plugin.manifest.uiSlots.contains(where: {
                $0.slot == .sidePanelTab || $0.slot == .stageCard
            })
        }
    }

    public var body: some View {
        let pal = palette
        let activeList = workspacePlugins
        let selectedPlugin = activeList.first(where: { $0.manifest.id == selectedPluginId }) ?? activeList.first

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(pal.fgSecondary)
                Text(OrbitL10n.tr("Workspace Plugins"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(pal.fgPrimary)
                Spacer()
            }

            OrbitMacHairline()

            if isLoadingList && activeList.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Loading plugins…"))
                        .font(.system(size: 13))
                        .foregroundStyle(pal.fgMuted)
                }
                .padding(.vertical, 12)
            } else if activeList.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("No active workspace UI plugins"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(pal.fgSecondary)
                    Text(OrbitL10n.tr("Enable WASM plugins declaring side_panel_tab or stage_card UI slots in Settings → Plugins."))
                        .font(.system(size: 11))
                        .foregroundStyle(pal.fgMuted)
                }
                .padding(.vertical, 8)
            } else {
                if activeList.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(activeList, id: \.manifest.id) { item in
                                let isSelected = item.manifest.id == selectedPlugin?.manifest.id
                                Button {
                                    selectedPluginId = item.manifest.id
                                } label: {
                                    Text(item.manifest.name)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? pal.fgPrimary : pal.fgSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(isSelected ? pal.activeRowFill : pal.elevated, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if let plugin = selectedPlugin,
                   let slotDecl = plugin.manifest.uiSlots.first(where: { $0.slot == .sidePanelTab || $0.slot == .stageCard }) {
                    ScrollView {
                        OrbitPluginSlotRendererCard(
                            store: store,
                            hostId: hostId,
                            plugin: plugin,
                            slotDecl: slotDecl,
                            palette: pal
                        )
                    }
                    .frame(maxHeight: 400)
                }
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(pal.drawer)
        .task(id: hostId) {
            await loadPlugins()
        }
    }

    private func loadPlugins() async {
        guard let core = store.session?.core, !hostId.isEmpty else { return }
        isLoadingList = true
        defer { isLoadingList = false }
        let hid = hostId
        do {
            let loaded = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPlugins(hostId: hid)
            }
            plugins = loaded
            if selectedPluginId == nil {
                selectedPluginId = workspacePlugins.first?.manifest.id
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct OrbitPluginSlotRendererCard: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let plugin: FfiInstalledPlugin
    let slotDecl: FfiOrbitPluginUiSlotDecl
    let palette: OrbitPalette

    @State private var spec: OrbitPluginAstSpec? = nil
    @State private var formValues: [String: String] = [:]
    @State private var isLoading: Bool = false
    @State private var busyActionId: String? = nil
    @State private var errorMessage: String? = nil
    @State private var lastOpOutput: String? = nil

    private var slotJsonString: String {
        switch slotDecl.slot {
        case .sidePanelTab: return "\"side_panel_tab\""
        case .stageCard: return "\"stage_card\""
        case .settingsPanel: return "\"settings_panel\""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(slotDecl.title.isEmpty ? plugin.manifest.name : slotDecl.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Text("\(plugin.manifest.id) · v\(plugin.manifest.version)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
            }

            if let errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Text(errorMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Spacer()
                    Button(OrbitL10n.tr("Retry")) {
                        Task { @MainActor in await renderPluginUI(actionId: nil, payloadJson: nil) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(8)
                .background(palette.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
            }

            if isLoading && spec == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Rendering plugin UI…"))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.vertical, 12)
            } else if let spec {
                OrbitPluginAstNodeView(
                    node: spec.root,
                    depth: 1,
                    palette: palette,
                    formValues: $formValues,
                    busyActionId: busyActionId,
                    onAction: { actionId, payload in
                        Task { @MainActor in
                            await dispatchPluginAction(actionId: actionId, payload: payload)
                        }
                    }
                )
            }

            if let output = lastOpOutput, !output.isEmpty {
                ScrollView {
                    Text(output)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 120)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(10)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .task(id: "\(hostId)::\(plugin.manifest.id)::\(slotJsonString)::\(store.activeCwd)") {
            await renderPluginUI(actionId: nil, payloadJson: nil)
        }
    }

    private func renderPluginUI(actionId: String?, payloadJson: String?) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        if actionId != nil {
            busyActionId = actionId
        } else {
            isLoading = true
        }
        errorMessage = nil
        defer {
            isLoading = false
            busyActionId = nil
        }

        let hid = hostId
        let pid = plugin.manifest.id
        let slot = slotJsonString
        let cwd = store.activeCwd
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.renderPluginUiJson(
                    hostId: hid,
                    pluginId: pid,
                    slotJson: slot,
                    cwd: cwd.isEmpty ? nil : cwd,
                    actionId: actionId,
                    payloadJson: payloadJson
                )
            }
            guard let data = json.data(using: .utf8) else {
                errorMessage = OrbitL10n.tr("Plugin returned empty UI payload")
                return
            }
            let decoded = try JSONDecoder().decode(OrbitPluginAstSpec.self, from: data)
            spec = decoded
            var initial: [String: String] = [:]
            decoded.root.collectInitialFormValues(into: &initial)
            for (k, v) in initial where formValues[k] == nil {
                formValues[k] = v
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func dispatchPluginAction(actionId: String, payload: OrbitPluginAnyJsonValue) async {
        let mergedObj: [String: Any]
        if case let .object(dict) = payload {
            var base = dict.mapValues { $0.toFoundationObject() }
            base["fields"] = formValues
            mergedObj = base
        } else {
            mergedObj = ["payload": payload.toFoundationObject(), "fields": formValues]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: mergedObj),
              let mergedJson = String(data: data, encoding: .utf8) else {
            return
        }

        let isMcpOp = plugin.manifest.mcpOps.contains(where: { $0.name == actionId })
        if isMcpOp, let desktop = store.desktopBridge {
            busyActionId = actionId
            errorMessage = nil
            defer { busyActionId = nil }
            let hid = hostId
            let pid = plugin.manifest.id
            let cwd = store.activeCwd
            do {
                let output = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.invokePluginOpJson(
                        hostId: hid,
                        pluginId: pid,
                        op: actionId,
                        argsJson: mergedJson,
                        cwd: cwd.isEmpty ? nil : cwd
                    )
                }
                lastOpOutput = output
            } catch {
                errorMessage = error.localizedDescription
            }
            return
        }

        await renderPluginUI(actionId: actionId, payloadJson: mergedJson)
    }
}

private struct OrbitPluginAstNodeView: View {
    let node: OrbitPluginAstNode
    let depth: Int
    let palette: OrbitPalette
    @Binding var formValues: [String: String]
    let busyActionId: String?
    let onAction: (String, OrbitPluginAnyJsonValue) -> Void

    var body: some View {
        if depth > 8 {
            EmptyView()
        } else {
            renderBody()
        }
    }

    @ViewBuilder
    private func renderBody() -> some View {
        switch node {
        case let .stack(direction, gap, children):
            let spacing = CGFloat(min(32, max(0, gap)))
            if direction == .horizontal {
                HStack(alignment: .center, spacing: spacing) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        OrbitPluginAstNodeView(
                            node: child,
                            depth: depth + 1,
                            palette: palette,
                            formValues: $formValues,
                            busyActionId: busyActionId,
                            onAction: onAction
                        )
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        OrbitPluginAstNodeView(
                            node: child,
                            depth: depth + 1,
                            palette: palette,
                            formValues: $formValues,
                            busyActionId: busyActionId,
                            onAction: onAction
                        )
                    }
                }
            }

        case let .card(title, subtitle, children):
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
                if !children.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                            OrbitPluginAstNodeView(
                                node: child,
                                depth: depth + 1,
                                palette: palette,
                                formValues: $formValues,
                                busyActionId: busyActionId,
                                onAction: onAction
                            )
                        }
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.drawer, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )

        case let .keyValue(label, value, tone):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                Spacer(minLength: 6)
                Text(value)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(toneColor(tone))
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)

        case let .badge(text, tone):
            let color = toneColor(tone)
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(color.opacity(0.12), in: Capsule())

        case let .table(columns, rows):
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, col in
                            Text(col)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(minWidth: 84, alignment: .leading)
                        }
                    }
                    .background(palette.subtleFill)
                    OrbitMacHairline()
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(cell)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .frame(minWidth: 84, alignment: .leading)
                            }
                        }
                        OrbitMacHairline()
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

        case let .markdown(content):
            OrbitSafePluginMarkdownView(content: content, palette: palette)

        case let .button(label, actionId, variant, payload):
            let isBusy = busyActionId == actionId
            if variant == .primary {
                Button {
                    onAction(actionId, payload)
                } label: {
                    HStack(spacing: 5) {
                        if isBusy { ProgressView().controlSize(.mini).scaleEffect(0.65) }
                        Text(label)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busyActionId != nil)
            } else {
                Button {
                    onAction(actionId, payload)
                } label: {
                    HStack(spacing: 5) {
                        if isBusy { ProgressView().controlSize(.mini).scaleEffect(0.65) }
                        Text(label)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busyActionId != nil)
            }

        case let .formInput(fieldId, label, placeholder, _):
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                TextField(
                    placeholder ?? "",
                    text: Binding(
                        get: { formValues[fieldId] ?? "" },
                        set: { formValues[fieldId] = $0 }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
            }
        }
    }

    private func toneColor(_ tone: OrbitPluginAstTone) -> Color {
        switch tone {
        case .neutral: return palette.fgPrimary
        case .info: return palette.accentSky
        case .success: return palette.direct
        case .warning: return palette.warning
        case .danger: return palette.danger
        }
    }
}

private struct OrbitSafePluginMarkdownView: View {
    let content: String
    let palette: OrbitPalette

    var body: some View {
        let lines = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Spacer().frame(height: 2)
                } else if trimmed.hasPrefix("### ") || trimmed.hasPrefix("## ") || trimmed.hasPrefix("# ") {
                    let headingText = trimmed.drop(while: { $0 == "#" || $0 == " " })
                    renderInlineLine(String(headingText), isHeading: true)
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .top, spacing: 6) {
                        Text("•").foregroundStyle(palette.fgFaint)
                        renderInlineLine(String(trimmed.dropFirst(2)), isHeading: false)
                    }
                } else {
                    renderInlineLine(rawLine, isHeading: false)
                }
            }
        }
    }

    @ViewBuilder
    private func renderInlineLine(_ line: String, isHeading: Bool) -> some View {
        let tokens = OrbitPluginUiSafety.tokenizeSafeMarkdownLine(line)
        let firstLink: (String, String)? = tokens.compactMap {
            if case let .link(label, href) = $0 { return (label, href) }
            return nil
        }.first

        HStack(spacing: 4) {
            tokens.reduce(Text("")) { acc, tok in
                switch tok {
                case let .text(s):
                    return acc + Text(s)
                case let .code(s):
                    return acc + Text(s).font(.system(size: 11, design: .monospaced))
                case let .strong(s):
                    return acc + Text(s).bold()
                case let .link(label, _):
                    return acc + Text(label).underline().foregroundColor(palette.accentSky)
                }
            }
            .font(.system(size: isHeading ? 13 : 11, weight: isHeading ? .semibold : .regular))
            .foregroundStyle(isHeading ? palette.fgPrimary : palette.fgSecondary)
            .textSelection(.enabled)

            if let link = firstLink,
               OrbitPluginUiSafety.isSafePluginUrl(link.1),
               let url = URL(string: link.1) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .help(link.1)
            }
        }
    }
}
