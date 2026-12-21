import AppKit
import Foundation
import OrbitAppleDesign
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

    private init() {
        OrbitDesignCacheManager.registerPurgeHook("OrbitMacBrowserSurfaceRegistry") {
            Task { @MainActor in
                OrbitMacBrowserSurfaceRegistry.shared.purgeInactiveWebViews()
            }
        }
    }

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
        preferences: OrbitMacWindowPreferences? = nil,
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
            preferences: preferences,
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

    /// Tears down all unwindowed, non-detached `WKWebView` instances under memory pressure while
    /// preserving `stateBySurfaceKey` so revisiting any tab cleanly reloads its last URL.
    public func purgeInactiveWebViews() {
        let candidates = order.filter { key in
            detachedPopouts[key] == nil && webViews[key]?.window == nil
        }
        for key in candidates {
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
            if let evicted = webViews.removeValue(forKey: key) {
                teardown(evicted)
            }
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
            if candidate == protectedKey
                || detachedPopouts[candidate] != nil
                || webViews[candidate]?.window != nil
            {
                idx += 1
                continue
            }
            order.remove(at: idx)
            stateBySurfaceKey.removeValue(forKey: candidate)
            reattachNonceBySurfaceKey.removeValue(forKey: candidate)
            if let evicted = webViews.removeValue(forKey: candidate) {
                teardown(evicted)
            }
        }
    }

    private func teardown(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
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
        hostId: String?,
        preferences: OrbitMacWindowPreferences? = nil
    ) {
        let validated = OrbitSandboxedWebPolicy.normalizeSmartURL(urlString)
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
            preferences: preferences,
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
        guard let url = OrbitSandboxedWebPolicy.normalizeSmartURL(raw),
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
private final class OrbitReparentedBrowserPopoutWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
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
        preferences: OrbitMacWindowPreferences?,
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
                preferences: preferences,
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
        liveWebView.uiDelegate = self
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
            if webView.uiDelegate === self {
                webView.uiDelegate = nil
            }
            if webView.superview === webContainer {
                webView.removeFromSuperview()
            }
        }
        model.webView = nil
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
    var preferences: OrbitMacWindowPreferences?
    let onDockBack: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette: OrbitPalette = preferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: model.goBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.canGoBack ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!model.canGoBack)

                Button(action: model.goForward) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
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
                        OrbitMacActivitySpinner(.inline)
                    } else {
                        Image(systemName: "globe")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    TextField("https://…", text: $model.addressText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, design: .monospaced))
                        .onSubmit { model.navigate(to: model.addressText) }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))

                Button {
                    if let url = OrbitSandboxedWebPolicy.normalizeSmartURL(model.addressText),
                       OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 13, weight: .medium))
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
                            .font(.system(size: 11, weight: .bold))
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
