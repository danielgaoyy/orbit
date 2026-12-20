import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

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
            && oldLines[m - 1 - suffixLen] == newLines[n - 1 - suffixLen]
        {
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
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else
        {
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
                    .font(.system(size: 13, design: .monospaced))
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
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                        if let key {
                            Text("\"\(key)\":")
                                .foregroundStyle(palette.fgPrimary)
                        }
                        Text(isExpanded ? "{" : "{ \(pairs.count) keys }")
                            .foregroundStyle(palette.fgMuted)
                    }
                    .font(.system(size: 13, design: .monospaced))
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
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                        if let key {
                            Text("\"\(key)\":")
                                .foregroundStyle(palette.fgPrimary)
                        }
                        Text(isExpanded ? "[" : "[ \(items.count) items ]")
                            .foregroundStyle(palette.fgMuted)
                    }
                    .font(.system(size: 13, design: .monospaced))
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
        .font(.system(size: 13, design: .monospaced))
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
        requiresWebKitFallback(sanitizedSvg: sanitizedSvg, imageSize: nsImage?.size)
    }

    static func requiresWebKitFallback(sanitizedSvg: String, imageSize: CGSize?) -> Bool {
        guard let imageSize, imageSize.width > 1, imageSize.height > 1 else {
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
