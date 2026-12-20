import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI
import WebKit

// MARK: - SEP-1865 MCP Apps `WKScriptMessageHandler` Sandboxed WebView Bridge

enum OrbitMcpPendingConfirmation: Equatable {
    case openLink(rpcId: String, url: URL)
    case message(rpcId: String, text: String)
    case updateModelContext(rpcId: String, note: String)
    case toolCall(rpcId: String, name: String, argumentsJson: String, preview: String)
}

struct OrbitMcpUnboundToolFallback: Equatable {
    let toolName: String
    let argumentsJson: String
    let errorMessage: String
}

@MainActor
@Observable
final class OrbitMcpAppBridgeState {
    static let clickjackLockDuration: TimeInterval = 0.30

    var pendingConfirmation: OrbitMcpPendingConfirmation? = nil {
        didSet {
            if pendingConfirmation != nil && pendingConfirmation != oldValue {
                confirmReadyAt = Date().addingTimeInterval(Self.clickjackLockDuration)
            } else if pendingConfirmation == nil {
                confirmReadyAt = .distantPast
            }
        }
    }
    var confirmReadyAt: Date = .distantPast
    var unboundToolFallback: OrbitMcpUnboundToolFallback? = nil
    var requestedHeight: CGFloat? = nil
    var isInitialized: Bool = false
    var isExecutingTool: Bool = false
    var lastStatusMessage: String? = nil

    @ObservationIgnored
    var resolveConfirmation: ((Bool, Bool) -> Void)? = nil

    @ObservationIgnored
    var activeBridgeOwner: ObjectIdentifier? = nil
}

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

struct OrbitMcpAppWebView: NSViewRepresentable {
    let htmlContent: String
    let contentKey: String
    let hostId: String
    let artifactId: String
    let artifactVersion: UInt32
    let isDark: Bool
    let enableMcpBridge: Bool
    var allowInlineScripts: Bool = true
    var svgZoom: CGFloat? = nil
    let desktop: OrbitDesktopCore?
    let bridgeState: OrbitMcpAppBridgeState

    private static let handlerName = "orbitMcpBridge"

    func makeCoordinator() -> Coordinator {
        Coordinator(
            hostId: hostId,
            artifactId: artifactId,
            artifactVersion: artifactVersion,
            isDark: isDark,
            enableMcpBridge: enableMcpBridge,
            desktop: enableMcpBridge ? desktop : nil,
            bridgeState: bridgeState
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let controller = WKUserContentController()
        if enableMcpBridge {
            controller.add(WeakScriptMessageHandler(target: context.coordinator), name: Self.handlerName)

            let bridgeScript = WKUserScript(
                source: """
                (function() {
                  if (window.__orbitMcpShimInstalled) return;
                  window.__orbitMcpShimInstalled = true;
                  const origPost = window.postMessage.bind(window);
                  const sendHost = function(msg) {
                    try {
                      if (msg && typeof msg === 'object' && msg.jsonrpc === '2.0' && typeof msg.method === 'string') {
                        window.webkit.messageHandlers.\(Self.handlerName).postMessage(msg);
                        return true;
                      }
                    } catch (_) {}
                    return false;
                  };
                  try {
                    if (window.parent === window) {
                      window.parent.postMessage = function(msg, target) {
                        if (!sendHost(msg)) { origPost(msg, target || '*'); }
                      };
                    }
                  } catch (_) {}
                  window.__orbitDeliverMcpMessage = function(msg) {
                    window.dispatchEvent(new MessageEvent('message', { data: msg, origin: 'null' }));
                  };
                })();
                """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            controller.addUserScript(bridgeScript)
        }
        config.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        context.coordinator.pendingSvgZoom = svgZoom
        if enableMcpBridge {
            bridgeState.activeBridgeOwner = ObjectIdentifier(context.coordinator)
            bridgeState.resolveConfirmation = { [weak coordinator = context.coordinator] approved, sendImmediately in
                coordinator?.resolveActiveConfirmation(approved: approved, sendImmediately: sendImmediately)
            }
        }
        loadIfNeeded(into: webView, coordinator: context.coordinator)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coord = context.coordinator
        coord.hostId = hostId
        coord.artifactId = artifactId
        coord.artifactVersion = artifactVersion
        coord.desktop = enableMcpBridge ? desktop : nil
        let themeChanged = coord.isDark != isDark
        coord.isDark = isDark
        coord.pendingSvgZoom = svgZoom

        if enableMcpBridge {
            bridgeState.activeBridgeOwner = ObjectIdentifier(coord)
            bridgeState.resolveConfirmation = { [weak coord] approved, sendImmediately in
                coord?.resolveActiveConfirmation(approved: approved, sendImmediately: sendImmediately)
            }
        }
        loadIfNeeded(into: webView, coordinator: coord)
        if themeChanged && allowInlineScripts {
            coord.pushHostThemeChanged(isDark: isDark)
        }
        if let svgZoom {
            coord.applySvgZoomIfNeeded(svgZoom, in: webView)
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.navigationEpoch &+= 1
        let isCurrentOwner = coordinator.bridgeState.activeBridgeOwner == ObjectIdentifier(coordinator)
        if isCurrentOwner || coordinator.enableMcpBridge {
            coordinator.clearPendingOnReload()
        }
        if isCurrentOwner {
            coordinator.bridgeState.activeBridgeOwner = nil
            coordinator.bridgeState.resolveConfirmation = nil
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        let controller = webView.configuration.userContentController
        if coordinator.enableMcpBridge {
            controller.removeScriptMessageHandler(forName: Self.handlerName)
        }
        controller.removeAllUserScripts()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func loadIfNeeded(into webView: WKWebView, coordinator: Coordinator) {
        guard coordinator.lastContentKey != contentKey else { return }
        coordinator.lastContentKey = contentKey
        coordinator.navigationEpoch &+= 1
        if enableMcpBridge {
            coordinator.clearPendingOnReload()
        }
        let wrapped = Self.injectByteZeroCsp(
            rawHtml: htmlContent,
            isDark: isDark,
            allowInlineScripts: allowInlineScripts
        )
        webView.loadHTMLString(wrapped, baseURL: nil)
    }

    private static func injectByteZeroCsp(rawHtml: String, isDark: Bool, allowInlineScripts: Bool) -> String {
        let theme = isDark ? "dark" : "light"
        let bg = isDark ? "#0f1115" : "#ffffff"
        let fg = isDark ? "#e4e4e7" : "#18181b"
        let scriptPolicy = allowInlineScripts ? "script-src 'unsafe-inline';" : "script-src 'none';"
        let csp = "default-src 'none'; base-uri 'none'; form-action 'none'; frame-src 'none'; \(scriptPolicy) style-src 'unsafe-inline'; img-src data: blob:; font-src data:;"
        return """
        <!doctype html>
        <html data-theme="\(theme)">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <style id="orbit-sandbox-theme">:root{color-scheme:\(theme);--orbit-theme:\(theme);}html,body{margin:0;padding:0;box-sizing:border-box;background:\(bg);color:\(fg);font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;}</style>
        </head>
        <body>
        \(rawHtml)
        </body>
        </html>
        """
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private static let maxTextBytes = 16 * 1024
        private static let maxArgsBytes = 32 * 1024
        private static let maxReqPerSec = 20
        private static let maxInFlightResourceReads = 4
        private static let maxResourceResponseBytes = 2 * 1024 * 1024

        var hostId: String
        var artifactId: String
        var artifactVersion: UInt32
        var isDark: Bool
        let enableMcpBridge: Bool
        weak var desktop: OrbitDesktopCore?
        let bridgeState: OrbitMcpAppBridgeState
        weak var webView: WKWebView?
        var lastContentKey: String = ""
        var navigationEpoch: UInt64 = 0
        var pendingSvgZoom: CGFloat? = nil
        var lastAppliedSvgZoom: CGFloat? = nil

        private var recentRequestTimestamps: [TimeInterval] = []
        private var pendingRpcIdRaw: Any? = nil
        private var inFlightResourceReads: Int = 0

        init(
            hostId: String,
            artifactId: String,
            artifactVersion: UInt32,
            isDark: Bool,
            enableMcpBridge: Bool,
            desktop: OrbitDesktopCore?,
            bridgeState: OrbitMcpAppBridgeState
        ) {
            self.hostId = hostId
            self.artifactId = artifactId
            self.artifactVersion = artifactVersion
            self.isDark = isDark
            self.enableMcpBridge = enableMcpBridge
            self.desktop = desktop
            self.bridgeState = bridgeState
        }

        func clearPendingOnReload() {
            pendingRpcIdRaw = nil
            lastAppliedSvgZoom = nil
            bridgeState.pendingConfirmation = nil
            bridgeState.unboundToolFallback = nil
            bridgeState.isInitialized = false
            bridgeState.requestedHeight = nil
        }

        func applySvgZoomIfNeeded(_ zoom: CGFloat, in webView: WKWebView, force: Bool = false) {
            let clamped = min(4.0, max(0.25, zoom))
            if !force, let last = lastAppliedSvgZoom, abs(last - clamped) < 0.001 {
                return
            }
            lastAppliedSvgZoom = clamped
            let pct = Int((clamped * 100).rounded())
            let js = "(() => { const el = document.querySelector('.orbit-svg-inner'); if (el) { el.style.zoom = '\(pct)%'; } })();"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let zoom = pendingSvgZoom {
                applySvgZoomIfNeeded(zoom, in: webView, force: true)
            }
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
            let allowed = OrbitSandboxedWebPolicy.isAllowedNavigationURL(target, isInlineHtmlMode: true)
            decisionHandler(allowed ? .allow : .cancel)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard enableMcpBridge else { return }
            guard let dict = message.body as? [String: Any],
                  (dict["jsonrpc"] as? String) == "2.0",
                  let method = dict["method"] as? String else
            {
                return
            }
            let rawId = dict["id"]
            let rpcIdStr = rawId.map { "\($0)" } ?? ""
            let params = dict["params"] as? [String: Any] ?? [:]

            if method == "ui/size-changed" || method == "ui/notifications/size-changed" || method == "ui/size-change" {
                if let rawHeight = (params["height"] as? NSNumber)?.doubleValue, rawHeight.isFinite {
                    bridgeState.requestedHeight = CGFloat(min(1600, max(160, rawHeight.rounded())))
                }
                return
            }

            if !consumeRateLimitToken() {
                sendRpcError(rawId: rawId, code: -32029, message: "Rate limit exceeded")
                return
            }

            switch method {
            case "ui/initialize":
                let theme = isDark ? "dark" : "light"
                sendRpcResult(rawId: rawId, result: [
                    "protocolVersion": "2026-01-26",
                    "hostInfo": ["name": "Orbit", "version": "0.3"],
                    "hostCapabilities": [
                        "openLinks": [:],
                        "message": [:],
                        "updateModelContext": [:],
                        "serverTools": [:],
                        "serverResources": [:],
                    ],
                    "hostContext": [
                        "theme": theme,
                        "displayMode": "inline",
                        "platform": "desktop",
                    ],
                ])

            case "ui/notifications/initialized":
                bridgeState.isInitialized = true
                pushHostThemeChanged(isDark: isDark)

            case "ui/open-link":
                guard let rawUrl = params["url"] as? String,
                      rawUrl.count <= 2048,
                      !rawUrl.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }),
                      let url = URL(string: rawUrl),
                      url.scheme?.lowercased() == "https",
                      let host = url.host, !host.isEmpty,
                      url.user == nil && url.password == nil,
                      OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else
                {
                    sendRpcError(rawId: rawId, code: -32602, message: "Only clean https:// URLs are permitted")
                    return
                }
                guard bridgeState.pendingConfirmation == nil else {
                    sendRpcError(rawId: rawId, code: -32002, message: "Another confirmation prompt is already pending")
                    return
                }
                pendingRpcIdRaw = rawId
                bridgeState.pendingConfirmation = .openLink(rpcId: rpcIdStr, url: url)

            case "ui/message":
                let text = extractMcpText(params["content"]) ?? extractMcpText(params["message"]) ?? ""
                guard !text.isEmpty, text.utf8.count <= Self.maxTextBytes else {
                    sendRpcError(rawId: rawId, code: -32602, message: "ui/message requires non-empty text <= 16 KiB")
                    return
                }
                guard bridgeState.pendingConfirmation == nil else {
                    sendRpcError(rawId: rawId, code: -32002, message: "Another confirmation prompt is already pending")
                    return
                }
                pendingRpcIdRaw = rawId
                bridgeState.pendingConfirmation = .message(rpcId: rpcIdStr, text: text)

            case "ui/update-model-context":
                let note = extractMcpText(params["content"]) ?? extractMcpText(params["context"]) ?? ""
                guard !note.isEmpty, note.utf8.count <= Self.maxTextBytes else {
                    sendRpcError(rawId: rawId, code: -32602, message: "ui/update-model-context requires non-empty text")
                    return
                }
                guard bridgeState.pendingConfirmation == nil else {
                    sendRpcError(rawId: rawId, code: -32002, message: "Another confirmation prompt is already pending")
                    return
                }
                pendingRpcIdRaw = rawId
                bridgeState.pendingConfirmation = .updateModelContext(rpcId: rpcIdStr, note: note)

            case "tools/call":
                guard let name = (params["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else
                {
                    sendRpcError(rawId: rawId, code: -32602, message: "tools/call requires tool name")
                    return
                }
                let argsObj = params["arguments"] ?? [:]
                guard JSONSerialization.isValidJSONObject(argsObj),
                      let argsData = try? JSONSerialization.data(withJSONObject: argsObj, options: [.prettyPrinted, .sortedKeys]),
                      argsData.count <= Self.maxArgsBytes,
                      let argsJson = String(data: argsData, encoding: .utf8) else
                {
                    sendRpcError(rawId: rawId, code: -32602, message: "tools/call arguments exceed 32 KiB or are invalid JSON")
                    return
                }
                guard bridgeState.pendingConfirmation == nil else {
                    sendRpcError(rawId: rawId, code: -32002, message: "Another confirmation prompt is already pending")
                    return
                }
                pendingRpcIdRaw = rawId
                let preview = argsJson.count > 480 ? "\(argsJson.prefix(480))…" : argsJson
                bridgeState.pendingConfirmation = .toolCall(
                    rpcId: rpcIdStr,
                    name: name,
                    argumentsJson: argsJson,
                    preview: preview
                )

            case "resources/read":
                guard let uri = params["uri"] as? String,
                      uri.hasPrefix("ui://"),
                      uri.count <= 2048,
                      !uri.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else
                {
                    sendRpcError(rawId: rawId, code: -32602, message: "resources/read requires a valid ui:// URI")
                    return
                }
                executeReadResource(rawId: rawId, uri: uri)

            default:
                sendRpcError(rawId: rawId, code: -32601, message: "Method not supported: \(method)")
            }
        }

        func resolveActiveConfirmation(approved: Bool, sendImmediately: Bool) {
            guard let pending = bridgeState.pendingConfirmation else { return }
            if approved && Date() < bridgeState.confirmReadyAt {
                return
            }
            let rawId = pendingRpcIdRaw
            pendingRpcIdRaw = nil
            bridgeState.pendingConfirmation = nil

            switch pending {
            case let .openLink(_, url):
                if approved {
                    NSWorkspace.shared.open(url)
                    sendRpcResult(rawId: rawId, result: ["opened": true])
                } else {
                    sendRpcError(rawId: rawId, code: -32001, message: "Link opening denied by user")
                }

            case .message:
                if approved {
                    sendRpcResult(rawId: rawId, result: ["accepted": true])
                } else {
                    sendRpcError(rawId: rawId, code: -32001, message: "Message dismissed by user")
                }

            case .updateModelContext:
                if approved {
                    sendRpcResult(rawId: rawId, result: ["accepted": true])
                } else {
                    sendRpcError(rawId: rawId, code: -32001, message: "Model context update dismissed by user")
                }

            case let .toolCall(_, name, argumentsJson, _):
                guard approved else {
                    sendRpcError(rawId: rawId, code: -32001, message: "Tool call denied by user")
                    return
                }
                executeToolCall(rawId: rawId, toolName: name, argumentsJson: argumentsJson)
            }
        }

        private func executeToolCall(rawId: Any?, toolName: String, argumentsJson: String) {
            guard let desktop, !hostId.isEmpty, !artifactId.isEmpty else {
                sendRpcError(rawId: rawId, code: -32000, message: "Host connection unavailable")
                return
            }
            let epoch = navigationEpoch
            let hid = hostId
            let aid = artifactId
            let ver = artifactVersion
            bridgeState.isExecutingTool = true
            Task { @MainActor [weak self] in
                defer { self?.bridgeState.isExecutingTool = false }
                do {
                    let resultJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.callArtifactMcpToolJson(
                            hostId: hid,
                            artifactId: aid,
                            artifactVersion: ver,
                            toolName: toolName,
                            argumentsJson: argumentsJson
                        )
                    }
                    guard let self, self.navigationEpoch == epoch else { return }
                    if let data = resultJson.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data)
                    {
                        if let dict = obj as? [String: Any],
                           let errMsg = dict["error"] as? String,
                           OrbitMcpUnboundErrorLogic.isUnboundServerError(errMsg)
                        {
                            self.bridgeState.unboundToolFallback = OrbitMcpUnboundToolFallback(
                                toolName: toolName,
                                argumentsJson: argumentsJson,
                                errorMessage: errMsg
                            )
                        }
                        self.sendRpcResult(rawId: rawId, result: obj)
                    } else {
                        self.sendRpcResult(rawId: rawId, result: [
                            "content": [["type": "text", "text": resultJson]],
                            "isError": false,
                        ])
                    }
                } catch {
                    guard let self, self.navigationEpoch == epoch else { return }
                    let message = error.localizedDescription
                    if OrbitMcpUnboundErrorLogic.isUnboundServerError(message) {
                        self.bridgeState.unboundToolFallback = OrbitMcpUnboundToolFallback(
                            toolName: toolName,
                            argumentsJson: argumentsJson,
                            errorMessage: message
                        )
                    }
                    self.sendRpcError(rawId: rawId, code: -32000, message: message)
                }
            }
        }

        private func executeReadResource(rawId: Any?, uri: String) {
            guard enableMcpBridge, let desktop, !hostId.isEmpty, !artifactId.isEmpty else {
                sendRpcError(rawId: rawId, code: -32000, message: "Host connection unavailable")
                return
            }
            guard inFlightResourceReads < Self.maxInFlightResourceReads else {
                sendRpcError(rawId: rawId, code: -32029, message: "Too many concurrent resources/read requests")
                return
            }
            inFlightResourceReads += 1
            let epoch = navigationEpoch
            let hid = hostId
            let aid = artifactId
            let ver = artifactVersion
            Task { @MainActor [weak self] in
                defer {
                    if let self {
                        self.inFlightResourceReads = max(0, self.inFlightResourceReads - 1)
                    }
                }
                do {
                    let resultJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.readMcpResourceJson(
                            hostId: hid,
                            artifactId: aid,
                            artifactVersion: ver,
                            uri: uri
                        )
                    }
                    guard let self, self.navigationEpoch == epoch else { return }
                    guard resultJson.utf8.count <= Self.maxResourceResponseBytes else {
                        self.sendRpcError(rawId: rawId, code: -32004, message: "Resource payload exceeds 2 MiB limit")
                        return
                    }
                    if let data = resultJson.data(using: .utf8),
                       data.count <= Self.maxResourceResponseBytes,
                       let obj = try? JSONSerialization.jsonObject(with: data)
                    {
                        self.sendRpcResult(rawId: rawId, result: obj)
                    } else {
                        self.sendRpcResult(rawId: rawId, result: ["contents": []])
                    }
                } catch {
                    guard let self, self.navigationEpoch == epoch else { return }
                    self.sendRpcError(rawId: rawId, code: -32000, message: error.localizedDescription)
                }
            }
        }

        func pushHostThemeChanged(isDark: Bool) {
            let theme = isDark ? "dark" : "light"
            let bg = isDark ? "#0f1115" : "#ffffff"
            let fg = isDark ? "#e4e4e7" : "#18181b"
            let js = """
            (function() {
              document.documentElement.setAttribute('data-theme', '\(theme)');
              document.documentElement.style.colorScheme = '\(theme)';
              document.body.style.background = '\(bg)';
              document.body.style.color = '\(fg)';
              if (window.__orbitDeliverMcpMessage) {
                window.__orbitDeliverMcpMessage({
                  jsonrpc: '2.0',
                  method: 'ui/notifications/host-context-changed',
                  params: { theme: '\(theme)', displayMode: 'inline', platform: 'desktop' }
                });
              }
            })();
            """
            webView?.evaluateJavaScript(js, completionHandler: nil)
        }

        private func sendRpcResult(rawId: Any?, result: Any) {
            guard let rawId else { return }
            deliverJsonRpc(["jsonrpc": "2.0", "id": rawId, "result": result])
        }

        private func sendRpcError(rawId: Any?, code: Int, message: String) {
            guard let rawId else { return }
            deliverJsonRpc(["jsonrpc": "2.0", "id": rawId, "error": ["code": code, "message": message]])
        }

        private func deliverJsonRpc(_ payload: [String: Any]) {
            guard enableMcpBridge,
                  JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  data.count <= Self.maxResourceResponseBytes + 4096,
                  let json = String(data: data, encoding: .utf8) else
            {
                return
            }
            webView?.evaluateJavaScript("window.__orbitDeliverMcpMessage && window.__orbitDeliverMcpMessage(\(json));", completionHandler: nil)
        }

        private func consumeRateLimitToken() -> Bool {
            let now = ProcessInfo.processInfo.systemUptime
            recentRequestTimestamps.removeAll { now - $0 >= 1.0 }
            guard recentRequestTimestamps.count < Self.maxReqPerSec else { return false }
            recentRequestTimestamps.append(now)
            return true
        }

        private func extractMcpText(_ raw: Any?) -> String? {
            if let s = raw as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            if let arr = raw as? [Any] {
                let parts = arr.compactMap { item -> String? in
                    if let s = item as? String {
                        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        return t.isEmpty ? nil : t
                    }
                    if let d = item as? [String: Any], let t = d["text"] as? String {
                        let cleaned = t.trimmingCharacters(in: .whitespacesAndNewlines)
                        return cleaned.isEmpty ? nil : cleaned
                    }
                    return nil
                }
                return parts.isEmpty ? nil : parts.joined(separator: "\n")
            }
            if let d = raw as? [String: Any], let t = d["text"] as? String {
                let cleaned = t.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            }
            return nil
        }
    }
}
