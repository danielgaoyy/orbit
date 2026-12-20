import SwiftUI
import UIKit
import WebKit

// MARK: - Single Shared Offscreen SVG Rasterizer (Zero WKWebView Inside List Cells)

/// Lazily hosts a single shared offscreen `WKWebView` solely for rasterizing SVGs into
/// cached `UIImage` snapshots, guaranteeing zero `WKWebView` instances inside Stage list cells
/// and deferring layout/snapshot commits whenever the Stage scroll view is actively scrolling.
@MainActor
final class OrbitDiagramOffscreenRasterizer: NSObject, WKNavigationDelegate {
    static let shared = OrbitDiagramOffscreenRasterizer()

    private static let idleTeardownDelayNs: UInt64 = 20_000_000_000

    private struct PendingJob {
        let hashKey: String
        let render: FfiRenderDiagramView
        let svg: String
        let width: CGFloat
        let height: CGFloat
        let isDark: Bool
        var retriedAfterTermination: Bool = false
        var continuations: [UUID: CheckedContinuation<UIImage?, Never>]
    }

    private var hostContainerView: UIView?
    private var webView: WKWebView?
    private var activeNavigation: WKNavigation?
    private var queue: [PendingJob] = []
    private var activeJob: PendingJob?
    private var activeTimeoutTask: Task<Void, Never>?
    private var activeSnapshotTask: Task<Void, Never>?
    private var idleTeardownTask: Task<Void, Never>?
    private var isStageScrolling: Bool = false
    private var hasDeferredPump: Bool = false

    private override init() {
        super.init()
    }

    func setStageScrolling(_ scrolling: Bool) {
        guard isStageScrolling != scrolling else { return }
        isStageScrolling = scrolling
        if !scrolling {
            schedulePumpWhenIdle()
        }
    }

    private var shouldDeferForScroll: Bool {
        isStageScrolling || RunLoop.current.currentMode == .tracking
    }

    private func schedulePumpWhenIdle() {
        guard activeJob == nil, !queue.isEmpty else {
            detachHostContainerIfIdle()
            return
        }
        guard !hasDeferredPump else { return }
        hasDeferredPump = true
        // `.default` mode fires only once UIScrollView leaves `.tracking` mode.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hasDeferredPump = false
                guard !self.isStageScrolling else { return }
                self.pumpNextIfIdle()
            }
        }
    }

    func rasterize(
        hashKey: String,
        render: FfiRenderDiagramView,
        width: CGFloat,
        height: CGFloat,
        isDark: Bool
    ) async -> UIImage? {
        if let cached = OrbitDiagramDiskCache.shared.cachedImageInMemory(hashKey: hashKey) {
            return cached
        }
        guard let svg = render.svg, !svg.isEmpty else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                if activeJob?.hashKey == hashKey {
                    activeJob?.continuations[id] = continuation
                } else if let index = queue.firstIndex(where: { $0.hashKey == hashKey }) {
                    queue[index].continuations[id] = continuation
                } else {
                    queue.append(PendingJob(
                        hashKey: hashKey,
                        render: render,
                        svg: svg,
                        width: width,
                        height: height,
                        isDark: isDark,
                        continuations: [id: continuation]
                    ))
                    if shouldDeferForScroll {
                        schedulePumpWhenIdle()
                    } else {
                        pumpNextIfIdle()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(id, hashKey: hashKey) }
        }
    }

    private func cancelWaiter(_ id: UUID, hashKey: String) {
        if activeJob?.hashKey == hashKey {
            activeJob?.continuations.removeValue(forKey: id)?.resume(returning: nil)
            if activeJob?.continuations.isEmpty == true {
                finishActiveJob(image: nil)
            }
        } else if let index = queue.firstIndex(where: { $0.hashKey == hashKey }) {
            queue[index].continuations.removeValue(forKey: id)?.resume(returning: nil)
            if queue[index].continuations.isEmpty { queue.remove(at: index) }
        }
    }

    func teardownIfIdle() {
        guard activeJob == nil, queue.isEmpty else { return }
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        releaseWebView()
    }

    func teardownOnMemoryWarning() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeSnapshotTask?.cancel()
        activeSnapshotTask = nil
        activeNavigation = nil
        if let current = activeJob {
            activeJob = nil
            for cont in current.continuations.values {
                cont.resume(returning: nil)
            }
        }
        let dropped = queue
        queue.removeAll()
        for job in dropped {
            for cont in job.continuations.values {
                cont.resume(returning: nil)
            }
        }
        releaseWebView()
    }

    private func releaseWebView() {
        if let wv = webView {
            wv.navigationDelegate = nil
            wv.stopLoading()
            wv.loadHTMLString("", baseURL: nil)
            wv.removeFromSuperview()
            webView = nil
        }
        hostContainerView?.removeFromSuperview()
        hostContainerView = nil
    }

    private func activeKeyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        return activeScene?.windows.first(where: { $0.isKeyWindow })
            ?? activeScene?.windows.first
    }

    private func attachWebViewContainer(for wv: WKWebView, size: CGSize) {
        let container: UIView
        if let existing = hostContainerView {
            container = existing
        } else {
            let v = UIView(frame: CGRect(origin: .zero, size: size))
            v.backgroundColor = .clear
            v.alpha = 0.01
            v.isUserInteractionEnabled = false
            v.isAccessibilityElement = false
            v.accessibilityElementsHidden = true
            v.clipsToBounds = true
            hostContainerView = v
            container = v
        }

        container.frame = CGRect(origin: .zero, size: size)
        if wv.superview !== container {
            wv.removeFromSuperview()
            container.addSubview(wv)
        }
        wv.frame = CGRect(origin: .zero, size: size)

        if let window = activeKeyWindow() {
            if container.superview !== window {
                container.removeFromSuperview()
                window.insertSubview(container, at: 0)
            }
        }
        container.setNeedsLayout()
        wv.setNeedsLayout()
    }

    private func detachHostContainerIfIdle() {
        guard activeJob == nil, queue.isEmpty else { return }
        hostContainerView?.removeFromSuperview()
        scheduleIdleTeardown()
    }

    private func scheduleIdleTeardown() {
        guard webView != nil else { return }
        idleTeardownTask?.cancel()
        idleTeardownTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.idleTeardownDelayNs)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.teardownIfIdle()
        }
    }

    private func ensureWebView(size: CGSize) -> WKWebView {
        if let existing = webView {
            attachWebViewContainer(for: existing, size: size)
            return existing
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let wv = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.isScrollEnabled = false
        wv.isUserInteractionEnabled = false
        wv.navigationDelegate = self
        self.webView = wv
        attachWebViewContainer(for: wv, size: size)
        return wv
    }

    private func pumpNextIfIdle() {
        guard activeJob == nil, !queue.isEmpty else {
            detachHostContainerIfIdle()
            return
        }
        if shouldDeferForScroll {
            schedulePumpWhenIdle()
            return
        }
        idleTeardownTask?.cancel()
        idleTeardownTask = nil

        let job = queue.removeFirst()
        activeJob = job

        let safeW = max(120, min(900, job.width))
        let safeH = max(72, min(680, job.height))
        let renderSize = CGSize(width: ceil(safeW), height: ceil(safeH))
        let wv = ensureWebView(size: renderSize)

        let html = OrbitLightboxHtml.buildSvgHtml(
            svg: job.svg,
            isDark: job.isDark,
            allowZoomScroll: false
        )
        activeNavigation = wv.loadHTMLString(html, baseURL: nil)

        activeTimeoutTask?.cancel()
        activeTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.activeJob?.hashKey == job.hashKey else { return }
            self.finishActiveJob(image: nil)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url
        let isLocalBlank = (url == nil || url?.absoluteString == "about:blank")
            && navigationAction.navigationType == .other
            && (navigationAction.targetFrame?.isMainFrame ?? true)
        decisionHandler(isLocalBlank ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation, let job = activeJob else { return }
        let targetHash = job.hashKey
        let targetNavigation = navigation
        // Wait for vector paint and perform snapshot outside scroll tracking to avoid CA commit hitches.
        activeSnapshotTask?.cancel()
        activeSnapshotTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 45_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.activeNavigation === targetNavigation,
                  self.activeJob?.hashKey == targetHash else { return }
            RunLoop.main.perform(inModes: [.default]) { [weak self, weak webView] in
                MainActor.assumeIsolated {
                    guard let self,
                          let webView,
                          self.activeNavigation === targetNavigation,
                          self.activeJob?.hashKey == targetHash else { return }
                    let snapshotConfig = WKSnapshotConfiguration()
                    snapshotConfig.rect = CGRect(origin: .zero, size: webView.bounds.size)
                    snapshotConfig.afterScreenUpdates = false
                    webView.takeSnapshot(with: snapshotConfig) { [weak self] image, _ in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.activeNavigation === targetNavigation,
                                  self.activeJob?.hashKey == targetHash else { return }
                            self.finishActiveJob(image: image)
                        }
                    }
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard navigation === activeNavigation else { return }
        finishActiveJob(image: nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard navigation === activeNavigation else { return }
        finishActiveJob(image: nil)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeSnapshotTask?.cancel()
        activeSnapshotTask = nil
        activeNavigation = nil
        releaseWebView()

        if var current = activeJob, !current.retriedAfterTermination, !current.continuations.isEmpty {
            activeJob = nil
            current.retriedAfterTermination = true
            queue.insert(current, at: 0)
            schedulePumpWhenIdle()
        } else {
            finishActiveJob(image: nil)
        }
    }

    private func finishActiveJob(image: UIImage?) {
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeSnapshotTask?.cancel()
        activeSnapshotTask = nil
        activeNavigation = nil
        if image == nil {
            webView?.stopLoading()
        }
        guard let job = activeJob else {
            detachHostContainerIfIdle()
            return
        }
        activeJob = nil
        if let image {
            OrbitDiagramDiskCache.shared.storeRasterizedImage(
                image,
                hashKey: job.hashKey,
                width: job.render.width,
                height: job.render.height,
                label: job.render.diagramTypeLabel
            )
        }
        if shouldDeferForScroll {
            schedulePumpWhenIdle()
        } else {
            pumpNextIfIdle()
        }
        for continuation in job.continuations.values {
            continuation.resume(returning: image)
        }
    }
}
