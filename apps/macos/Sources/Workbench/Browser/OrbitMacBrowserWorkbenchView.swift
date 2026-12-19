import AppKit
import Foundation
import ImageIO
import OrbitAppleLogic
import SwiftUI
import WebKit

// MARK: - Persistent Ephemeral Browser Surface Cache + Draft Migration + True Popout Reparenting

@MainActor
@Observable
public final class OrbitMacBrowserSurfaceRegistry {
    public struct PersistedBrowserState: Equatable, Sendable {
        public var urlInput: String
        public var loadedURLString: String?
        public var viewportPresetRaw: String
        public var modeRaw: String

        public init(
            urlInput: String,
            loadedURLString: String?,
            viewportPresetRaw: String,
            modeRaw: String
        ) {
            self.urlInput = urlInput
            self.loadedURLString = loadedURLString
            self.viewportPresetRaw = viewportPresetRaw
            self.modeRaw = modeRaw
        }
    }

    public static let shared = OrbitMacBrowserSurfaceRegistry()
    private static let maxCachedWebViews = 6

    public private(set) var detachedSurfaceKeys: Set<String> = []
    public private(set) var reattachNonceBySurfaceKey: [String: UInt64] = [:]

    @ObservationIgnored private var webViews: [String: WKWebView] = [:]
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var stateBySurfaceKey: [String: PersistedBrowserState] = [:]
    @ObservationIgnored private var detachedPopouts: [String: OrbitReparentedBrowserPopoutWindowController] = [:]
    @ObservationIgnored private var cascadeOffsetIndex: Int = 0

    private init() {}

    /// Seamlessly migrates a Draft-mode `WKWebView` & persisted state (`<host>::__draft__::browser::<tabId>`)
    /// when a Draft conversation is promoted to a live agent session (`<host>::<agentId>::browser::<tabId>`).
    private func migrateDraftSurfaceIfNeeded(to targetKey: String) {
        guard webViews[targetKey] == nil && stateBySurfaceKey[targetKey] == nil else { return }
        guard let browserRange = targetKey.range(of: "::browser::") else { return }
        let scopePrefix = String(targetKey[..<browserRange.lowerBound])
        let tabId = String(targetKey[browserRange.upperBound...])
        guard !tabId.isEmpty, let hostSep = scopePrefix.range(of: "::") else { return }
        let hostId = String(scopePrefix[..<hostSep.lowerBound])
        let agentPart = String(scopePrefix[hostSep.upperBound...])
        guard !hostId.isEmpty, !agentPart.isEmpty, agentPart != "__draft__" else { return }

        let candidateKeys = [
            "\(hostId)::__draft__::browser::\(tabId)",
            "\(hostId)::browser::\(tabId)",
        ]
        for candidate in candidateKeys {
            guard detachedPopouts[candidate] == nil else { continue }
            let hasWebView = webViews[candidate] != nil
            let hasState = stateBySurfaceKey[candidate] != nil
            guard hasWebView || hasState else { continue }

            if let migratedWebView = webViews.removeValue(forKey: candidate) {
                webViews[targetKey] = migratedWebView
            }
            if let migratedState = stateBySurfaceKey.removeValue(forKey: candidate) {
                stateBySurfaceKey[targetKey] = migratedState
            }
            if let nonce = reattachNonceBySurfaceKey.removeValue(forKey: candidate) {
                reattachNonceBySurfaceKey[targetKey] = nonce
            }
            if let idx = order.firstIndex(of: candidate) {
                order[idx] = targetKey
            }
            return
        }
    }

    public func webView(for key: String) -> WKWebView {
        migrateDraftSurfaceIfNeeded(to: key)
        if let existing = webViews[key] {
            touch(key)
            return existing
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let created = WKWebView(frame: .zero, configuration: config)
        created.allowsBackForwardNavigationGestures = true
        webViews[key] = created
        touch(key)
        evictOldestIfNeeded(protecting: key)
        return created
    }

    public func existingWebView(for key: String) -> WKWebView? {
        migrateDraftSurfaceIfNeeded(to: key)
        return webViews[key]
    }

    public func state(for surfaceKey: String) -> PersistedBrowserState? {
        migrateDraftSurfaceIfNeeded(to: surfaceKey)
        return stateBySurfaceKey[surfaceKey]
    }

    public func saveState(_ state: PersistedBrowserState, for surfaceKey: String) {
        stateBySurfaceKey[surfaceKey] = state
    }

    public func isDetached(surfaceKey: String) -> Bool {
        detachedSurfaceKeys.contains(surfaceKey)
    }

    public func reattachNonce(for surfaceKey: String) -> UInt64 {
        reattachNonceBySurfaceKey[surfaceKey] ?? 0
    }

    public func bringPopoutToFront(surfaceKey: String) {
        guard let popout = detachedPopouts[surfaceKey] else { return }
        popout.present()
    }

    /// Reparents the live `WKWebView` directly into a floating popout window with ZERO page reload
    /// and ZERO login/scroll state loss, re-attaching seamlessly when the window closes or docks back.
    public func detachToPopoutWindow(
        surfaceKey: String,
        initialURL: URL?,
        title: String,
        hostId: String?,
        onDockBack: ((_ urlString: String, _ title: String, _ hostId: String?) -> Void)?
    ) {
        if let existing = detachedPopouts[surfaceKey] {
            existing.present()
            return
        }
        let liveWebView = webView(for: surfaceKey)
        if liveWebView.url == nil,
           let initialURL,
           OrbitSandboxedWebPolicy.isAllowedNavigationURL(initialURL, isInlineHtmlMode: false) {
            liveWebView.load(URLRequest(url: initialURL))
        }
        let resolvedURL = liveWebView.url ?? initialURL
        let resolvedTitle = !title.isEmpty
            ? title
            : ((liveWebView.title?.isEmpty == false ? liveWebView.title : nil) ?? resolvedURL?.host ?? "Browser")

        let controller = OrbitReparentedBrowserPopoutWindowController(
            surfaceKey: surfaceKey,
            webView: liveWebView,
            initialURL: resolvedURL,
            initialTitle: resolvedTitle,
            hostId: hostId,
            cascadeStep: cascadeOffsetIndex,
            onURLChanged: { [weak self] nextURL in
                guard let self, !nextURL.isEmpty else { return }
                var saved = self.stateBySurfaceKey[surfaceKey] ?? PersistedBrowserState(
                    urlInput: nextURL,
                    loadedURLString: nextURL,
                    viewportPresetRaw: OrbitBrowserViewportPreset.fluid.rawValue,
                    modeRaw: OrbitBrowserMode.preview.rawValue
                )
                saved.urlInput = nextURL
                saved.loadedURLString = nextURL
                self.stateBySurfaceKey[surfaceKey] = saved
            },
            onReattach: { [weak self] finalURL, finalTitle, shouldNotifyDockBack in
                guard let self else { return }
                self.detachedPopouts.removeValue(forKey: surfaceKey)
                self.detachedSurfaceKeys.remove(surfaceKey)
                if !finalURL.isEmpty {
                    var saved = self.stateBySurfaceKey[surfaceKey] ?? PersistedBrowserState(
                        urlInput: finalURL,
                        loadedURLString: finalURL,
                        viewportPresetRaw: OrbitBrowserViewportPreset.fluid.rawValue,
                        modeRaw: OrbitBrowserMode.preview.rawValue
                    )
                    saved.urlInput = finalURL
                    saved.loadedURLString = finalURL
                    self.stateBySurfaceKey[surfaceKey] = saved
                }
                self.reattachNonceBySurfaceKey[surfaceKey, default: 0] &+= 1
                if shouldNotifyDockBack {
                    onDockBack?(finalURL, finalTitle, hostId)
                }
            }
        )
        cascadeOffsetIndex = (cascadeOffsetIndex + 1) % 8
        detachedPopouts[surfaceKey] = controller
        detachedSurfaceKeys.insert(surfaceKey)
        controller.present()
    }

    public func dockBack(surfaceKey: String) {
        guard let popout = detachedPopouts[surfaceKey] else { return }
        popout.performDockBack(notifyHostDockBack: false)
    }

    public func evict(surfaceKey: String) {
        detachedPopouts.removeValue(forKey: surfaceKey)?.closeWithoutReattach()
        detachedSurfaceKeys.remove(surfaceKey)
        reattachNonceBySurfaceKey.removeValue(forKey: surfaceKey)
        stateBySurfaceKey.removeValue(forKey: surfaceKey)
        if let idx = order.firstIndex(of: surfaceKey) {
            order.remove(at: idx)
        }
        if let evicted = webViews.removeValue(forKey: surfaceKey) {
            teardown(evicted)
        }
    }

    /// Evicts a closed Browser tab's `WKWebView` and persisted state deterministically across
    /// live session keys, Draft-mode keys (`<host>::__draft__`), and host-only fallback keys.
    public func evictTab(tabId: String, scopeKey: String? = nil) {
        let cleanTabId = tabId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTabId.isEmpty else { return }

        var keysToEvict = Set<String>()
        if let rawScope = scopeKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawScope.isEmpty {
            keysToEvict.insert("\(rawScope)::browser::\(cleanTabId)")
            let hostPart: String = {
                if let sep = rawScope.range(of: "::") {
                    return String(rawScope[..<sep.lowerBound])
                }
                return rawScope
            }()
            if !hostPart.isEmpty {
                keysToEvict.insert("\(hostPart)::__draft__::browser::\(cleanTabId)")
                keysToEvict.insert("\(hostPart)::browser::\(cleanTabId)")
            }
        }

        if cleanTabId != "browser" || scopeKey == nil {
            let suffix = "::browser::\(cleanTabId)"
            for key in webViews.keys where key.hasSuffix(suffix) {
                keysToEvict.insert(key)
            }
            for key in stateBySurfaceKey.keys where key.hasSuffix(suffix) {
                keysToEvict.insert(key)
            }
            for key in detachedPopouts.keys where key.hasSuffix(suffix) {
                keysToEvict.insert(key)
            }
        }

        for key in keysToEvict {
            evict(surfaceKey: key)
        }
    }

    public func evictScope(prefix: String) {
        guard !prefix.isEmpty else { return }
        let matchingKeys = Set(webViews.keys.filter { $0.hasPrefix(prefix) })
            .union(stateBySurfaceKey.keys.filter { $0.hasPrefix(prefix) })
            .union(detachedPopouts.keys.filter { $0.hasPrefix(prefix) })
        for key in matchingKeys {
            evict(surfaceKey: key)
        }
    }

    public func closeAll() {
        for (_, popout) in detachedPopouts {
            popout.closeWithoutReattach()
        }
        detachedPopouts.removeAll()
        detachedSurfaceKeys.removeAll()
        reattachNonceBySurfaceKey.removeAll()
        stateBySurfaceKey.removeAll()
        let all = Array(webViews.values)
        webViews.removeAll()
        order.removeAll()
        for webView in all {
            teardown(webView)
        }
    }

    private func evictOldestIfNeeded(protecting protectedKey: String) {
        var idx = 0
        while order.count > Self.maxCachedWebViews && idx < order.count {
            let candidate = order[idx]
            if candidate == protectedKey || detachedPopouts[candidate] != nil {
                idx += 1
                continue
            }
            order.remove(at: idx)
            if let evicted = webViews.removeValue(forKey: candidate) {
                teardown(evicted)
            }
        }
    }

    private func teardown(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func touch(_ key: String) {
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
    }
}

public extension OrbitBrowserPopoutWindowController {
    /// Reparents the live `WKWebView` from `OrbitMacBrowserSurfaceRegistry` directly into a floating
    /// browser window (ZERO page reload, ZERO login/scroll loss) and re-attaches seamlessly on close.
    func openReparentedPopout(
        surfaceKey: String,
        urlString: String,
        title: String,
        hostId: String?
    ) {
        let validated = OrbitMacBrowserWorkbenchView.normalizeSmartURL(urlString)
            .flatMap { OrbitSandboxedWebPolicy.isAllowedNavigationURL($0, isInlineHtmlMode: false) ? $0 : nil }
        guard validated != nil || OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: surfaceKey)?.url != nil else {
            NSSound.beep()
            return
        }
        OrbitMacBrowserSurfaceRegistry.shared.detachToPopoutWindow(
            surfaceKey: surfaceKey,
            initialURL: validated,
            title: title,
            hostId: hostId,
            onDockBack: { [weak self] finalURL, finalTitle, hostId in
                self?.onDockBack?(finalURL, finalTitle, hostId)
            }
        )
    }
}

// MARK: - Reparented Floating Popout Window Controller

@MainActor
@Observable
private final class OrbitReparentedPopoutModel {
    var addressText: String
    var pageTitle: String
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var loadError: String? = nil

    @ObservationIgnored weak var webView: WKWebView?

    init(initialURL: URL?, initialTitle: String) {
        self.addressText = initialURL?.absoluteString ?? ""
        self.pageTitle = initialTitle
    }

    func navigate(to raw: String) {
        guard let url = OrbitMacBrowserWorkbenchView.normalizeSmartURL(raw),
              OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else {
            loadError = OrbitL10n.tr("Blocked URL — only HTTPS and loopback HTTP are allowed")
            return
        }
        loadError = nil
        addressText = url.absoluteString
        webView?.load(URLRequest(url: url))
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
private final class OrbitReparentedBrowserPopoutWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate {
    private let surfaceKey: String
    private weak var webView: WKWebView?
    private let hostId: String?
    private let model: OrbitReparentedPopoutModel
    private let webContainer = NSView()
    private let onURLChanged: (String) -> Void
    private let onReattach: (_ finalURL: String, _ finalTitle: String, _ notifyDockBack: Bool) -> Void
    private var didFinish = false

    init(
        surfaceKey: String,
        webView: WKWebView,
        initialURL: URL?,
        initialTitle: String,
        hostId: String?,
        cascadeStep: Int,
        onURLChanged: @escaping (String) -> Void,
        onReattach: @escaping (_ finalURL: String, _ finalTitle: String, _ notifyDockBack: Bool) -> Void
    ) {
        self.surfaceKey = surfaceKey
        self.webView = webView
        self.hostId = hostId
        self.model = OrbitReparentedPopoutModel(initialURL: initialURL, initialTitle: initialTitle)
        self.onURLChanged = onURLChanged
        self.onReattach = onReattach

        let rect = NSRect(x: 0, y: 0, width: 1120, height: 760)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = initialTitle
        win.minSize = NSSize(width: 500, height: 380)
        win.isReleasedWhenClosed = false

        super.init(window: win)
        win.delegate = self

        let root = NSView(frame: rect)
        root.translatesAutoresizingMaskIntoConstraints = true
        root.autoresizingMask = [.width, .height]

        let toolbarHosting = NSHostingView(
            rootView: OrbitReparentedBrowserPopoutToolbarView(
                model: model,
                onDockBack: { [weak self] in
                    self?.performDockBack(notifyHostDockBack: true)
                }
            )
        )
        toolbarHosting.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        webContainer.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(toolbarHosting)
        root.addSubview(divider)
        root.addSubview(webContainer)

        NSLayoutConstraint.activate([
            toolbarHosting.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbarHosting.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            toolbarHosting.topAnchor.constraint(equalTo: root.topAnchor),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.topAnchor.constraint(equalTo: toolbarHosting.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            webContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            webContainer.topAnchor.constraint(equalTo: divider.bottomAnchor),
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        win.contentView = root
        mountLiveWebView(webView)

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

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func mountLiveWebView(_ liveWebView: WKWebView) {
        liveWebView.removeFromSuperview()
        liveWebView.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(liveWebView)
        NSLayoutConstraint.activate([
            liveWebView.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            liveWebView.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            liveWebView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            liveWebView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
        ])
        liveWebView.navigationDelegate = self
        model.webView = liveWebView
        syncState(from: liveWebView)
    }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func performDockBack(notifyHostDockBack: Bool) {
        guard !didFinish else { return }
        didFinish = true
        let finalURL = webView?.url?.absoluteString ?? model.addressText
        let finalTitle = model.pageTitle
        detachWebViewCleanly()
        window?.delegate = nil
        window?.close()
        onReattach(finalURL, finalTitle, notifyHostDockBack)
    }

    func closeWithoutReattach() {
        guard !didFinish else { return }
        didFinish = true
        detachWebViewCleanly()
        window?.delegate = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didFinish else { return }
        didFinish = true
        let finalURL = webView?.url?.absoluteString ?? model.addressText
        let finalTitle = model.pageTitle
        detachWebViewCleanly()
        window?.delegate = nil
        onReattach(finalURL, finalTitle, false)
    }

    private func detachWebViewCleanly() {
        if let webView {
            if webView.navigationDelegate === self {
                webView.navigationDelegate = nil
            }
            if webView.superview === webContainer {
                webView.removeFromSuperview()
            }
        }
        model.webView = nil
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
        syncState(from: webView)
        model.isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncState(from: webView)
        model.isLoading = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        syncState(from: webView)
        model.isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        syncState(from: webView)
        model.isLoading = false
    }

    private func syncState(from webView: WKWebView) {
        model.canGoBack = webView.canGoBack
        model.canGoForward = webView.canGoForward
        model.isLoading = webView.isLoading
        if let url = webView.url?.absoluteString, !url.isEmpty {
            model.addressText = url
            onURLChanged(url)
        }
        if let title = webView.title, !title.isEmpty {
            model.pageTitle = title
            window?.title = title
        }
    }
}

private struct OrbitReparentedBrowserPopoutToolbarView: View {
    @Bindable var model: OrbitReparentedPopoutModel
    let onDockBack: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette: OrbitPalette = colorScheme == .dark ? .raycastObsidian : .light

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: model.goBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(model.canGoBack ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!model.canGoBack)

                Button(action: model.goForward) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(model.canGoForward ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!model.canGoForward)

                Button(action: model.reloadOrStop) {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)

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
                        .font(.system(size: 12.5, design: .monospaced))
                        .onSubmit { model.navigate(to: model.addressText) }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))

                Button {
                    if let url = OrbitMacBrowserWorkbenchView.normalizeSmartURL(model.addressText),
                       OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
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

            if let loadError = model.loadError {
                OrbitMacHairline()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Text(loadError)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Spacer()
                    Button {
                        model.loadError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(palette.danger.opacity(0.09))
            }
        }
        .environment(\.orbitPalette, palette)
    }
}

// MARK: - Docked Persistent WebView Host (Detaches on Inactive Tab to Pause Hidden Layout Work)

@MainActor
@Observable
private final class OrbitBrowserNavController {
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var currentURLString: String = ""
    var pageTitle: String = ""
    @ObservationIgnored
    weak var webView: WKWebView?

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
private final class OrbitBrowserHostContainerView: NSView {
    private weak var mountedWebView: WKWebView?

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

private struct OrbitPersistentBrowserWebView: NSViewRepresentable {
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
        // Detach from view hierarchy when switching away from the Browser tab so hidden WebKit
        // layouts / ResizeObservers pause completely while `OrbitMacBrowserSurfaceRegistry` keeps DOM warm.
        if !OrbitMacBrowserSurfaceRegistry.shared.isDetached(surfaceKey: coordinator.surfaceKey) {
            container.unmountIfPresent()
        }
    }

    private func sync(container: OrbitBrowserHostContainerView, coordinator: Coordinator) {
        guard !isDetached else {
            container.unmountIfPresent()
            return
        }
        guard isTabVisible else {
            container.unmountIfPresent()
            return
        }

        let webView = OrbitMacBrowserSurfaceRegistry.shared.webView(for: surfaceKey)
        let didJustReattach = coordinator.lastReattachNonce != reattachNonce
        coordinator.lastReattachNonce = reattachNonce

        container.mountIfNeeded(webView)
        webView.navigationDelegate = coordinator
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
    final class Coordinator: NSObject, WKNavigationDelegate {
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

private struct OrbitCdpInteractiveCanvasOverlay: NSViewRepresentable {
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

private struct OrbitCdpBrowserSnapshotResponse: Decodable {
    let hostId: String
    let sessions: [OrbitCdpSessionSummary]
    let chromeBinary: String?

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case sessions
        case chromeBinary = "chrome_binary"
    }
}

private struct OrbitCdpActionAudit: Decodable, Identifiable, Equatable {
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

private struct OrbitCdpSessionSummary: Decodable, Identifiable, Equatable {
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

private struct OrbitCdpPickedElementBox: Decodable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

private struct OrbitCdpPickedElementInfo: Decodable, Equatable {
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

private struct OrbitCdpActionResponse: Decodable {
    let session: OrbitCdpSessionSummary
    let screenshotBase64: String?
    let pickedElement: OrbitCdpPickedElementInfo?

    enum CodingKeys: String, CodingKey {
        case session
        case screenshotBase64 = "screenshot_base64"
        case pickedElement = "picked_element"
    }
}

private enum OrbitBrowserMode: String, CaseIterable {
    case preview
    case liveCdp
}

private enum OrbitBrowserViewportPreset: String, CaseIterable, Identifiable {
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

// MARK: - Scoped Browser Workbench View (Quiet 36pt Bar + Live Local URL Quick Launch + Live CDP)

public struct OrbitMacBrowserWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public var initialUrl: String?
    public var tabId: String
    public var isVisible: Bool
    var tab: OrbitSidePanelTab?
    var paneSlot: Int

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        initialUrl: String? = nil,
        tabId: String = "browser",
        isVisible: Bool = true,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.initialUrl = initialUrl
        self.tabId = tabId
        self.isVisible = isVisible
        self.tab = tab
        self.paneSlot = paneSlot
    }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        initialUrl: String? = nil,
        tabId: String = "browser",
        isVisible: Bool = true
    ) {
        self.init(
            store: store,
            preferences: preferences,
            initialUrl: initialUrl,
            tabId: tabId,
            isVisible: isVisible,
            tab: nil,
            paneSlot: 0
        )
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var mode: OrbitBrowserMode = .preview
    @State private var urlInput: String = ""
    @State private var loadedURL: URL?
    @State private var viewportPreset: OrbitBrowserViewportPreset = .fluid
    @State private var navController = OrbitBrowserNavController()
    @State private var isOpeningTunnel: Bool = false
    @State private var isTunnelsPopoverOpen: Bool = false
    @State private var didRestoreSurfaceKey: String = ""
    @FocusState private var isAddressBarFocused: Bool

    // Live CDP mode state
    @State private var cdpSessions: [OrbitCdpSessionSummary] = []
    @State private var activeCdpSessionId: String? = nil
    @State private var cdpChromeBinary: String? = nil
    @State private var cdpBusy: Bool = false
    @State private var pickElementMode: Bool = false
    @State private var consoleDrawerOpen: Bool = false
    @State private var auditDrawerOpen: Bool = false
    @State private var cdpTypeInput: String = ""
    @State private var cdpTypeSubmitOnEnter: Bool = true
    @State private var cdpAutoRefreshEnabled: Bool = false
    @State private var pickedHighlight: (box: OrbitCdpPickedElementBox, vw: Double, vh: Double)? = nil
    @State private var highlightClearTask: Task<Void, Never>? = nil
    @State private var cachedCdpScreenshotImage: NSImage? = nil
    @State private var cachedCdpScreenshotSource: String? = nil
    @State private var cdpScreenshotDecodeTask: Task<Void, Never>? = nil

    private var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var resolvedTabId: String {
        if let tid = tab?.id, !tid.isEmpty {
            return tid
        }
        return tabId
    }

    private var requestedInitialUrl: String? {
        if let target = tab?.targetId?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            return target
        }
        if let initial = initialUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !initial.isEmpty {
            return initial
        }
        return nil
    }

    private var browserSurfaceKey: String {
        let sc = scope
        return "\(sc.inspectorScopeKey)::browser::\(resolvedTabId)"
    }

    private var isSlotKeyboardOwner: Bool {
        guard isVisible else { return false }
        if store.workbench.isInspectorFocused {
            return store.workbench.focusedInspectorSlot == paneSlot
        }
        return paneSlot == 0
    }

    private var activeCdpSession: OrbitCdpSessionSummary? {
        if let activeCdpSessionId, let matched = cdpSessions.first(where: { $0.sessionId == activeCdpSessionId }) {
            return matched
        }
        return cdpSessions.first
    }

    private func detectedLocalUrls(for sc: OrbitInspectorTabScopeContext) -> [String] {
        let rawList: [String]
        if let sessionScope = sc.sessionScope {
            rawList = store.stagePool.existingStore(for: sessionScope)?.insights?.detectedLocalUrls
                ?? store.activeStageStore?.insights?.detectedLocalUrls
                ?? []
        } else {
            rawList = store.activeStageStore?.insights?.detectedLocalUrls ?? []
        }
        var seen = Set<String>()
        var out: [String] = []
        for item in rawList {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }

    private func persistBrowserState() {
        OrbitMacBrowserSurfaceRegistry.shared.saveState(
            OrbitMacBrowserSurfaceRegistry.PersistedBrowserState(
                urlInput: urlInput,
                loadedURLString: loadedURL?.absoluteString,
                viewportPresetRaw: viewportPreset.rawValue,
                modeRaw: mode.rawValue
            ),
            for: browserSurfaceKey
        )
    }

    private func restoreBrowserStateIfNeeded() {
        let key = browserSurfaceKey
        guard didRestoreSurfaceKey != key else { return }
        didRestoreSurfaceKey = key
        if let saved = OrbitMacBrowserSurfaceRegistry.shared.state(for: key) {
            urlInput = saved.urlInput
            if let loadedStr = saved.loadedURLString,
               let url = Self.normalizeSmartURL(loadedStr),
               OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                loadedURL = url
            } else {
                loadedURL = nil
            }
            if let restoredPreset = OrbitBrowserViewportPreset(rawValue: saved.viewportPresetRaw) {
                viewportPreset = restoredPreset
            }
            if let restoredMode = OrbitBrowserMode(rawValue: saved.modeRaw) {
                mode = restoredMode
            }
            return
        }
        if let liveURL = OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: key)?.url {
            urlInput = liveURL.absoluteString
            loadedURL = liveURL
            persistBrowserState()
        }
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sc = scope
        let allTunnels = OrbitActivePreviewTunnelLogic.parseTunnels(from: store.workbench.activePreviewTunnelsByKey)
        let scopedTunnels = sc.hostId.isEmpty ? allTunnels : allTunnels.filter { $0.hostId == sc.hostId }
        let activeTunnels = scopedTunnels.isEmpty ? allTunnels : scopedTunnels
        let isDetached = OrbitMacBrowserSurfaceRegistry.shared.isDetached(surfaceKey: browserSurfaceKey)
        let reattachNonce = OrbitMacBrowserSurfaceRegistry.shared.reattachNonce(for: browserSurfaceKey)
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible

        VStack(spacing: 0) {
            browserHeader(palette: palette, scope: sc, activeTunnels: activeTunnels)

            // Remote loopback tunnel helper bar
            if mode == .preview, !sc.isLocalHost, let loopbackPort = extractLoopbackPort(from: urlInput) {
                HStack(spacing: 8) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.accentSky)
                    Text(OrbitL10n.fmt("Remote host localhost:%u can be forwarded over an E2EE tunnel.", loopbackPort))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        openTunnelForPort(loopbackPort, hostId: sc.hostId)
                    } label: {
                        Text(isOpeningTunnel ? OrbitL10n.tr("Tunneling…") : OrbitL10n.tr("Open Tunnel"))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isOpeningTunnel)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.accentSky.opacity(0.08))
                OrbitMacHairline()
            }

            if mode == .preview {
                previewCanvas(
                    palette: palette,
                    scope: sc,
                    activeTunnels: activeTunnels,
                    isDetached: isDetached,
                    reattachNonce: reattachNonce
                )
            } else {
                liveCdpBody(palette: palette, scope: sc)
            }
        }
        .background(palette.canvas)
        .background {
            if isSlotKeyboardOwner {
                Group {
                    Button("") { isAddressBarFocused = true }
                        .keyboardShortcut("l", modifiers: .command)
                    Button("") { reloadActiveBrowser() }
                        .keyboardShortcut("r", modifiers: .command)
                }
                .frame(width: 0, height: 0)
                .opacity(0)
            }
        }
        .onChange(of: store.workbench.browserReloadNonce) { _, _ in
            guard isVisible else { return }
            reloadActiveBrowser()
        }
        .onChange(of: reattachNonce) { _, _ in
            if let liveURL = OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: browserSurfaceKey)?.url {
                urlInput = liveURL.absoluteString
                loadedURL = liveURL
                persistBrowserState()
            }
        }
        .onChange(of: navController.currentURLString) { _, updated in
            if !updated.isEmpty && !isAddressBarFocused && mode == .preview {
                urlInput = updated
                if let parsed = Self.normalizeSmartURL(updated),
                   OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) {
                    loadedURL = parsed
                }
                persistBrowserState()
            }
        }
        .onChange(of: mode) { _, _ in
            persistBrowserState()
        }
        .onChange(of: viewportPreset) { _, _ in
            persistBrowserState()
        }
        .onChange(of: tab?.focusNonce ?? 0) { _, _ in
            if let target = requestedInitialUrl {
                urlInput = target
                navigate(scope: sc)
            }
        }
        .onChange(of: activeCdpSession?.lastScreenshotBase64, initial: true) { _, nextBase64 in
            cdpScreenshotDecodeTask?.cancel()
            guard let nextBase64, !nextBase64.isEmpty else {
                cachedCdpScreenshotSource = nil
                cachedCdpScreenshotImage = nil
                return
            }
            if cachedCdpScreenshotSource == nextBase64, cachedCdpScreenshotImage != nil {
                return
            }
            let payload = nextBase64
            cdpScreenshotDecodeTask = Task { @MainActor in
                let decoded: (cgImage: CGImage, size: CGSize)? = await Task.detached(priority: .userInitiated) {
                    guard let data = Data(base64Encoded: payload),
                          let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        return nil
                    }
                    return (cgImage, CGSize(width: cgImage.width, height: cgImage.height))
                }.value
                guard !Task.isCancelled else { return }
                cachedCdpScreenshotSource = payload
                if let decoded {
                    cachedCdpScreenshotImage = NSImage(cgImage: decoded.cgImage, size: decoded.size)
                } else {
                    cachedCdpScreenshotImage = nil
                }
            }
        }
        .onDisappear {
            highlightClearTask?.cancel()
            highlightClearTask = nil
            cdpScreenshotDecodeTask?.cancel()
            cdpScreenshotDecodeTask = nil
        }
        .onAppear {
            restoreBrowserStateIfNeeded()
            if !sc.hostId.isEmpty, let wsId = sc.workspaceId {
                store.requestWorkspaceScripts(hostId: sc.hostId, workspaceId: wsId)
            }
        }
        .task(id: "\(browserSurfaceKey)::\(requestedInitialUrl ?? "")") {
            restoreBrowserStateIfNeeded()
            if !sc.hostId.isEmpty, let wsId = sc.workspaceId {
                store.requestWorkspaceScripts(hostId: sc.hostId, workspaceId: wsId)
            }
            if loadedURL == nil, let initial = requestedInitialUrl {
                urlInput = initial
                navigate(scope: sc)
            }
        }
        .task(id: "\(mode.rawValue)::\(sc.hostId)") {
            if mode == .liveCdp {
                await refreshCdpSessions(hostId: sc.hostId)
            }
        }
        .task(id: "\(mode.rawValue)::\(activeCdpSession?.sessionId ?? "")::\(cdpAutoRefreshEnabled)::\(isVisible)::\(isAppVisible)") {
            guard mode == .liveCdp,
                  cdpAutoRefreshEnabled,
                  isVisible,
                  isAppVisible,
                  let sessionId = activeCdpSession?.sessionId else {
                return
            }
            while !Task.isCancelled && isVisible && OrbitMacAppVisibilityState.shared.isVisible {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    break
                }
                guard !Task.isCancelled && isVisible && OrbitMacAppVisibilityState.shared.isVisible else { break }
                if !cdpBusy {
                    await executeCdpAction(
                        hostId: sc.hostId,
                        sessionId: sessionId,
                        action: ["kind": "screenshot", "full_page": false]
                    )
                }
            }
        }
    }

    private func reloadActiveBrowser() {
        let sc = scope
        if mode == .preview {
            navController.reloadOrStop()
        } else if let session = activeCdpSession {
            Task { @MainActor in
                await executeCdpAction(hostId: sc.hostId, sessionId: session.sessionId, action: ["kind": "reload"])
            }
        }
    }

    // MARK: - Quiet 36pt Browser Header (Fits 320pt Cleanly Without Clipping)

    @ViewBuilder
    private func browserHeader(
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext,
        activeTunnels: [OrbitActivePreviewTunnelEntry]
    ) -> some View {
        let effectiveExternalURL = mode == .liveCdp ? (activeCdpSession?.url ?? urlInput) : (loadedURL?.absoluteString ?? urlInput)
        let hasExternalURL = !effectiveExternalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canReload = mode == .preview ? (loadedURL != nil) : (activeCdpSession != nil)

        OrbitInspectorPaneHeader(palette: palette) {
            // Back / Forward / Reload-or-Stop
            HStack(spacing: 1) {
                OrbitInspectorIconButton(
                    systemName: "chevron.left",
                    palette: palette,
                    size: 22,
                    iconSize: 11,
                    isDisabled: mode == .preview ? !navController.canGoBack : activeCdpSession == nil,
                    tooltip: OrbitL10n.tr("Back")
                ) {
                    if mode == .preview {
                        navController.goBack()
                    } else if let s = activeCdpSession {
                        Task { @MainActor in
                            await executeCdpAction(hostId: scope.hostId, sessionId: s.sessionId, action: ["kind": "back"])
                        }
                    }
                }

                if mode == .preview && navController.canGoForward {
                    OrbitInspectorIconButton(
                        systemName: "chevron.right",
                        palette: palette,
                        size: 22,
                        iconSize: 11,
                        tooltip: OrbitL10n.tr("Forward")
                    ) {
                        navController.goForward()
                    }
                }

                if canReload {
                    OrbitInspectorIconButton(
                        systemName: (mode == .preview && navController.isLoading) ? "xmark" : "arrow.clockwise",
                        palette: palette,
                        size: 22,
                        iconSize: 11,
                        tooltip: (mode == .preview && navController.isLoading) ? OrbitL10n.tr("Stop Loading") : OrbitL10n.tr("Reload Page"),
                        action: reloadActiveBrowser
                    )
                }
            }

            // Borderless Quiet Smart URL Capsule (`⌘L`)
            HStack(spacing: 5) {
                if mode == .preview && navController.isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: mode == .liveCdp ? "display" : "globe")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }

                TextField(OrbitL10n.tr(":3000, localhost, or https://…"), text: $urlInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .focused($isAddressBarFocused)
                    .onSubmit { navigate(scope: scope) }

                if !urlInput.isEmpty && isAddressBarFocused {
                    Button {
                        urlInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .frame(minWidth: 110, maxWidth: .infinity)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isAddressBarFocused ? palette.borderStrong : palette.hairline, lineWidth: 0.5)
            )

            // Active Preview Tunnels Popover Trigger (`<= 280pt`)
            if !activeTunnels.isEmpty {
                Button {
                    isTunnelsPopoverOpen.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "network.badge.shield.half.filled")
                            .font(.system(size: 10, weight: .semibold))
                        Text("\(activeTunnels.count)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                    }
                    .foregroundStyle(palette.accentSky)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(palette.accentSky.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Active Remote Preview Tunnels"))
                .popover(isPresented: $isTunnelsPopoverOpen, arrowEdge: .bottom) {
                    activePreviewTunnelsPopover(tunnels: activeTunnels, scope: scope, palette: palette)
                }
            }

            // Pop Out to Floating Window (ZERO reload!)
            OrbitInspectorIconButton(
                systemName: "macwindow.badge.plus",
                palette: palette,
                size: 24,
                iconSize: 11,
                isDisabled: !hasExternalURL,
                tooltip: OrbitL10n.tr("Pop Out to Floating Browser Window")
            ) {
                popoutBrowser(effectiveExternalURL: effectiveExternalURL, hostId: scope.hostId)
            }

            // Quiet Overflow Menu (Mode: Preview / Live CDP, Viewport Presets, Open in Default Browser)
            Menu {
                Section(OrbitL10n.tr("Browser Engine")) {
                    Button {
                        mode = .preview
                    } label: {
                        Label(
                            OrbitL10n.tr("Sandboxed Preview"),
                            systemImage: mode == .preview ? "checkmark" : "safari"
                        )
                    }

                    Button {
                        mode = .liveCdp
                    } label: {
                        Label(
                            OrbitL10n.tr("Live Chromium CDP"),
                            systemImage: mode == .liveCdp ? "checkmark" : "display"
                        )
                    }
                }

                if mode == .preview {
                    Divider()
                    Menu(OrbitL10n.fmt("Viewport (%@)", viewportPreset.label)) {
                        ForEach(OrbitBrowserViewportPreset.allCases) { preset in
                            Button {
                                viewportPreset = preset
                            } label: {
                                Label(preset.label, systemImage: viewportPreset == preset ? "checkmark" : preset.symbolName)
                            }
                        }
                    }
                }

                Divider()

                Button {
                    popoutBrowser(effectiveExternalURL: effectiveExternalURL, hostId: scope.hostId)
                } label: {
                    Label(OrbitL10n.tr("Pop Out to Floating Window"), systemImage: "macwindow.badge.plus")
                }
                .disabled(!hasExternalURL)

                Button {
                    openExternalBrowser(urlString: effectiveExternalURL)
                } label: {
                    Label(OrbitL10n.tr("Open in Default Browser"), systemImage: "arrow.up.right.square")
                }
                .disabled(!hasExternalURL)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Browser Options"))
        }
    }

    @ViewBuilder
    private func activePreviewTunnelsPopover(
        tunnels: [OrbitActivePreviewTunnelEntry],
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.fmt("Active Preview Tunnels (%d)", tunnels.count))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
            }

            OrbitMacHairline()

            VStack(alignment: .leading, spacing: 6) {
                ForEach(tunnels) { entry in
                    let hostName = store.fleet.hosts.first(where: { $0.hostId == entry.hostId })?.displayName ?? entry.hostId
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(hostName) :\(entry.port)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text(entry.localUrl)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)

                        OrbitInspectorIconButton(
                            systemName: "doc.on.doc",
                            palette: palette,
                            size: 20,
                            iconSize: 10,
                            tooltip: OrbitL10n.tr("Copy URL")
                        ) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.localUrl, forType: .string)
                            store.showToast(OrbitL10n.tr("Copied tunnel URL"), style: .info)
                        }

                        OrbitInspectorIconButton(
                            systemName: "arrow.up.right.square",
                            palette: palette,
                            size: 20,
                            iconSize: 10,
                            tooltip: OrbitL10n.tr("Open in Browser")
                        ) {
                            urlInput = entry.localUrl
                            mode = .preview
                            navigate(scope: scope)
                            isTunnelsPopoverOpen = false
                        }

                        OrbitInspectorIconButton(
                            systemName: "xmark",
                            palette: palette,
                            size: 20,
                            iconSize: 10,
                            tooltip: OrbitL10n.tr("Close Tunnel")
                        ) {
                            Task { @MainActor in
                                let closed = await store.closeRemotePreviewTunnel(hostId: entry.hostId, port: entry.port)
                                if closed {
                                    store.showToast(OrbitL10n.fmt("Closed tunnel :%u", entry.port), style: .info)
                                }
                            }
                        }
                    }
                    .padding(8)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    private func popoutBrowser(effectiveExternalURL: String, hostId: String) {
        let title = navController.pageTitle.isEmpty ? (loadedURL?.host ?? "Browser") : navController.pageTitle
        if mode == .preview {
            OrbitBrowserPopoutWindowController.shared.openReparentedPopout(
                surfaceKey: browserSurfaceKey,
                urlString: effectiveExternalURL,
                title: title,
                hostId: hostId
            )
        } else {
            OrbitBrowserPopoutWindowController.shared.openPopout(
                urlString: effectiveExternalURL,
                title: title,
                hostId: hostId
            )
        }
    }

    private func openExternalBrowser(urlString: String) {
        if let url = Self.normalizeSmartURL(urlString),
           OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Preview Canvas & Live Local URL / Service Quick Launch

    private struct QuickLaunchTarget: Identifiable {
        let id: String
        let title: String
        let url: String
        let isRunning: Bool
        let remoteTunnelPort: UInt16?
    }

    private func buildQuickLaunchTargets(
        scope: OrbitInspectorTabScopeContext,
        activeTunnels: [OrbitActivePreviewTunnelEntry]
    ) -> [QuickLaunchTarget] {
        var targets: [QuickLaunchTarget] = []
        var seenUrls = Set<String>()

        // 1. Active E2EE remote preview tunnels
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

        // 2. Live detected local URLs from agent terminal / turn insights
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

        // 3. Configured Workspace Services (`workspaceScripts`)
        let scripts: [FfiWorkspaceScriptInfo] = {
            if let wsId = scope.workspaceId {
                return store.workspaceScripts(hostId: scope.hostId, workspaceId: wsId)
            }
            if scope.hostId == store.resolvedWorkbenchHostId() {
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
    private func previewCanvas(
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
                                Button {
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
                                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                                    )
                                }
                                .buttonStyle(.plain)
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

    // MARK: - Live CDP Mode Body

    @ViewBuilder
    private func liveCdpBody(palette: OrbitPalette, scope: OrbitInspectorTabScopeContext) -> some View {
        VStack(spacing: 0) {
            if let session = activeCdpSession {
                HStack(spacing: 6) {
                    if cdpSessions.count > 1 {
                        Menu {
                            ForEach(cdpSessions) { item in
                                Button(item.title.isEmpty ? item.sessionId : "\(item.title) (\(item.sessionId.prefix(6)))") {
                                    activeCdpSessionId = item.sessionId
                                }
                            }
                        } label: {
                            Text(String(session.sessionId.prefix(10)))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    } else {
                        Text(String(session.sessionId.prefix(10)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                    }

                    Text("\(session.elementCount) refs")
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())

                    Spacer(minLength: 4)

                    Button {
                        pickElementMode.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "scope")
                                .font(.system(size: 11, weight: .medium))
                            Text(OrbitL10n.tr("Pick"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(pickElementMode ? palette.onPrimary : palette.fgPrimary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(pickElementMode ? palette.accentSky : palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(cdpBusy)
                    .help(OrbitL10n.tr("Pick DOM element to attach to Composer"))

                    Button {
                        cdpAutoRefreshEnabled.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(cdpAutoRefreshEnabled ? palette.direct : palette.fgFaint)
                                .frame(width: 5, height: 5)
                            Text(OrbitL10n.tr("Live"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(cdpAutoRefreshEnabled ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            cdpAutoRefreshEnabled ? palette.direct.opacity(0.12) : palette.subtleFill,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Auto-refresh screenshot every 2s while visible"))

                    Button {
                        consoleDrawerOpen.toggle()
                    } label: {
                        Text("\(session.consoleErrors.count) err")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(session.consoleErrors.isEmpty ? palette.fgMuted : palette.warning)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        auditDrawerOpen.toggle()
                    } label: {
                        Text(OrbitL10n.tr("Audit"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(auditDrawerOpen ? palette.fgPrimary : palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(auditDrawerOpen ? palette.activeRowFill : palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    OrbitInspectorIconButton(
                        systemName: "xmark",
                        palette: palette,
                        size: 20,
                        iconSize: 10,
                        isDisabled: cdpBusy,
                        tooltip: OrbitL10n.tr("Close CDP Session")
                    ) {
                        Task { @MainActor in await closeCdpSession(hostId: scope.hostId, sessionId: session.sessionId) }
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(palette.elevated)
                OrbitMacHairline()

                if pickElementMode {
                    HStack(spacing: 6) {
                        Image(systemName: "scope")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.accentSky)
                        Text(OrbitL10n.tr("Click any element on the live canvas to attach its DOM selector chip to Composer."))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                        Button(OrbitL10n.tr("Cancel")) { pickElementMode = false }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.accentSky.opacity(0.08))
                    OrbitMacHairline()
                }

                if consoleDrawerOpen {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            if session.consoleErrors.isEmpty {
                                Text(OrbitL10n.tr("No console errors captured."))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            } else {
                                ForEach(Array(session.consoleErrors.enumerated()), id: \.offset) { _, err in
                                    Text(err)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.warning)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    .frame(maxHeight: 110)
                    .background(palette.code)
                    OrbitMacHairline()
                }

                cdpScreenshotCanvas(session: session, scope: scope, palette: palette)

                OrbitMacHairline()

                HStack(spacing: 6) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)

                    TextField(OrbitL10n.tr("Type into active element…"), text: $cdpTypeInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .onSubmit { sendCdpTypedText(hostId: scope.hostId, sessionId: session.sessionId) }

                    Button {
                        cdpTypeSubmitOnEnter.toggle()
                    } label: {
                        Text("↵")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(cdpTypeSubmitOnEnter ? palette.fgPrimary : palette.fgMuted)
                            .frame(width: 24, height: 24)
                            .background(
                                cdpTypeSubmitOnEnter ? palette.activeRowFill : palette.subtleFill,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Submit Enter after typing"))

                    Button(OrbitL10n.tr("Type")) {
                        sendCdpTypedText(hostId: scope.hostId, sessionId: session.sessionId)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(cdpBusy || cdpTypeInput.isEmpty)

                    Menu {
                        Button("Enter") { sendCdpPressKey(hostId: scope.hostId, sessionId: session.sessionId, key: "Enter") }
                        Button("Tab") { sendCdpPressKey(hostId: scope.hostId, sessionId: session.sessionId, key: "Tab") }
                        Button("Escape") { sendCdpPressKey(hostId: scope.hostId, sessionId: session.sessionId, key: "Escape") }
                        Button("Backspace") { sendCdpPressKey(hostId: scope.hostId, sessionId: session.sessionId, key: "Backspace") }
                        Divider()
                        Button("Page Down") {
                            Task { @MainActor in
                                await executeCdpAction(hostId: scope.hostId, sessionId: session.sessionId, action: ["kind": "scroll", "delta_x": 0.0, "delta_y": 480.0])
                            }
                        }
                        Button("Page Up") {
                            Task { @MainActor in
                                await executeCdpAction(hostId: scope.hostId, sessionId: session.sessionId, action: ["kind": "scroll", "delta_x": 0.0, "delta_y": -480.0])
                            }
                        }
                    } label: {
                        Image(systemName: "command")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 24, height: 24)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(cdpBusy)
                    .help(OrbitL10n.tr("Send Special Key or Scroll"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.drawer)

                if auditDrawerOpen {
                    OrbitMacHairline()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(session.recentActions.reversed()) { audit in
                                HStack(spacing: 6) {
                                    Image(systemName: audit.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(audit.ok ? palette.direct : palette.danger)
                                    Text(audit.action)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(audit.target)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                    Spacer()
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 120)
                    .background(palette.drawer)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "display")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgFaint)
                    Text(OrbitL10n.tr("Live CDP Browser Session"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Launch an isolated Chromium CDP session with live click, scroll, keyboard forwarding, and DOM element picking."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 260)
                    Button {
                        Task { @MainActor in await startNewCdpSession(scope: scope) }
                    } label: {
                        Label(cdpBusy ? OrbitL10n.tr("Starting…") : OrbitL10n.tr("Start CDP Session"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(cdpBusy || scope.hostId.isEmpty)

                    if let binary = cdpChromeBinary, !binary.isEmpty {
                        Text("Chrome: \(OrbitPathLogic.basename(binary))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func cdpScreenshotCanvas(
        session: OrbitCdpSessionSummary,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        if let image = cachedCdpScreenshotImage {
            GeometryReader { geo in
                let imgSize = image.size.width > 0 && image.size.height > 0
                    ? image.size
                    : CGSize(width: CGFloat(max(1, session.viewportWidth)), height: CGFloat(max(1, session.viewportHeight)))
                let padW = max(1, geo.size.width - 16)
                let padH = max(1, geo.size.height - 16)
                let scale = min(padW / imgSize.width, padH / imgSize.height)
                let renderedW = imgSize.width * scale
                let renderedH = imgSize.height * scale

                ZStack(alignment: .topLeading) {
                    Image(nsImage: image)
                        .resizable()
                        .frame(width: renderedW, height: renderedH)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(pickElementMode ? palette.accentSky : palette.borderDefault, lineWidth: pickElementMode ? 1.5 : 0.75)
                        )
                        .overlay {
                            OrbitCdpInteractiveCanvasOverlay(
                                onNormalizedTap: { norm in
                                    let vpX = Double(norm.x) * Double(max(1, session.viewportWidth))
                                    let vpY = Double(norm.y) * Double(max(1, session.viewportHeight))
                                    handleCdpCanvasTap(hostId: scope.hostId, session: session, x: vpX, y: vpY)
                                },
                                onScroll: { dx, dy in
                                    guard !cdpBusy else { return }
                                    Task { @MainActor in
                                        await executeCdpAction(
                                            hostId: scope.hostId,
                                            sessionId: session.sessionId,
                                            action: ["kind": "scroll", "delta_x": dx, "delta_y": dy]
                                        )
                                    }
                                }
                            )
                        }

                    if let hl = pickedHighlight {
                        let rx = CGFloat(hl.box.x / max(1, hl.vw)) * renderedW
                        let ry = CGFloat(hl.box.y / max(1, hl.vh)) * renderedH
                        let rw = max(4, CGFloat(hl.box.width / max(1, hl.vw)) * renderedW)
                        let rh = max(4, CGFloat(hl.box.height / max(1, hl.vh)) * renderedH)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(palette.accentSky.opacity(0.18))
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(palette.accentSky, lineWidth: 1.5))
                            .frame(width: rw, height: rh)
                            .offset(x: rx, y: ry)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(palette.code)
        } else {
            VStack(spacing: 8) {
                if cdpBusy {
                    ProgressView().controlSize(.small)
                }
                Text(OrbitL10n.tr("No screenshot captured yet"))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
                Button(OrbitL10n.tr("Capture Screenshot")) {
                    Task { @MainActor in
                        await executeCdpAction(
                            hostId: scope.hostId,
                            sessionId: session.sessionId,
                            action: ["kind": "screenshot", "full_page": false]
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(cdpBusy)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.code)
        }
    }

    private func sendCdpTypedText(hostId: String, sessionId: String) {
        let text = cdpTypeInput
        guard !text.isEmpty, !cdpBusy else { return }
        cdpTypeInput = ""
        let shouldSubmit = cdpTypeSubmitOnEnter
        Task { @MainActor in
            await executeCdpAction(
                hostId: hostId,
                sessionId: sessionId,
                action: ["kind": "type", "text": text, "submit": shouldSubmit]
            )
        }
    }

    private func sendCdpPressKey(hostId: String, sessionId: String, key: String) {
        guard !cdpBusy else { return }
        Task { @MainActor in
            await executeCdpAction(
                hostId: hostId,
                sessionId: sessionId,
                action: ["kind": "press_key", "key": key]
            )
        }
    }

    // MARK: - Smart URL Normalization (`:port`, `localhost`, `*.localhost`, `0.0.0.0`, `[::1]`) & CDP Actions

    private static func hasExplicitNonPortScheme(_ value: String) -> Bool {
        let authorityBoundary = value.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? value.endIndex
        guard let colonIdx = value[..<authorityBoundary].firstIndex(of: ":"),
              colonIdx > value.startIndex else {
            return false
        }
        let schemePart = value[..<colonIdx]
        guard let first = schemePart.first, first.isASCII, first.isLetter else {
            return false
        }
        guard schemePart.allSatisfy({ ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }) else {
            return false
        }
        let afterColon = value[value.index(after: colonIdx)..<authorityBoundary]
        if !afterColon.isEmpty,
           afterColon.allSatisfy({ $0.isASCII && $0.isNumber }),
           let port = Int(afterColon),
           (1...65535).contains(port) {
            return false
        }
        return true
    }

    public static func normalizeSmartURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Bare IPv6 loopback (`::1` or `::1/path`)
        if trimmed == "::1" || trimmed.hasPrefix("::1/") || trimmed.hasPrefix("::1?") || trimmed.hasPrefix("::1#") {
            let suffix = String(trimmed.dropFirst(3))
            return URL(string: "http://[::1]\(suffix)")
        }

        // Port shorthand (`:3000` or `:5173/app`)
        if trimmed.hasPrefix(":") {
            let afterColon = trimmed.dropFirst()
            if let first = afterColon.first, first.isASCII && first.isNumber {
                return URL(string: "http://localhost\(trimmed)")
            }
        }

        if trimmed.contains("://") || hasExplicitNonPortScheme(trimmed) {
            return URL(string: trimmed)
        }

        if let probe = URL(string: "http://\(trimmed)"),
           let host = probe.host, !host.isEmpty,
           OrbitSandboxedWebPolicy.isLoopbackOrLocalHTTPHost(host) {
            return probe
        }

        return URL(string: "https://\(trimmed)")
    }

    private func navigate(scope: OrbitInspectorTabScopeContext) {
        guard let parsed = Self.normalizeSmartURL(urlInput),
              OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) else {
            store.showToast(OrbitL10n.tr("Blocked URL — only HTTPS and loopback HTTP are allowed"), style: .warning)
            return
        }
        urlInput = parsed.absoluteString
        if mode == .preview {
            loadedURL = parsed
            persistBrowserState()
        } else if let session = activeCdpSession {
            persistBrowserState()
            Task { @MainActor in
                await executeCdpAction(
                    hostId: scope.hostId,
                    sessionId: session.sessionId,
                    action: ["kind": "navigate", "url": parsed.absoluteString]
                )
            }
        } else {
            persistBrowserState()
            Task { @MainActor in await startNewCdpSession(scope: scope) }
        }
    }

    private func extractLoopbackPort(from raw: String) -> UInt16? {
        guard let url = Self.normalizeSmartURL(raw),
              url.scheme?.lowercased() == "http",
              let host = url.host,
              OrbitSandboxedWebPolicy.isLoopbackOrLocalHTTPHost(host),
              let port = url.port,
              port > 0 && port <= 65535 else {
            return nil
        }
        return UInt16(port)
    }

    private func openTunnelForPort(_ port: UInt16, hostId: String) {
        guard !hostId.isEmpty else { return }
        isOpeningTunnel = true
        Task { @MainActor in
            defer { isOpeningTunnel = false }
            if let localUrl = await store.openRemotePreviewTunnel(hostId: hostId, port: port),
               let parsed = URL(string: localUrl),
               OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) {
                urlInput = parsed.absoluteString
                loadedURL = parsed
                persistBrowserState()
                store.showToast(OrbitL10n.fmt("Tunneled remote :%u -> %@", port, localUrl), style: .success)
            }
        }
    }

    private func refreshCdpSessions(hostId: String) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listBrowserSessionsJson(hostId: hostId)
            }
            guard let data = json.data(using: .utf8) else { return }
            let snap = try JSONDecoder().decode(OrbitCdpBrowserSnapshotResponse.self, from: data)
            cdpSessions = snap.sessions
            cdpChromeBinary = snap.chromeBinary
            if activeCdpSessionId == nil || !snap.sessions.contains(where: { $0.sessionId == activeCdpSessionId }) {
                activeCdpSessionId = snap.sessions.first?.sessionId
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func startNewCdpSession(scope: OrbitInspectorTabScopeContext) async {
        guard let desktop = store.desktopBridge, !scope.hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        var payload: [String: Any] = [
            "host_id": scope.hostId,
            "headless": true,
            "viewport_width": 1280,
            "viewport_height": 800,
            "workspace_root": scope.validCwd ?? "",
        ]
        if !scope.agentId.isEmpty { payload["agent_id"] = scope.agentId }
        if let url = Self.normalizeSmartURL(urlInput),
           OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
            payload["initial_url"] = url.absoluteString
        }
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
              let reqJson = String(data: reqData, encoding: .utf8) else {
            return
        }
        do {
            let respJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.createBrowserSessionJson(reqJson: reqJson)
            }
            if let data = respJson.data(using: .utf8),
               let created = try? JSONDecoder().decode(OrbitCdpSessionSummary.self, from: data) {
                upsertCdpSession(created)
                activeCdpSessionId = created.sessionId
                await executeCdpAction(
                    hostId: scope.hostId,
                    sessionId: created.sessionId,
                    action: ["kind": "screenshot", "full_page": false]
                )
            } else {
                await refreshCdpSessions(hostId: scope.hostId)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func executeCdpAction(hostId: String, sessionId: String, action: [String: Any]) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        let payload: [String: Any] = [
            "host_id": hostId,
            "session_id": sessionId,
            "action": action,
        ]
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
              let reqJson = String(data: reqData, encoding: .utf8) else {
            return
        }
        do {
            let respJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.executeBrowserActionJson(reqJson: reqJson)
            }
            guard let data = respJson.data(using: .utf8) else { return }
            let resp = try JSONDecoder().decode(OrbitCdpActionResponse.self, from: data)
            var updated = resp.session
            if updated.lastScreenshotBase64 == nil, let shot = resp.screenshotBase64 {
                updated = OrbitCdpSessionSummary(
                    sessionId: updated.sessionId,
                    agentId: updated.agentId,
                    url: updated.url,
                    title: updated.title,
                    viewportWidth: updated.viewportWidth,
                    viewportHeight: updated.viewportHeight,
                    headless: updated.headless,
                    elementCount: updated.elementCount,
                    consoleErrors: updated.consoleErrors,
                    recentActions: updated.recentActions,
                    lastScreenshotBase64: shot,
                    updatedAtMs: updated.updatedAtMs
                )
            }
            upsertCdpSession(updated)
            if !updated.url.isEmpty { urlInput = updated.url }

            if let picked = resp.pickedElement {
                attachPickedElementToComposer(picked, session: updated)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func closeCdpSession(hostId: String, sessionId: String) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.closeBrowserSessionJson(hostId: hostId, sessionId: sessionId)
            }
            cdpSessions.removeAll { $0.sessionId == sessionId }
            if activeCdpSessionId == sessionId {
                activeCdpSessionId = cdpSessions.first?.sessionId
            }
            pickElementMode = false
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func handleCdpCanvasTap(hostId: String, session: OrbitCdpSessionSummary, x: Double, y: Double) {
        guard !cdpBusy else { return }
        if pickElementMode {
            pickElementMode = false
            Task { @MainActor in
                await executeCdpAction(
                    hostId: hostId,
                    sessionId: session.sessionId,
                    action: ["kind": "pick_element", "x": x, "y": y, "interactive": false]
                )
            }
        } else {
            Task { @MainActor in
                await executeCdpAction(
                    hostId: hostId,
                    sessionId: session.sessionId,
                    action: ["kind": "click", "x": x, "y": y]
                )
            }
        }
    }

    private func attachPickedElementToComposer(_ picked: OrbitCdpPickedElementInfo, session: OrbitCdpSessionSummary) {
        if let box = picked.computedBox {
            pickedHighlight = (box, Double(max(1, session.viewportWidth)), Double(max(1, session.viewportHeight)))
            highlightClearTask?.cancel()
            highlightClearTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                if !Task.isCancelled { pickedHighlight = nil }
            }
        }

        let summaryParts = [
            "<\(picked.tag)>",
            picked.textPreview.isEmpty ? nil : "\"\(picked.textPreview.prefix(80))\"",
            picked.outerHtmlExcerpt.isEmpty ? nil : String(picked.outerHtmlExcerpt.prefix(160)),
        ].compactMap { $0 }
        let summary = summaryParts.joined(separator: " ")
        store.addRichAttachment(
            OrbitMacRichAttachment(
                kind: .domElement(selector: picked.selector, summary: summary),
                displayName: "<\(picked.tag)> \(picked.selector)",
                referencePath: picked.pageUrl.isEmpty ? nil : picked.pageUrl,
                subtitle: picked.textPreview.isEmpty ? picked.pageUrl : picked.textPreview
            )
        )
        store.showToast(OrbitL10n.fmt("Attached DOM element %@", picked.selector), style: .success)
    }

    private func upsertCdpSession(_ session: OrbitCdpSessionSummary) {
        if let idx = cdpSessions.firstIndex(where: { $0.sessionId == session.sessionId }) {
            cdpSessions[idx] = session
        } else {
            cdpSessions.insert(session, at: 0)
        }
    }
}
