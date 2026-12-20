import AppKit
import Foundation
import Observation
import SwiftUI
import WebKit

// MARK: - 7. Detached Browser Popout Window Controller (Sandboxed WKWebView + Dock Back)

@MainActor
public final class OrbitBrowserPopoutWindowController: NSObject {
    public static let shared = OrbitBrowserPopoutWindowController()

    /// Optional hook invoked when the user clicks "Dock Back" in a detached browser popout window.
    public var onDockBack: ((_ urlString: String, _ title: String, _ hostId: String?) -> Void)?

    private var popoutWindows: [UUID: OrbitBrowserPopoutWindowInstance] = [:]
    private var cascadeOffsetIndex: Int = 0

    public override init() {
        super.init()
    }

    public func openPopout(
        urlString: String,
        title: String,
        hostId: String?,
        preferences: OrbitMacWindowPreferences? = nil
    ) {
        guard let validatedURL = Self.validatedHTTPURL(urlString) else {
            NSSound.beep()
            return
        }

        let resolvedPreferences = preferences
            ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.preferences
            ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore.windowPreferences

        let popoutId = UUID()
        let instance = OrbitBrowserPopoutWindowInstance(
            id: popoutId,
            initialURL: validatedURL,
            initialTitle: title.isEmpty ? (validatedURL.host ?? "Browser") : title,
            hostId: hostId,
            preferences: resolvedPreferences,
            cascadeStep: cascadeOffsetIndex,
            onDockBack: { [weak self] currentURL, currentTitle, hostId in
                self?.popoutWindows.removeValue(forKey: popoutId)
                self?.onDockBack?(currentURL, currentTitle, hostId)
            },
            onClose: { [weak self] in
                self?.popoutWindows.removeValue(forKey: popoutId)
            }
        )
        cascadeOffsetIndex = (cascadeOffsetIndex + 1) % 8
        popoutWindows[popoutId] = instance
        instance.present()
    }

    static func validatedHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: String = {
            if trimmed.contains("://") || hasExplicitNonPortScheme(trimmed) {
                return trimmed
            }
            let defaultScheme = isLoopbackOrLocalHostname(trimmed) ? "http" : "https"
            return "\(defaultScheme)://\(trimmed)"
        }()
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty,
              OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else {
            return nil
        }
        return url
    }

    private static func hasExplicitNonPortScheme(_ raw: String) -> Bool {
        guard !raw.hasPrefix("["),
              let colonIdx = raw.firstIndex(of: ":") else {
            return false
        }
        let prefix = raw[..<colonIdx]
        guard let first = prefix.first, first.isASCII && first.isLetter,
              prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".") }) else {
            return false
        }
        let afterColon = raw[raw.index(after: colonIdx)...]
        let portToken = afterColon.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        if !portToken.isEmpty && portToken.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return false
        }
        return true
    }

    private static func isLoopbackOrLocalHostname(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        let host: String
        if lower.hasPrefix("["), let closeBracket = lower.firstIndex(of: "]") {
            host = String(lower[lower.index(after: lower.startIndex)..<closeBracket])
        } else {
            let authority = lower.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            if let colonIdx = authority.firstIndex(of: ":") {
                host = String(authority[..<colonIdx])
            } else {
                host = String(authority)
            }
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host.hasSuffix(".local")
    }
}

@MainActor
@Observable
private final class OrbitBrowserPopoutModel {
    var addressText: String
    var pageTitle: String
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var loadError: String?

    @ObservationIgnored
    weak var webView: WKWebView?

    init(initialURL: URL, initialTitle: String) {
        self.addressText = initialURL.absoluteString
        self.pageTitle = initialTitle
    }

    func navigate(to raw: String) {
        guard let url = OrbitBrowserPopoutWindowController.validatedHTTPURL(raw) else {
            loadError = OrbitL10n.tr("Only http:// and https:// URLs are allowed")
            return
        }
        loadError = nil
        addressText = url.absoluteString
        webView?.load(URLRequest(url: url))
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func reloadOrStop() {
        if isLoading {
            webView?.stopLoading()
        } else {
            webView?.reload()
        }
    }
}

@MainActor
private final class OrbitBrowserPopoutWindowInstance: NSObject, NSWindowDelegate {
    let id: UUID
    let hostId: String?
    private let model: OrbitBrowserPopoutModel
    private let window: NSWindow
    private let onDockBack: (_ urlString: String, _ title: String, _ hostId: String?) -> Void
    private let onClose: () -> Void
    private var didFinish = false

    init(
        id: UUID,
        initialURL: URL,
        initialTitle: String,
        hostId: String?,
        preferences: OrbitMacWindowPreferences?,
        cascadeStep: Int,
        onDockBack: @escaping (_ urlString: String, _ title: String, _ hostId: String?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.id = id
        self.hostId = hostId
        self.model = OrbitBrowserPopoutModel(initialURL: initialURL, initialTitle: initialTitle)
        self.onDockBack = onDockBack
        self.onClose = onClose

        let rect = NSRect(x: 0, y: 0, width: 1120, height: 760)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = initialTitle
        win.minSize = NSSize(width: 540, height: 400)
        win.isReleasedWhenClosed = false
        self.window = win

        super.init()
        win.delegate = self

        let hosting = NSHostingController(
            rootView: OrbitBrowserPopoutContentView(
                model: model,
                preferences: preferences,
                initialURL: initialURL,
                onTitleChanged: { [weak win] nextTitle in
                    win?.title = nextTitle
                },
                onDockBack: { [weak self] in
                    self?.performDockBack()
                }
            )
        )
        win.contentViewController = hosting

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let offset = CGFloat(cascadeStep) * 28
            let x = min(max(visible.midX - rect.width * 0.5 + offset, visible.minX + 20), visible.maxX - rect.width - 20)
            let y = min(max(visible.midY - rect.height * 0.5 - offset, visible.minY + 20), visible.maxY - rect.height - 20)
            win.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            win.center()
        }
    }

    func present() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func performDockBack() {
        guard !didFinish else { return }
        didFinish = true
        let currentURL = model.webView?.url?.absoluteString ?? model.addressText
        let currentTitle = model.pageTitle
        window.delegate = nil
        window.contentViewController = nil
        window.close()
        onDockBack(currentURL, currentTitle, hostId)
    }

    func windowWillClose(_ notification: Notification) {
        guard !didFinish else { return }
        didFinish = true
        window.delegate = nil
        window.contentViewController = nil
        onClose()
    }
}

private struct OrbitBrowserPopoutContentView: View {
    @Bindable var model: OrbitBrowserPopoutModel
    var preferences: OrbitMacWindowPreferences?
    let initialURL: URL
    let onTitleChanged: (String) -> Void
    let onDockBack: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette: OrbitPalette = preferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: model.goBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(model.canGoBack ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor(model.canGoBack)
                .disabled(!model.canGoBack)

                Button(action: model.goForward) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(model.canGoForward ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor(model.canGoForward)
                .disabled(!model.canGoForward)

                Button(action: model.reloadOrStop) {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()

                HStack(spacing: 6) {
                    if model.isLoading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "globe")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    TextField("https://…", text: $model.addressText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .onSubmit {
                            model.navigate(to: model.addressText)
                        }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))

                Button {
                    if let url = OrbitBrowserPopoutWindowController.validatedHTTPURL(model.addressText) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Image(systemName: "safari")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .help(OrbitL10n.tr("Open in Default Browser"))

                OrbitMacPillButton(
                    title: OrbitL10n.tr("Dock Back"),
                    systemImage: "rectangle.inset.bottomright.filled",
                    action: onDockBack
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.canvas)

            OrbitMacHairline()

            if let loadError = model.loadError {
                OrbitMacContextBanner(
                    icon: "exclamationmark.triangle.fill",
                    tint: palette.danger,
                    title: loadError,
                    onDismiss: { model.loadError = nil }
                )
            }

            OrbitSandboxedPopoutWebView(
                model: model,
                initialURL: initialURL,
                onTitleChanged: onTitleChanged
            )
        }
        .environment(\.orbitPalette, palette)
    }
}

private struct OrbitSandboxedPopoutWebView: NSViewRepresentable {
    let model: OrbitBrowserPopoutModel
    let initialURL: URL
    let onTitleChanged: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onTitleChanged: onTitleChanged)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        model.webView = webView
        webView.load(URLRequest(url: initialURL))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onTitleChanged = onTitleChanged
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let model: OrbitBrowserPopoutModel
        var onTitleChanged: (String) -> Void

        init(model: OrbitBrowserPopoutModel, onTitleChanged: @escaping (String) -> Void) {
            self.model = model
            self.onTitleChanged = onTitleChanged
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url,
                  OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            model.isLoading = true
            model.loadError = nil
            syncNavState(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            model.isLoading = false
            syncNavState(webView)
            if let title = webView.title, !title.isEmpty {
                model.pageTitle = title
                onTitleChanged(title)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            model.isLoading = false
            if (error as NSError).code != NSURLErrorCancelled {
                model.loadError = error.localizedDescription
            }
            syncNavState(webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            model.isLoading = false
            if (error as NSError).code != NSURLErrorCancelled {
                model.loadError = error.localizedDescription
            }
            syncNavState(webView)
        }

        private func syncNavState(_ webView: WKWebView) {
            model.canGoBack = webView.canGoBack
            model.canGoForward = webView.canGoForward
            if let current = webView.url?.absoluteString, !current.isEmpty {
                model.addressText = current
            }
        }
    }
}
