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
        if sc.matchesActiveStoreHostAndCwd(store) {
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
            if !scripts.isEmpty {
                OrbitInspectorPaneHeader(palette: palette) {
                    Circle()
                        .fill(runningCount > 0 ? palette.direct : palette.fgFaint)
                        .frame(width: 6, height: 6)

                    Text(
                        runningCount > 0
                            ? OrbitL10n.fmt("%d running of %d", runningCount, scripts.count)
                            : OrbitL10n.fmt("%d configured", scripts.count)
                    )
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)

                    Spacer()

                    Text("\(runningCount)/\(scripts.count)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(runningCount > 0 ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((runningCount > 0 ? palette.direct : palette.fgMuted).opacity(0.12), in: Capsule())
                }
            }

            if scripts.isEmpty {
                OrbitInspectorStateView(
                    kind: .empty(systemImage: OrbitMacInspectorView.iconName(for: .scripts)),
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
                .orbitGlassScrollEdgeEffect(.top)
                .background(palette.canvas)
            }
        }
        .background(palette.canvas)
        .task(id: "\(sc.hostId)::\(sc.workspaceId ?? "")") {
            if !sc.hostId.isEmpty, let wsId = sc.workspaceId, !wsId.isEmpty {
                store.requestWorkspaceScripts(hostId: sc.hostId, workspaceId: wsId)
            } else if sc.matchesActiveStoreHostAndCwd(store) {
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
                            .padding(.vertical, 2)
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
                                openTunneledPreview(scriptName: script.name, port: port, scope: scope)
                            } else {
                                scope.openInspectorTab(.browser, title: script.name, targetId: proxyUrl, store: store)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "globe")
                                    .font(.system(size: 11))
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
                            iconSize: 11,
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
                            openTunneledPreview(scriptName: script.name, port: port, scope: scope)
                        } label: {
                            HStack(spacing: 4) {
                                if isTunneling {
                                    OrbitMacActivitySpinner(.inline)
                                } else {
                                    Image(systemName: "network.badge.shield.half.filled")
                                        .font(.system(size: 11))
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
                                    .font(.system(size: 11, weight: .semibold))
                                Text(OrbitL10n.tr("Tail"))
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(palette.fgSecondary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            scope.openInspectorTab(.terminal, title: script.name, targetId: tid, store: store)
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
            store.showToast(OrbitL10n.tr("Workspace scope is not ready on this host"), style: .warning)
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
            store.showToast(OrbitL10n.tr("Workspace scope is not ready on this host"), style: .warning)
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
            store.showToast(OrbitL10n.tr("Workspace scope is not ready on this host"), style: .warning)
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

    private func openTunneledPreview(scriptName: String, port: UInt16, scope: OrbitInspectorTabScopeContext) {
        guard !scope.hostId.isEmpty else { return }
        tunnelingScriptNames.insert(scriptName)
        Task { @MainActor in
            defer { tunnelingScriptNames.remove(scriptName) }
            if let localUrl = await store.openRemotePreviewTunnel(hostId: scope.hostId, port: port), !localUrl.isEmpty {
                scope.openInspectorTab(.browser, title: scriptName, targetId: localUrl, store: store)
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
                            Text(OrbitAnsiAttributedRenderer.render(line: line, fontSize: 11, palette: palette))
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
            let remoteLines = await store.fetchTerminalScrollbackLines(hostId: hostId, terminalId: terminalId)
            rawText = remoteLines.suffix(40).joined(separator: "\n")
        }
        guard !Task.isCancelled else { return }
        let parsed = await Task.detached(priority: .utility) {
            OrbitAnsiParser.parseLogLines(rawText)
        }.value
        guard !Task.isCancelled else { return }
        if parsed != parsedLines {
            parsedLines = parsed
        }
    }
}
