import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI
import WebKit

// MARK: - MCP App Unbound Error Classification & Revision Diff Engine

public enum OrbitMcpUnboundErrorLogic {
    public static func isUnboundServerError(_ message: String) -> Bool {
        let lower = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return lower.contains("unbound")
            || lower.contains("not bound")
            || lower.contains("no owning mcp")
            || lower.contains("owning mcp server")
            || lower.contains("no mcp server")
            || lower.contains("server not found")
            || lower.contains("server is not enabled")
    }
}

public struct OrbitArtifactDiffLine: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case unchanged
        case added
        case removed
    }

    public let id: Int
    public let kind: Kind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let text: String

    public init(
        id: Int,
        kind: Kind,
        oldLineNumber: Int?,
        newLineNumber: Int?,
        text: String
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.text = text
    }
}

public enum OrbitArtifactRevisionDiffLogic {
    public struct DiffResult: Equatable, Sendable {
        public let lines: [OrbitArtifactDiffLine]
        public let additions: Int
        public let deletions: Int
        public let truncated: Bool

        public init(lines: [OrbitArtifactDiffLine], additions: Int, deletions: Int, truncated: Bool) {
            self.lines = lines
            self.additions = additions
            self.deletions = deletions
            self.truncated = truncated
        }
    }

    /// Computes a bounded line diff (LCS when within safe matrix budget, linear fallback for huge revisions).
    public static func diff(oldText: String, newText: String, maxLinesPerSide: Int = 600) -> DiffResult {
        let oldAll = oldText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let newAll = newText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        let truncated = oldAll.count > maxLinesPerSide || newAll.count > maxLinesPerSide
        let oldLines = truncated ? Array(oldAll.prefix(maxLinesPerSide)) : oldAll
        let newLines = truncated ? Array(newAll.prefix(maxLinesPerSide)) : newAll

        let m = oldLines.count
        let n = newLines.count

        var prefixLen = 0
        while prefixLen < m && prefixLen < n && oldLines[prefixLen] == newLines[prefixLen] {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < (m - prefixLen)
                && suffixLen < (n - prefixLen)
                && oldLines[m - 1 - suffixLen] == newLines[n - 1 - suffixLen] {
            suffixLen += 1
        }

        let midOld = Array(oldLines[prefixLen..<(m - suffixLen)])
        let midNew = Array(newLines[prefixLen..<(n - suffixLen)])

        var output: [OrbitArtifactDiffLine] = []
        var nextId = 0
        var additions = 0
        var deletions = 0

        for idx in 0..<prefixLen {
            output.append(
                OrbitArtifactDiffLine(
                    id: nextId,
                    kind: .unchanged,
                    oldLineNumber: idx + 1,
                    newLineNumber: idx + 1,
                    text: oldLines[idx]
                )
            )
            nextId += 1
        }

        let mo = midOld.count
        let mn = midNew.count
        if mo == 0 && mn == 0 {
            // Identical middle region
        } else if mo * mn <= 160_000 {
            var dp = Array(repeating: Array(repeating: 0, count: mn + 1), count: mo + 1)
            if mo > 0 && mn > 0 {
                for i in stride(from: mo - 1, through: 0, by: -1) {
                    for j in stride(from: mn - 1, through: 0, by: -1) {
                        if midOld[i] == midNew[j] {
                            dp[i][j] = dp[i + 1][j + 1] + 1
                        } else {
                            dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                        }
                    }
                }
            }

            var i = 0
            var j = 0
            while i < mo || j < mn {
                if i < mo && j < mn && midOld[i] == midNew[j] {
                    output.append(
                        OrbitArtifactDiffLine(
                            id: nextId,
                            kind: .unchanged,
                            oldLineNumber: prefixLen + i + 1,
                            newLineNumber: prefixLen + j + 1,
                            text: midOld[i]
                        )
                    )
                    nextId += 1
                    i += 1
                    j += 1
                } else if j < mn && (i == mo || dp[i][j + 1] >= dp[i + 1][j]) {
                    output.append(
                        OrbitArtifactDiffLine(
                            id: nextId,
                            kind: .added,
                            oldLineNumber: nil,
                            newLineNumber: prefixLen + j + 1,
                            text: midNew[j]
                        )
                    )
                    additions += 1
                    nextId += 1
                    j += 1
                } else {
                    output.append(
                        OrbitArtifactDiffLine(
                            id: nextId,
                            kind: .removed,
                            oldLineNumber: prefixLen + i + 1,
                            newLineNumber: nil,
                            text: midOld[i]
                        )
                    )
                    deletions += 1
                    nextId += 1
                    i += 1
                }
            }
        } else {
            for i in 0..<mo {
                output.append(
                    OrbitArtifactDiffLine(
                        id: nextId,
                        kind: .removed,
                        oldLineNumber: prefixLen + i + 1,
                        newLineNumber: nil,
                        text: midOld[i]
                    )
                )
                deletions += 1
                nextId += 1
            }
            for j in 0..<mn {
                output.append(
                    OrbitArtifactDiffLine(
                        id: nextId,
                        kind: .added,
                        oldLineNumber: nil,
                        newLineNumber: prefixLen + j + 1,
                        text: midNew[j]
                    )
                )
                additions += 1
                nextId += 1
            }
        }

        for s in 0..<suffixLen {
            let oldIdx = m - suffixLen + s
            let newIdx = n - suffixLen + s
            output.append(
                OrbitArtifactDiffLine(
                    id: nextId,
                    kind: .unchanged,
                    oldLineNumber: oldIdx + 1,
                    newLineNumber: newIdx + 1,
                    text: oldLines[oldIdx]
                )
            )
            nextId += 1
        }

        return DiffResult(lines: output, additions: additions, deletions: deletions, truncated: truncated)
    }
}

// MARK: - CSV Parser & Structured JSON / CSV Artifact Renderers

public enum OrbitArtifactCsvParserLogic {
    public static func parseRows(rawCsv: String, delimiter: Character, maxRows: Int = 250) -> [[String]] {
        let lines = rawCsv
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .prefix(maxRows)
        return lines.map { parseCsvRow(String($0), delimiter: delimiter) }
    }

    public static func parseCsvRow(_ line: String, delimiter: Character) -> [String] {
        var result: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\"" {
                if inQuotes && i + 1 < chars.count && chars[i + 1] == "\"" {
                    field.append("\"")
                    i += 1
                } else {
                    inQuotes.toggle()
                }
            } else if c == delimiter && !inQuotes {
                result.append(field)
                field = ""
            } else {
                field.append(c)
            }
            i += 1
        }
        result.append(field)
        return result
    }
}

indirect enum OrbitJsonTreeValue: Sendable {
    case object([(String, OrbitJsonTreeValue)])
    case array([OrbitJsonTreeValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    static func parse(_ raw: String) -> OrbitJsonTreeValue? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return convert(obj, depth: 0)
    }

    private static func convert(_ raw: Any, depth: Int) -> OrbitJsonTreeValue {
        guard depth < 12 else { return .string("…") }
        if raw is NSNull { return .null }
        if let dict = raw as? [String: Any] {
            let sorted = dict.keys.sorted().map { ($0, convert(dict[$0] ?? NSNull(), depth: depth + 1)) }
            return .object(sorted)
        }
        if let arr = raw as? [Any] {
            return .array(arr.prefix(200).map { convert($0, depth: depth + 1) })
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            return .number(num.stringValue)
        }
        if let str = raw as? String {
            return .string(str)
        }
        return .string(String(describing: raw))
    }
}

struct OrbitArtifactJsonTreeView: View {
    let rawJson: String
    let cacheKey: String
    let palette: OrbitPalette

    @State private var parsedRoot: OrbitJsonTreeValue? = nil
    @State private var lastParsedKey: String = ""

    var body: some View {
        ScrollView {
            if let root = parsedRoot {
                OrbitJsonTreeNodeRow(key: nil, value: root, palette: palette, depth: 0)
                    .padding(12)
            } else {
                Text(rawJson)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .background(palette.code)
        .task(id: cacheKey) {
            guard cacheKey != lastParsedKey else { return }
            let raw = rawJson
            let parsed = await Task.detached(priority: .userInitiated) {
                OrbitJsonTreeValue.parse(raw)
            }.value
            guard !Task.isCancelled else { return }
            parsedRoot = parsed
            lastParsedKey = cacheKey
        }
    }
}

private struct OrbitJsonTreeNodeRow: View {
    let key: String?
    let value: OrbitJsonTreeValue
    let palette: OrbitPalette
    let depth: Int
    @State private var isExpanded: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            switch value {
            case let .object(pairs):
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                        if let key {
                            Text("\"\(key)\":")
                                .foregroundStyle(palette.fgPrimary)
                        }
                        Text(isExpanded ? "{" : "{ \(pairs.count) keys }")
                            .foregroundStyle(palette.fgMuted)
                    }
                    .font(.system(size: 12, design: .monospaced))
                }
                .buttonStyle(.plain)
                if isExpanded {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                            OrbitJsonTreeNodeRow(key: pair.0, value: pair.1, palette: palette, depth: depth + 1)
                        }
                    }
                    .padding(.leading, 14)
                }

            case let .array(items):
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                        if let key {
                            Text("\"\(key)\":")
                                .foregroundStyle(palette.fgPrimary)
                        }
                        Text(isExpanded ? "[" : "[ \(items.count) items ]")
                            .foregroundStyle(palette.fgMuted)
                    }
                    .font(.system(size: 12, design: .monospaced))
                }
                .buttonStyle(.plain)
                if isExpanded {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                            OrbitJsonTreeNodeRow(key: "[\(idx)]", value: item, palette: palette, depth: depth + 1)
                        }
                    }
                    .padding(.leading, 14)
                }

            case let .string(str):
                leafRow(valueText: "\"\(str)\"", color: palette.fgSecondary)
            case let .number(num):
                leafRow(valueText: num, color: palette.fgPrimary)
            case let .bool(flag):
                leafRow(valueText: flag ? "true" : "false", color: palette.fgPrimary)
            case .null:
                leafRow(valueText: "null", color: palette.fgFaint)
            }
        }
    }

    @ViewBuilder
    private func leafRow(valueText: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 5) {
            if let key {
                Text("\"\(key)\":")
                    .foregroundStyle(palette.fgMuted)
            }
            Text(valueText)
                .foregroundStyle(color)
                .textSelection(.enabled)
        }
        .font(.system(size: 12, design: .monospaced))
    }
}

struct OrbitArtifactCsvTableView: View {
    let rawCsv: String
    let cacheKey: String
    let delimiter: Character
    let palette: OrbitPalette

    @State private var cachedRows: [[String]] = []
    @State private var lastParsedKey: String = ""

    var body: some View {
        let rows = cachedRows
        ScrollView([.vertical, .horizontal]) {
            if let header = rows.first {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(Array(header.enumerated()), id: \.offset) { _, col in
                            Text(col)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minWidth: 110, alignment: .leading)
                        }
                    }
                    .background(palette.drawer)
                    OrbitMacHairline()

                    ForEach(Array(rows.dropFirst().enumerated()), id: \.offset) { rIdx, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(cell)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .frame(minWidth: 110, alignment: .leading)
                            }
                        }
                        .background(rIdx.isMultiple(of: 2) ? palette.canvas : palette.elevated.opacity(0.6))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(12)
            }
        }
        .background(palette.canvas)
        .task(id: "\(cacheKey)::\(delimiter)") {
            let fullKey = "\(cacheKey)::\(delimiter)"
            guard fullKey != lastParsedKey else { return }
            let raw = rawCsv
            let sep = delimiter
            let parsed: [[String]] = await Task.detached(priority: .userInitiated) {
                OrbitArtifactCsvParserLogic.parseRows(rawCsv: raw, delimiter: sep)
            }.value
            guard !Task.isCancelled else { return }
            cachedRows = parsed
            lastParsedKey = fullKey
        }
    }
}

// MARK: - Safe SVG Sanitization & WebKit Fallback Helper

enum OrbitSafeSvgRenderingLogic {
    private static let scriptStripRegex = try? NSRegularExpression(
        pattern: #"<script\b[^>]*>[\s\S]*?</script>"#,
        options: [.caseInsensitive]
    )

    private static let inlineEventHandlerRegex = try? NSRegularExpression(
        pattern: #"\son[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)"#,
        options: [.caseInsensitive]
    )

    private static let javascriptHrefRegex = try? NSRegularExpression(
        pattern: #"(?:xlink:)?href\s*=\s*(?:"\s*javascript:[^"]*"|'\s*javascript:[^']*')"#,
        options: [.caseInsensitive]
    )

    static func sanitizeSvgMarkup(_ rawSvg: String) -> String {
        var safe = rawSvg
        if let regex = scriptStripRegex {
            let range = NSRange(safe.startIndex..<safe.endIndex, in: safe)
            safe = regex.stringByReplacingMatches(in: safe, options: [], range: range, withTemplate: "")
        }
        if let regex = inlineEventHandlerRegex {
            let range = NSRange(safe.startIndex..<safe.endIndex, in: safe)
            safe = regex.stringByReplacingMatches(in: safe, options: [], range: range, withTemplate: "")
        }
        if let regex = javascriptHrefRegex {
            let range = NSRange(safe.startIndex..<safe.endIndex, in: safe)
            safe = regex.stringByReplacingMatches(in: safe, options: [], range: range, withTemplate: "")
        }
        return safe
    }

    static func requiresWebKitFallback(sanitizedSvg: String, nsImage: NSImage?) -> Bool {
        guard let nsImage, nsImage.size.width > 1, nsImage.size.height > 1 else {
            return true
        }
        let lower = sanitizedSvg.lowercased()
        let cssOrModernMarkers = [
            "<style",
            "style=",
            "class=",
            "currentcolor",
            "var(--",
            "<foreignobject",
            "@media",
            "@keyframes",
            "<filter",
            "<lineargradient",
            "<radialgradient",
            "<clippath",
            "<mask",
            "<symbol",
            "<use",
        ]
        return cssOrModernMarkers.contains(where: { lower.contains($0) })
    }

    static func buildZoomedSvgDocument(sanitizedSvg: String, zoom: CGFloat, isDark: Bool) -> String {
        let clampedZoom = min(4.0, max(0.25, zoom))
        let pct = Int((clampedZoom * 100).rounded())
        let fg = isDark ? "#e4e4e7" : "#18181b"
        return """
        <style>
          html, body {
            width: 100%;
            min-height: 100vh;
            margin: 0;
            padding: 0;
            overflow: auto;
          }
          .orbit-svg-stage {
            display: flex;
            align-items: center;
            justify-content: center;
            min-height: 100vh;
            padding: 24px;
            box-sizing: border-box;
            color: \(fg);
          }
          .orbit-svg-inner {
            zoom: \(pct)%;
            display: inline-flex;
            align-items: center;
            justify-content: center;
          }
          .orbit-svg-inner svg {
            max-width: 100%;
            height: auto;
          }
        </style>
        <div class="orbit-svg-stage">
          <div class="orbit-svg-inner">\(sanitizedSvg)</div>
        </div>
        """
    }
}

// MARK: - Fast Read-Only AppKit Text View for Large Artifacts

struct OrbitReadOnlyArtifactTextView: NSViewRepresentable {
    let content: String
    let contentKey: String
    let palette: OrbitPalette
    let fontSize: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true

        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = true
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainerInset = NSSize(width: 12, height: 12)
        scroll.documentView = tv

        apply(to: tv, scrollView: scroll, coordinator: context.coordinator)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView else { return }
        apply(to: tv, scrollView: scroll, coordinator: context.coordinator)
    }

    private func apply(to tv: NSTextView, scrollView: NSScrollView, coordinator: Coordinator) {
        if coordinator.lastPalette != palette {
            coordinator.lastPalette = palette
            let bg = NSColor(palette.code)
            let fg = NSColor(palette.fgPrimary)
            scrollView.backgroundColor = bg
            tv.backgroundColor = bg
            tv.textColor = fg
        }
        if abs(coordinator.lastFontSize - fontSize) > 0.01 {
            coordinator.lastFontSize = fontSize
            tv.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
        if coordinator.lastContentKey != contentKey {
            coordinator.lastContentKey = contentKey
            tv.string = content
            scrollView.contentView.setBoundsOrigin(.zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    @MainActor
    final class Coordinator {
        var lastContentKey: String = ""
        var lastPalette: OrbitPalette? = nil
        var lastFontSize: CGFloat = 0
    }
}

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
                  let method = dict["method"] as? String else {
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
                      OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else {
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
                      !name.isEmpty else {
                    sendRpcError(rawId: rawId, code: -32602, message: "tools/call requires tool name")
                    return
                }
                let argsObj = params["arguments"] ?? [:]
                guard JSONSerialization.isValidJSONObject(argsObj),
                      let argsData = try? JSONSerialization.data(withJSONObject: argsObj, options: [.prettyPrinted, .sortedKeys]),
                      argsData.count <= Self.maxArgsBytes,
                      let argsJson = String(data: argsData, encoding: .utf8) else {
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
                      !uri.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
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
                       let obj = try? JSONSerialization.jsonObject(with: data) {
                        if let dict = obj as? [String: Any],
                           let errMsg = dict["error"] as? String,
                           OrbitMcpUnboundErrorLogic.isUnboundServerError(errMsg) {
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
                       let obj = try? JSONSerialization.jsonObject(with: data) {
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
                  let json = String(data: data, encoding: .utf8) else {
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
