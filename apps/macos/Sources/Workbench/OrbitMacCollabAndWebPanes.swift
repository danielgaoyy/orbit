import AppKit
import Foundation
import SwiftUI
import WebKit

// MARK: - 1. Subagent & Peer Split Pane (Reuses 120Hz OrbitStageDocumentView + OrbitStageStorePool)

private struct OrbitReusableStageCanvasView: NSViewRepresentable {
    let entries: [OrbitStageRenderEntry]
    let isDark: Bool
    let density: OrbitPlatformDensity

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        let docView = OrbitStageDocumentView()
        scrollView.documentView = docView
        updateDocument(docView, scrollView: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let docView = scrollView.documentView as? OrbitStageDocumentView else { return }
        updateDocument(docView, scrollView: scrollView)
    }

    private func updateDocument(_ docView: OrbitStageDocumentView, scrollView: NSScrollView) {
        let bg = isDark ? NSColor.orbitHex("#0E1015") : NSColor.orbitHex("#FCFCFE")
        scrollView.backgroundColor = bg
        docView.isDark = isDark
        docView.styleSignature = "\(density.readingFontSize)|\(density.codeFontSize)|\(density.uiScale)|\(isDark ? 1 : 0)"
        docView.maxReadingWidth = 680
        docView.bottomContentInset = 32
        if docView.entries != entries {
            docView.applyEntries(entries)
        }
    }
}

struct OrbitMacSubagentWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetAgentId: String?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = store.fleet.selectedHostId ?? ""
        let resolvedId = (targetAgentId?.isEmpty == false ? targetAgentId : nil) ?? ""
        let scope = (!hostId.isEmpty && !resolvedId.isEmpty)
            ? OrbitSessionScopeKey(hostId: hostId, agentId: resolvedId)
            : nil
        let stageStore = scope.flatMap { store.stagePool.existingStore(for: $0) }
        let entries = OrbitStageRichTextBuilder.buildEntries(
            turns: stageStore?.turns ?? [],
            isDark: palette.isDark,
            density: preferences.density
        )

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "person.2.wave.2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(resolvedId.isEmpty ? OrbitL10n.tr("Subagent / Peer") : resolvedId)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer()
                if let scope {
                    OrbitMacPillButton(title: OrbitL10n.tr("Focus Main"), systemImage: "arrow.up.left.square") {
                        store.selectSession(hostId: scope.hostId, agentId: scope.agentId)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            if let scope {
                OrbitReusableStageCanvasView(
                    entries: entries,
                    isDark: palette.isDark,
                    density: preferences.density
                )
                OrbitMacHairline()
                OrbitSubagentReplyInputBar(store: store, scope: scope, palette: palette)
            } else {
                Text(OrbitL10n.tr("Select a subagent or mission peer to inspect live output"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(hostId)::\(resolvedId)") {
            if let scope {
                await store.hydrateAuxStageStore(scope: scope)
            }
        }
    }
}

/// Isolated reply input child view so keystrokes never trigger `OrbitStageRichTextBuilder.buildEntries`.
private struct OrbitSubagentReplyInputBar: View {
    @Bindable var store: OrbitMacAppStore
    let scope: OrbitSessionScopeKey
    let palette: OrbitPalette
    @State private var replyDraft: String = ""

    var body: some View {
        HStack(spacing: 8) {
            TextField(OrbitL10n.tr("Send steer message to subagent…"), text: $replyDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
                .onSubmit { sendNow() }
            Button(OrbitL10n.tr("Send")) {
                sendNow()
            }
            .controlSize(.small)
            .disabled(replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.drawer)
    }

    private func sendNow() {
        let text = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        replyDraft = ""
        Task { @MainActor in
            await store.sendDirectMessage(to: scope, prompt: text)
        }
    }
}

// MARK: - 2. `/btw` Side Question Workbench Pane

public final class OrbitSideQuestionStreamAdapter: SideQuestionListener, @unchecked Sendable {
    private let onEvent: @Sendable (FfiSideQuestionEvent) -> Void

    public init(onEvent: @escaping @Sendable (FfiSideQuestionEvent) -> Void) {
        self.onEvent = onEvent
    }

    public func onSideQuestionEvent(event: FfiSideQuestionEvent) {
        onEvent(event)
    }
}

struct OrbitMacSideQuestionWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @State private var questionInput: String = ""

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text("/btw \(OrbitL10n.tr("Side Question"))")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if store.isSideQuestionStreaming {
                    OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), systemImage: "stop.fill") {
                        store.cancelActiveSideQuestion()
                    }
                } else {
                    OrbitMacPillButton(title: OrbitL10n.tr("Clear"), systemImage: "trash") {
                        store.resetSideQuestion()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if store.sideQuestionMessages.isEmpty {
                        Text(OrbitL10n.tr("Ask a side question without interrupting the active coding turn."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.top, 16)
                    } else {
                        ForEach(store.sideQuestionMessages) { msg in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(msg.isUser ? OrbitL10n.tr("You") : "/btw")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(msg.isUser ? palette.accentSky : palette.fgMuted)
                                Text(msg.text.isEmpty ? "…" : msg.text)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(palette.fgPrimary)
                                    .textSelection(.enabled)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                msg.isUser ? palette.elevated : palette.code,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                        }
                    }
                }
                .padding(12)
            }

            OrbitMacHairline()
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Ask /btw about this codebase or turn…"), text: $questionInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .onSubmit { submitQuestion() }
                Button(OrbitL10n.tr("Ask")) {
                    submitQuestion()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isSideQuestionStreaming || questionInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)
        }
    }

    private func submitQuestion() {
        guard !store.isSideQuestionStreaming else { return }
        let q = questionInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        questionInput = ""
        store.askSideQuestion(q)
    }
}

// MARK: - 3. Mission Workspace Board (`BOARD.md` CAS Editor)

struct OrbitMacWorkspaceBoardWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @State private var boardDraft: String = ""
    @State private var isEditing: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let board = store.activeWorkspaceBoard

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.3.group")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text("BOARD.md")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                if let rev = board?.revision {
                    Text("r\(rev)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
                Spacer()
                if isEditing {
                    OrbitMacPillButton(title: OrbitL10n.tr("Save CAS"), systemImage: "checkmark") {
                        Task { @MainActor in
                            if await store.saveWorkspaceBoardCas(content: boardDraft) {
                                isEditing = false
                            }
                        }
                    }
                    OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), systemImage: "xmark") {
                        isEditing = false
                    }
                } else {
                    OrbitMacPillButton(title: OrbitL10n.tr("Edit"), systemImage: "pencil") {
                        boardDraft = board?.content ?? ""
                        isEditing = true
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            if isEditing {
                TextEditor(text: $boardDraft)
                    .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .background(palette.code)
            } else {
                ScrollView {
                    Text((board?.content.isEmpty == false ? board?.content : nil) ?? OrbitL10n.tr("No workspace board entries yet."))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(12)
                }
                .background(palette.code)
            }
        }
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeWorkspaceId ?? "")") {
            isEditing = false
            await store.refreshWorkspaceBoard()
        }
    }
}

// MARK: - 4. Workspace Scripts Panel

struct OrbitMacScriptsWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "play.square.stack")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Workspace Scripts"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    Task { @MainActor in await store.refreshWorkspaceScripts() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if store.activeWorkspaceScripts.isEmpty {
                        Text(OrbitL10n.tr("No workspace scripts detected in this workspace."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.top, 14)
                    } else {
                        ForEach(store.activeWorkspaceScripts, id: \.name) { script in
                            OrbitMacSurfaceCard(cornerRadius: 8, fill: palette.elevated) {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(script.name)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                        Text(script.command)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if let tid = script.terminalId, !tid.isEmpty {
                                        OrbitMacPillButton(title: OrbitL10n.tr("Logs"), systemImage: "terminal") {
                                            store.openInspectorTab(.terminal, title: script.name, targetId: tid)
                                        }
                                    }
                                    OrbitMacPillButton(title: OrbitL10n.tr("Run"), systemImage: "play.fill") {
                                        store.startWorkspaceScript(name: script.name)
                                    }
                                    OrbitMacPillButton(title: OrbitL10n.tr("Stop"), systemImage: "stop.fill") {
                                        store.stopWorkspaceScript(name: script.name)
                                    }
                                }
                                .padding(10)
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeWorkspaceId ?? "")") {
            await store.refreshWorkspaceScripts()
        }
    }
}

// MARK: - 5. Strictly Sandboxed `WKWebView` Policy & Artifacts / Browser Panes

public enum OrbitSandboxedWebPolicy {
    /// Strict scheme allowlist for sandboxed `WKWebView` panes (MCP Apps & Browser Preview):
    /// - When `isInlineHtmlMode == true` (untrusted HTML artifact loaded with `baseURL: nil`),
    ///   ONLY `about:blank` is permitted so artifacts cannot redirect to external `https://` or
    ///   loopback `http://127.0.0.1` services!
    /// - In Browser Preview mode, allows `https://`, loopback `http://`, and `about:blank`;
    ///   strictly blocks `file://`, `data:text/html`, `javascript:`, and arbitrary OS schemes.
    public static func isAllowedNavigationURL(_ url: URL, isInlineHtmlMode: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if isInlineHtmlMode {
            return scheme == "about" && url.absoluteString.lowercased() == "about:blank"
        }
        switch scheme {
        case "https", "about":
            return true
        case "http":
            guard let host = url.host?.lowercased() else { return false }
            return host == "127.0.0.1" || host == "localhost" || host == "::1" || host.hasSuffix(".local")
        default:
            return false
        }
    }
}

private struct OrbitSandboxedWebView: NSViewRepresentable {
    let url: URL?
    let htmlContent: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(isInlineHtmlMode: htmlContent != nil)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Ephemeral non-persistent store: zero shared cookies, cache, or IndexedDB with host browsers.
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        loadContent(into: webView, coordinator: context.coordinator)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.isInlineHtmlMode = htmlContent != nil
        loadContent(into: webView, coordinator: context.coordinator)
    }

    private func loadContent(into webView: WKWebView, coordinator: Coordinator) {
        if let html = htmlContent {
            if coordinator.lastLoadedHtml != html {
                coordinator.lastLoadedHtml = html
                coordinator.lastLoadedUrl = nil
                webView.loadHTMLString(html, baseURL: nil)
            }
        } else if let url, OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
            if coordinator.lastLoadedUrl != url {
                coordinator.lastLoadedUrl = url
                coordinator.lastLoadedHtml = nil
                webView.load(URLRequest(url: url))
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var isInlineHtmlMode: Bool
        var lastLoadedUrl: URL?
        var lastLoadedHtml: String?

        init(isInlineHtmlMode: Bool) {
            self.isInlineHtmlMode = isInlineHtmlMode
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let target = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let allowed = OrbitSandboxedWebPolicy.isAllowedNavigationURL(target, isInlineHtmlMode: isInlineHtmlMode)
            decisionHandler(allowed ? .allow : .cancel)
        }
    }
}

struct OrbitMacArtifactsWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedArtifactId: String?

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let activeDetail = store.activeArtifactDetail

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Artifacts (Sandboxed)"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    Task { @MainActor in await store.refreshArtifacts() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            if !store.activeArtifacts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.activeArtifacts, id: \.artifactId) { item in
                            let isSelected = (selectedArtifactId ?? activeDetail?.summary.artifactId) == item.artifactId
                            Button {
                                selectedArtifactId = item.artifactId
                                Task { @MainActor in await store.loadArtifactDetail(artifactId: item.artifactId) }
                            } label: {
                                Text(item.title)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(isSelected ? palette.activeRowFill : palette.elevated, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                OrbitMacHairline()
            }

            if let detail = activeDetail {
                let isHtml = (detail.summary.mimeType?.contains("html") == true)
                    || (detail.summary.language?.lowercased() == "html")
                    || detail.content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
                if isHtml {
                    OrbitSandboxedWebView(url: nil, htmlContent: detail.content)
                } else {
                    ScrollView {
                        Text(detail.content)
                            .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .background(palette.code)
                }
            } else {
                Text(OrbitL10n.tr("No artifacts generated for this workspace yet."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeWorkspaceId ?? "")::\(store.activeScope?.agentId ?? "")") {
            await store.refreshArtifacts()
            if let first = store.activeArtifacts.first {
                selectedArtifactId = first.artifactId
                await store.loadArtifactDetail(artifactId: first.artifactId)
            }
        }
    }
}

struct OrbitMacBrowserWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @State private var urlInput: String = "http://127.0.0.1:3000"
    @State private var loadedURL: URL?

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                TextField("https:// or http://localhost:…", text: $urlInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                    .onSubmit { navigate() }
                Button(OrbitL10n.tr("Go")) { navigate() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            if let loadedURL {
                OrbitSandboxedWebView(url: loadedURL, htmlContent: nil)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Ephemeral Sandboxed Preview"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Allows HTTPS and loopback HTTP (localhost/127.0.0.1) only; file:// is blocked."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func navigate() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed), OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed) else {
            store.showToast(OrbitL10n.tr("Blocked URL scheme — only HTTPS and loopback HTTP are allowed"))
            return
        }
        loadedURL = parsed
    }
}
