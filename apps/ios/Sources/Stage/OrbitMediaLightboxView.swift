import SwiftUI
import UIKit
import WebKit

// MARK: - Unified Lightbox HTML & Fullscreen View (Diagrams & Complex LaTeX, H-18)

enum OrbitLightboxContent: Identifiable, Equatable {
    case diagram(title: String, svg: String, rawCode: String)
    case math(title: String, tex: String, mathMl: String?)

    var id: String {
        switch self {
        case let .diagram(title, _, rawCode):
            return "diagram:\(title):\(rawCode.hashValue)"
        case let .math(title, tex, _):
            return "math:\(title):\(tex.hashValue)"
        }
    }

    var title: String {
        switch self {
        case let .diagram(title, _, _): return title
        case let .math(title, _, _): return title
        }
    }

    var copyableSource: String {
        switch self {
        case let .diagram(_, _, rawCode): return rawCode
        case let .math(_, tex, _): return tex
        }
    }
}

enum OrbitLightboxHtml {
    private static let strictCspMeta =
        "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:;\">"

    private static let unsafeMathMlPattern = try? NSRegularExpression(
        pattern: #"(?:<\s*(?:script|iframe|object|embed|foreignobject|link|meta|base|form|style|svg)\b|\s+on[a-z]+\s*=|\b(?:javascript|vbscript)\s*:|\bdata\s*:\s*text/html|\b(?:xlink:)?href\s*=\s*["']\s*(?!#))"#,
        options: .caseInsensitive
    )

    private static func coolSlateHex(for color: Color, fallback: String) -> String {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return fallback
        }
        return String(
            format: "#%02X%02X%02X",
            Int((min(max(r, 0), 1) * 255).rounded()),
            Int((min(max(g, 0), 1) * 255).rounded()),
            Int((min(max(b, 0), 1) * 255).rounded())
        )
    }

    static func sanitizedMathMl(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let openRange = trimmed.range(of: "<math", options: .caseInsensitive),
              let closeRange = trimmed.range(of: "</math>", options: [.caseInsensitive, .backwards]),
              openRange.lowerBound < closeRange.lowerBound else {
            return nil
        }
        let candidate = String(trimmed[openRange.lowerBound..<closeRange.upperBound])
        let fullRange = NSRange(candidate.startIndex..., in: candidate)
        if let pattern = unsafeMathMlPattern, pattern.firstMatch(in: candidate, range: fullRange) != nil {
            return nil
        }
        return candidate
    }

    static func buildSvgHtml(
        svg: String,
        isDark: Bool,
        allowZoomScroll: Bool,
        palette: OrbitPalette? = nil
    ) -> String {
        let defaultFg = isDark ? "#F1F2F7" : "#14161D"
        let fgHex = palette.map { coolSlateHex(for: $0.fgPrimary, fallback: defaultFg) } ?? defaultFg
        let viewportMeta = allowZoomScroll
            ? "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes\">"
            : "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no\">"
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        \(strictCspMeta)
        \(viewportMeta)
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: transparent;
            color: \(fgHex);
            overflow: \(allowZoomScroll ? "auto" : "hidden");
            -webkit-text-size-adjust: 100%;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
          }
          .wrap {
            width: 100%;
            min-height: 100%;
            display: flex;
            align-items: center;
            justify-content: center;
            box-sizing: border-box;
            padding: \(allowZoomScroll ? "18px" : "8px");
          }
          svg {
            display: block;
            max-width: 100%;
            max-height: 100%;
            width: auto;
            height: auto;
          }
        </style>
        </head>
        <body><div class="wrap">\(svg)</div></body>
        </html>
        """
    }

    static func buildMathHtml(
        tex: String,
        mathMl: String?,
        isDark: Bool,
        palette: OrbitPalette? = nil
    ) -> String {
        let defaultFg = isDark ? "#F1F2F7" : "#14161D"
        let defaultMuted = isDark ? "#83889C" : "#6E7487"
        let fgHex = palette.map { coolSlateHex(for: $0.fgPrimary, fallback: defaultFg) } ?? defaultFg
        let mutedHex = palette.map { coolSlateHex(for: $0.fgMuted, fallback: defaultMuted) } ?? defaultMuted
        let borderHex = isDark ? "rgba(241,242,247,0.12)" : "rgba(20,22,29,0.08)"
        let cardBg = isDark ? "rgba(241,242,247,0.04)" : "rgba(20,22,29,0.03)"
        let escapedTex = escapeHtml(tex)
        let formattedUnicode = escapeHtml(OrbitMathFormatter.format(tex))

        let bodyFragment: String
        if let safeMathMl = sanitizedMathMl(mathMl) {
            bodyFragment = """
            <div class="formula-mathml">\(safeMathMl)</div>
            <pre class="tex-source">\(escapedTex)</pre>
            """
        } else {
            bodyFragment = """
            <div class="formula-unicode">\(formattedUnicode)</div>
            <pre class="tex-source">\(escapedTex)</pre>
            """
        }

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        \(strictCspMeta)
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            min-height: 100%;
            background: transparent;
            color: \(fgHex);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
          }
          .wrap {
            box-sizing: border-box;
            min-height: 100vh;
            padding: 24px 20px;
            display: flex;
            flex-direction: column;
            align-items: center;
            justify-content: center;
            gap: 20px;
          }
          .formula-mathml {
            font-size: 24px;
            line-height: 1.5;
            max-width: 100%;
            overflow-x: auto;
            padding: 16px;
          }
          .formula-unicode {
            font-family: Georgia, "Times New Roman", serif;
            font-style: italic;
            font-size: 22px;
            line-height: 1.6;
            text-align: center;
            max-width: 100%;
            overflow-x: auto;
            white-space: pre-wrap;
            word-break: break-word;
            padding: 14px 18px;
          }
          .tex-source {
            margin: 0;
            width: 100%;
            max-width: 640px;
            box-sizing: border-box;
            padding: 12px 14px;
            border-radius: 10px;
            border: 0.5px solid \(borderHex);
            background: \(cardBg);
            color: \(mutedHex);
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 12px;
            line-height: 1.55;
            white-space: pre-wrap;
            word-break: break-word;
          }
        </style>
        </head>
        <body><div class="wrap">\(bodyFragment)</div></body>
        </html>
        """
    }

    private static func escapeHtml(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Interactive pinch-to-zoom WKWebView used ONLY inside fullscreen `OrbitMediaLightboxView`
/// (NEVER embedded inside Stage list cells).
private struct OrbitLightboxWebCanvas: UIViewRepresentable {
    private static let sharedConfiguration: WKWebViewConfiguration = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        return config
    }()

    let html: String
    let isDark: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: Self.sharedConfiguration)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = true
        web.scrollView.bouncesZoom = true
        web.scrollView.minimumZoomScale = 1.0
        web.scrollView.maximumZoomScale = 5.0
        web.scrollView.showsVerticalScrollIndicator = false
        web.scrollView.showsHorizontalScrollIndicator = true
        web.navigationDelegate = context.coordinator
        syncHtml(web: web, coordinator: context.coordinator)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        syncHtml(web: uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.navigationDelegate = nil
        uiView.stopLoading()
        uiView.loadHTMLString("", baseURL: nil)
    }

    private func syncHtml(web: WKWebView, coordinator: Coordinator) {
        guard coordinator.lastHtml != html || coordinator.lastIsDark != isDark else { return }
        coordinator.lastHtml = html
        coordinator.lastIsDark = isDark
        coordinator.didReloadAfterTermination = false
        web.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHtml: String?
        var lastIsDark: Bool?
        var didReloadAfterTermination = false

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

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !didReloadAfterTermination, let html = lastHtml else { return }
            didReloadAfterTermination = true
            webView.loadHTMLString(html, baseURL: nil)
        }
    }
}

/// Unified fullscreen lightbox shared by Mermaid/Graphviz/SVG diagrams and complex LaTeX formulas.
struct OrbitMediaLightboxView: View {
    let content: OrbitLightboxContent
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied: Bool = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    private var renderedHtml: String {
        switch content {
        case let .diagram(_, svg, _):
            return OrbitLightboxHtml.buildSvgHtml(
                svg: svg,
                isDark: palette.isDark,
                allowZoomScroll: true,
                palette: palette
            )
        case let .math(_, tex, mathMl):
            return OrbitLightboxHtml.buildMathHtml(
                tex: tex,
                mathMl: mathMl,
                isDark: palette.isDark,
                palette: palette
            )
        }
    }

    var body: some View {
        let strokeWidth = 1.0 / max(displayScale, 1.0)
        NavigationStack {
            ZStack(alignment: .top) {
                OrbitLightboxWebCanvas(html: renderedHtml, isDark: palette.isDark)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.canvas.ignoresSafeArea())

                if copied {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(palette.direct)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Copied source"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.xs + 2)
                    .background(palette.elevated, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            palette.isDark ? palette.borderDefault : palette.hairline,
                            lineWidth: strokeWidth
                        )
                    )
                    .padding(.top, OrbitSpacing.md)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .navigationTitle(content.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(OrbitL10n.tr("Done")) {
                        onDismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        copySource()
                    } label: {
                        Label(
                            copied ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Source"),
                            systemImage: copied ? "checkmark" : "square.on.square"
                        )
                        .orbitSymbolReplaceTransition()
                    }
                }
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func copySource() {
        UIPasteboard.general.string = content.copyableSource
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
            copyResetTask = nil
        }
    }
}
