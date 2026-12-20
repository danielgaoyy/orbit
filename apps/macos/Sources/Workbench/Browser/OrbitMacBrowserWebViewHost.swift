import AppKit
import Foundation
import SwiftUI
import WebKit

// MARK: - Docked Persistent WebView Host (Detaches on Inactive Tab to Pause Hidden Layout Work)

@MainActor
@Observable
final class OrbitBrowserNavController {
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var currentURLString: String = ""
    var pageTitle: String = ""
    @ObservationIgnored
    weak var webView: WKWebView?

    func reset() {
        canGoBack = false
        canGoForward = false
        isLoading = false
        currentURLString = ""
        pageTitle = ""
        webView = nil
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reloadOrStop() {
        if isLoading {
            webView?.stopLoading()
        } else {
            webView?.reload()
        }
    }
}

@MainActor
final class OrbitBrowserHostContainerView: NSView {
    private(set) weak var mountedWebView: WKWebView?

    func mountIfNeeded(_ webView: WKWebView) {
        if webView.superview === self {
            mountedWebView = webView
            return
        }
        unmountIfPresent()
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        mountedWebView = webView
    }

    func unmountIfPresent() {
        if let current = mountedWebView, current.superview === self {
            current.removeFromSuperview()
        }
        mountedWebView = nil
    }
}

struct OrbitPersistentBrowserWebView: NSViewRepresentable {
    let surfaceKey: String
    let targetURL: URL
    let isDetached: Bool
    let isTabVisible: Bool
    let reattachNonce: UInt64
    let navController: OrbitBrowserNavController

    func makeCoordinator() -> Coordinator {
        Coordinator(surfaceKey: surfaceKey, navController: navController)
    }

    func makeNSView(context: Context) -> OrbitBrowserHostContainerView {
        let container = OrbitBrowserHostContainerView()
        sync(container: container, coordinator: context.coordinator)
        return container
    }

    func updateNSView(_ container: OrbitBrowserHostContainerView, context: Context) {
        context.coordinator.surfaceKey = surfaceKey
        sync(container: container, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ container: OrbitBrowserHostContainerView, coordinator: Coordinator) {
        // Detach from view hierarchy and clear navigationDelegate when switching away from the Browser
        // tab so hidden WebKit layouts / ResizeObservers pause completely without retaining the SwiftUI coordinator.
        if !OrbitMacBrowserSurfaceRegistry.shared.isDetached(surfaceKey: coordinator.surfaceKey) {
            if let liveWebView = container.mountedWebView
                ?? OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: coordinator.surfaceKey)
            {
                if liveWebView.navigationDelegate === coordinator {
                    liveWebView.navigationDelegate = nil
                }
                if liveWebView.uiDelegate === coordinator {
                    liveWebView.uiDelegate = nil
                }
            }
            if coordinator.navController.webView != nil {
                coordinator.navController.webView = nil
            }
            container.unmountIfPresent()
        }
    }

    private func sync(container: OrbitBrowserHostContainerView, coordinator: Coordinator) {
        guard !isDetached else {
            container.unmountIfPresent()
            return
        }
        guard isTabVisible else {
            if let mounted = container.mountedWebView {
                if mounted.navigationDelegate === coordinator {
                    mounted.navigationDelegate = nil
                }
                if mounted.uiDelegate === coordinator {
                    mounted.uiDelegate = nil
                }
            }
            container.unmountIfPresent()
            return
        }

        let webView = OrbitMacBrowserSurfaceRegistry.shared.webView(for: surfaceKey)
        let didJustReattach = coordinator.lastReattachNonce != reattachNonce
        coordinator.lastReattachNonce = reattachNonce

        container.mountIfNeeded(webView)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        navController.webView = webView
        coordinator.syncFromWebView(webView)

        guard OrbitSandboxedWebPolicy.isAllowedNavigationURL(targetURL, isInlineHtmlMode: false) else { return }
        if (coordinator.lastRequestedURL == nil || didJustReattach), webView.url != nil {
            coordinator.lastRequestedURL = targetURL
            return
        }
        if coordinator.lastRequestedURL != targetURL {
            coordinator.lastRequestedURL = targetURL
            if webView.url != targetURL {
                webView.load(URLRequest(url: targetURL))
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var surfaceKey: String
        let navController: OrbitBrowserNavController
        var lastRequestedURL: URL?
        var lastReattachNonce: UInt64 = 0

        init(surfaceKey: String, navController: OrbitBrowserNavController) {
            self.surfaceKey = surfaceKey
            self.navController = navController
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil,
               let target = navigationAction.request.url,
               OrbitSandboxedWebPolicy.isAllowedNavigationURL(target, isInlineHtmlMode: false)
            {
                webView.load(URLRequest(url: target))
            }
            return nil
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
            let allowed = OrbitSandboxedWebPolicy.isAllowedNavigationURL(target, isInlineHtmlMode: false)
            decisionHandler(allowed ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            syncFromWebView(webView)
            navController.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            syncFromWebView(webView)
            navController.isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            syncFromWebView(webView)
            navController.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            syncFromWebView(webView)
            navController.isLoading = false
        }

        func syncFromWebView(_ webView: WKWebView) {
            navController.canGoBack = webView.canGoBack
            navController.canGoForward = webView.canGoForward
            navController.isLoading = webView.isLoading
            if let url = webView.url?.absoluteString, !url.isEmpty {
                navController.currentURLString = url
            }
            if let title = webView.title, !title.isEmpty {
                navController.pageTitle = title
            }
        }
    }
}

// MARK: - Live CDP Interactive Overlay & Protocol Models

struct OrbitCdpInteractiveCanvasOverlay: NSViewRepresentable {
    let onNormalizedTap: (CGPoint) -> Void
    let onScroll: (Double, Double) -> Void

    func makeNSView(context: Context) -> InteractiveNSView {
        let view = InteractiveNSView()
        view.onNormalizedTap = onNormalizedTap
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: InteractiveNSView, context: Context) {
        nsView.onNormalizedTap = onNormalizedTap
        nsView.onScroll = onScroll
    }

    static func dismantleNSView(_ nsView: InteractiveNSView, coordinator: ()) {
        nsView.cancelPendingScrollFlush()
    }

    @MainActor
    final class InteractiveNSView: NSView {
        var onNormalizedTap: ((CGPoint) -> Void)?
        var onScroll: ((Double, Double) -> Void)?
        private var pendingDeltaX: Double = 0
        private var pendingDeltaY: Double = 0
        private var flushTask: Task<Void, Never>? = nil

        override var isFlipped: Bool { true }

        func cancelPendingScrollFlush() {
            flushTask?.cancel()
            flushTask = nil
            pendingDeltaX = 0
            pendingDeltaY = 0
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                cancelPendingScrollFlush()
            }
        }

        override func mouseUp(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.width > 1, bounds.height > 1 else { return }
            let normX = max(0, min(1, point.x / bounds.width))
            let normY = max(0, min(1, point.y / bounds.height))
            onNormalizedTap?(CGPoint(x: normX, y: normY))
        }

        override func scrollWheel(with event: NSEvent) {
            let multiplier: Double = event.hasPreciseScrollingDeltas ? 1.4 : 24.0
            pendingDeltaX += -Double(event.scrollingDeltaX) * multiplier
            pendingDeltaY += -Double(event.scrollingDeltaY) * multiplier
            guard flushTask == nil else { return }
            flushTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 140_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                let dx = self.pendingDeltaX
                let dy = self.pendingDeltaY
                self.pendingDeltaX = 0
                self.pendingDeltaY = 0
                self.flushTask = nil
                if abs(dx) >= 1 || abs(dy) >= 1 {
                    self.onScroll?(dx.rounded(), dy.rounded())
                }
            }
        }
    }
}

struct OrbitCdpBrowserSnapshotResponse: Decodable {
    let hostId: String
    let sessions: [OrbitCdpSessionSummary]
    let chromeBinary: String?

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case sessions
        case chromeBinary = "chrome_binary"
    }
}

struct OrbitCdpActionAudit: Decodable, Identifiable, Equatable {
    let id: String
    let action: String
    let target: String
    let ok: Bool
    let detail: String
    let timestampMs: UInt64

    enum CodingKeys: String, CodingKey {
        case id, action, target, ok, detail
        case timestampMs = "timestamp_ms"
    }
}

struct OrbitCdpSessionSummary: Decodable, Identifiable, Equatable {
    var id: String { sessionId }
    let sessionId: String
    let agentId: String?
    let url: String
    let title: String
    let viewportWidth: UInt32
    let viewportHeight: UInt32
    let headless: Bool
    let elementCount: UInt32
    let consoleErrors: [String]
    let recentActions: [OrbitCdpActionAudit]
    let lastScreenshotBase64: String?
    let updatedAtMs: UInt64

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case agentId = "agent_id"
        case url, title, headless
        case viewportWidth = "viewport_width"
        case viewportHeight = "viewport_height"
        case elementCount = "element_count"
        case consoleErrors = "console_errors"
        case recentActions = "recent_actions"
        case lastScreenshotBase64 = "last_screenshot_base64"
        case updatedAtMs = "updated_at_ms"
    }
}

struct OrbitCdpPickedElementBox: Decodable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct OrbitCdpPickedElementInfo: Decodable, Equatable {
    let selector: String
    let tag: String
    let textPreview: String
    let computedBox: OrbitCdpPickedElementBox?
    let outerHtmlExcerpt: String
    let pageUrl: String

    enum CodingKeys: String, CodingKey {
        case selector, tag
        case textPreview = "text_preview"
        case computedBox = "computed_box"
        case outerHtmlExcerpt = "outer_html_excerpt"
        case pageUrl = "page_url"
    }
}

struct OrbitCdpActionResponse: Decodable {
    let session: OrbitCdpSessionSummary
    let screenshotBase64: String?
    let pickedElement: OrbitCdpPickedElementInfo?

    enum CodingKeys: String, CodingKey {
        case session
        case screenshotBase64 = "screenshot_base64"
        case pickedElement = "picked_element"
    }
}

enum OrbitBrowserMode: String, CaseIterable {
    case preview
    case liveCdp
}

enum OrbitBrowserViewportPreset: String, CaseIterable, Identifiable {
    case fluid
    case desktop1280
    case tablet768
    case mobile390

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fluid: return "Fluid"
        case .desktop1280: return "Desktop 1280"
        case .tablet768: return "Tablet 768"
        case .mobile390: return "Mobile 390"
        }
    }

    var targetWidth: CGFloat? {
        switch self {
        case .fluid: return nil
        case .desktop1280: return 1280
        case .tablet768: return 768
        case .mobile390: return 390
        }
    }

    var symbolName: String {
        switch self {
        case .fluid: return "rectangle.arrowtriangle.2.outward"
        case .desktop1280: return "desktopcomputer"
        case .tablet768: return "ipad"
        case .mobile390: return "iphone"
        }
    }
}

// MARK: - Preview Canvas & Live Local URL / Service Quick Launch

extension OrbitMacBrowserWorkbenchView {
    struct QuickLaunchTarget: Identifiable {
        let id: String
        let title: String
        let url: String
        let isRunning: Bool
        let remoteTunnelPort: UInt16?
    }

    func buildQuickLaunchTargets(
        scope: OrbitInspectorTabScopeContext,
        activeTunnels: [OrbitActivePreviewTunnelEntry]
    ) -> [QuickLaunchTarget] {
        var targets: [QuickLaunchTarget] = []
        var seenUrls = Set<String>()

        for tunnel in activeTunnels where tunnel.hostId == scope.hostId {
            guard seenUrls.insert(tunnel.localUrl).inserted else { continue }
            targets.append(
                QuickLaunchTarget(
                    id: "tunnel::\(tunnel.id)",
                    title: OrbitL10n.fmt("Tunneled :%u", tunnel.port),
                    url: tunnel.localUrl,
                    isRunning: true,
                    remoteTunnelPort: nil
                )
            )
        }

        for rawUrl in detectedLocalUrls(for: scope) {
            guard seenUrls.insert(rawUrl).inserted else { continue }
            let port: UInt16? = !scope.isLocalHost ? extractLoopbackPort(from: rawUrl) : nil
            targets.append(
                QuickLaunchTarget(
                    id: "detected::\(rawUrl)",
                    title: rawUrl.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: ""),
                    url: rawUrl,
                    isRunning: true,
                    remoteTunnelPort: port
                )
            )
        }

        let scripts: [FfiWorkspaceScriptInfo] = {
            if let wsId = scope.workspaceId, !wsId.isEmpty {
                return store.workspaceScripts(hostId: scope.hostId, workspaceId: wsId)
            }
            if scope.matchesActiveStoreHostAndCwd(store) {
                return store.activeWorkspaceScripts
            }
            return []
        }()
        for script in scripts {
            let candidateUrl: String? = {
                if let proxy = script.proxyUrl, !proxy.isEmpty { return proxy }
                if let port = script.port { return "http://localhost:\(port)" }
                return nil
            }()
            guard let url = candidateUrl, seenUrls.insert(url).inserted else { continue }
            let remotePort: UInt16? = (!scope.isLocalHost && script.status == .running) ? script.port : nil
            targets.append(
                QuickLaunchTarget(
                    id: "script::\(script.name)",
                    title: script.name,
                    url: url,
                    isRunning: script.status == .running,
                    remoteTunnelPort: remotePort
                )
            )
        }

        return targets
    }

    @ViewBuilder
    func previewCanvas(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        activeTunnels: [OrbitActivePreviewTunnelEntry],
        isDetached: Bool,
        reattachNonce: UInt64
    ) -> some View {
        if isDetached {
            VStack(spacing: 12) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 22))
                    .foregroundStyle(palette.fgMuted)
                Text(OrbitL10n.tr("Browser is Popped Out"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("Live session state is preserved in the floating window. Close it or click Dock Back to re-attach without reloading."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
                HStack(spacing: 8) {
                    Button(OrbitL10n.tr("Bring to Front")) {
                        OrbitMacBrowserSurfaceRegistry.shared.bringPopoutToFront(surfaceKey: browserSurfaceKey)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Dock Back")) {
                        OrbitMacBrowserSurfaceRegistry.shared.dockBack(surfaceKey: browserSurfaceKey)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)
        } else if let loadedURL {
            GeometryReader { geo in
                let fixedWidth = viewportPreset.targetWidth
                let availableW = max(240, geo.size.width - 24)
                let availableH = max(200, geo.size.height - 34)
                let scale: CGFloat = fixedWidth.map { min(1.0, availableW / $0) } ?? 1.0
                let unscaledH = availableH / max(0.2, scale)

                VStack(spacing: fixedWidth == nil ? 0 : 6) {
                    if fixedWidth != nil {
                        HStack(spacing: 6) {
                            Text("\(viewportPreset.label) · \(Int((scale * 100).rounded()))%")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                            Spacer()
                            Button(OrbitL10n.tr("Fluid")) { viewportPreset = .fluid }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                    }

                    OrbitPersistentBrowserWebView(
                        surfaceKey: browserSurfaceKey,
                        targetURL: loadedURL,
                        isDetached: isDetached,
                        isTabVisible: isVisible,
                        reattachNonce: reattachNonce,
                        navController: navController
                    )
                    .id(browserSurfaceKey)
                    .frame(
                        width: fixedWidth ?? geo.size.width,
                        height: fixedWidth == nil ? geo.size.height : unscaledH
                    )
                    .scaleEffect(fixedWidth == nil ? 1.0 : scale, anchor: .top)
                    .frame(
                        width: fixedWidth.map { $0 * scale } ?? geo.size.width,
                        height: fixedWidth == nil ? geo.size.height : availableH,
                        alignment: .top
                    )
                    .clipShape(RoundedRectangle(cornerRadius: fixedWidth == nil ? 0 : 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: fixedWidth == nil ? 0 : 10, style: .continuous)
                            .strokeBorder(
                                fixedWidth == nil ? Color.clear : palette.borderDefault,
                                lineWidth: fixedWidth == nil ? 0 : 0.75
                            )
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(fixedWidth == nil ? palette.canvas : palette.code)
            }
        } else {
            let quickTargets = buildQuickLaunchTargets(scope: scope, activeTunnels: activeTunnels)

            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 6) {
                        Image(systemName: "globe")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(palette.fgFaint)
                        Text(OrbitL10n.tr("Sandboxed Web Preview"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.tr("Enter a localhost port (:3000, *.localhost) or HTTPS URL above."))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 260)
                    }
                    .padding(.top, 28)

                    if !quickTargets.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(OrbitL10n.tr("Detected & Workspace Services"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, 2)

                            ForEach(quickTargets) { item in
                                OrbitBrowserQuickLaunchRowButton(palette: palette) {
                                    if let remotePort = item.remoteTunnelPort {
                                        openTunnelForPort(remotePort, hostId: scope.hostId)
                                    } else {
                                        urlInput = item.url
                                        navigate(scope: scope)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(item.isRunning ? palette.direct : palette.fgFaint)
                                            .frame(width: 6, height: 6)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                            Text(item.url)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }

                                        Spacer(minLength: 4)

                                        Image(systemName: item.remoteTunnelPort != nil ? "network.badge.shield.half.filled" : "arrow.up.right")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                }
                            }
                        }
                        .frame(maxWidth: 320)
                    } else {
                        HStack(spacing: 6) {
                            ForEach([3000, 5173, 8080], id: \.self) { port in
                                Button(":\(port)") {
                                    urlInput = ":\(port)"
                                    navigate(scope: scope)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .background(palette.canvas)
        }
    }
}

private struct OrbitBrowserQuickLaunchRowButton<Label: View>: View {
    let palette: OrbitPalette
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            label()
                .background(
                    isHovered ? palette.subtleFill : palette.elevated,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isHovered ? palette.borderStrong : palette.hairline, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
