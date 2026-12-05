import SwiftUI
import UIKit

// MARK: - Thread-Safe LRU Styled Text Cache (H-21)

/// Thread-safe `NSCache`-backed cache for pre-styled `NSAttributedString` prose/code
/// and SwiftUI `AttributedString` table cells, keyed by `(rowKey, blockVersion, headingLevel, isDark)`
/// so virtualized Stage cell reuse performs zero redundant Markdown styling work.
final class OrbitStyledTextCache: @unchecked Sendable {
    static let shared = OrbitStyledTextCache()

    private final class SwiftAttributedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private let attributedStrings: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 2048
        return cache
    }()

    private let swiftAttributedStrings: NSCache<NSString, SwiftAttributedBox> = {
        let cache = NSCache<NSString, SwiftAttributedBox>()
        cache.countLimit = 1024
        return cache
    }()

    struct MeasurementKey: Hashable {
        // NSAttributedString equality compares runs, including fonts and paragraph styles.
        let text: NSAttributedString
        let width: CGFloat?
        let maxLines: Int
        let stretchesToWidth: Bool
        let contentSizeCategory: UIContentSizeCategory
        let layoutDirection: UIUserInterfaceLayoutDirection
    }

    private final class MeasurementCacheKey: NSObject {
        let value: MeasurementKey

        init(_ value: MeasurementKey) {
            self.value = value
        }

        override var hash: Int { value.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? MeasurementCacheKey else { return false }
            return value == other.value
        }
    }

    private let textMeasurements: NSCache<MeasurementCacheKey, NSValue> = {
        let cache = NSCache<MeasurementCacheKey, NSValue>()
        cache.countLimit = 4096
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private let colorLock = NSLock()
    private var hexColorMap: [String: Color] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.evictAll()
        }
    }

    func evictAll() {
        attributedStrings.removeAllObjects()
        swiftAttributedStrings.removeAllObjects()
        textMeasurements.removeAllObjects()
        colorLock.lock()
        hexColorMap.removeAll(keepingCapacity: false)
        colorLock.unlock()
    }

    static func proseKey(
        rowKey: String,
        blockVersion: String,
        headingLevel: UInt8,
        isDark: Bool
    ) -> String {
        "p|\(rowKey)|\(blockVersion)|h\(headingLevel)|\(isDark ? 1 : 0)"
    }

    static func codeKey(
        rowKey: String,
        blockVersion: String,
        showLineNumbers: Bool,
        visibleLineCount: Int,
        isDark: Bool
    ) -> String {
        "c|\(rowKey)|\(blockVersion)|ln\(showLineNumbers ? 1 : 0)|v\(visibleLineCount)|\(isDark ? 1 : 0)"
    }

    func styledProse(
        rowKey: String,
        blockVersion: String,
        headingLevel: UInt8,
        isDark: Bool,
        build: () -> NSAttributedString
    ) -> NSAttributedString {
        let key = Self.proseKey(
            rowKey: rowKey,
            blockVersion: blockVersion,
            headingLevel: headingLevel,
            isDark: isDark
        )
        return attributedString(forKey: key, build: build)
    }

    func styledCode(
        rowKey: String,
        blockVersion: String,
        showLineNumbers: Bool,
        visibleLineCount: Int,
        isDark: Bool,
        build: () -> NSAttributedString
    ) -> NSAttributedString {
        let key = Self.codeKey(
            rowKey: rowKey,
            blockVersion: blockVersion,
            showLineNumbers: showLineNumbers,
            visibleLineCount: visibleLineCount,
            isDark: isDark
        )
        return attributedString(forKey: key, build: build)
    }

    func attributedString(forKey key: String, build: () -> NSAttributedString) -> NSAttributedString {
        let nsKey = key as NSString
        if let hit = attributedStrings.object(forKey: nsKey) {
            return hit
        }
        let built = build()
        attributedStrings.setObject(built, forKey: nsKey)
        return built
    }

    func swiftAttributedString(forKey key: String, build: () -> AttributedString) -> AttributedString {
        let nsKey = key as NSString
        if let hit = swiftAttributedStrings.object(forKey: nsKey) {
            return hit.value
        }
        let built = build()
        swiftAttributedStrings.setObject(SwiftAttributedBox(built), forKey: nsKey)
        return built
    }

    func measuredSize(forKey key: MeasurementKey, build: () -> CGSize) -> CGSize {
        let nsKey = MeasurementCacheKey(key)
        if let hit = textMeasurements.object(forKey: nsKey) {
            return hit.cgSizeValue
        }
        let size = build()
        textMeasurements.setObject(NSValue(cgSize: size), forKey: nsKey, cost: max(1, key.text.length * 2))
        return size
    }

    func cachedColor(hex: String, isDark: Bool, fallback: Color) -> Color {
        let key = "\(isDark ? "d" : "l"):\(hex)"
        colorLock.lock()
        if let hit = hexColorMap[key] {
            colorLock.unlock()
            return hit
        }
        colorLock.unlock()

        let resolved: Color
        if !isDark {
            let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            var rgb: UInt64 = 0
            Scanner(string: clean).scanHexInt64(&rgb)
            let r = Double((rgb >> 16) & 0xFF) / 255.0
            let g = Double((rgb >> 8) & 0xFF) / 255.0
            let b = Double(rgb & 0xFF) / 255.0
            let luminance = 0.299 * r + 0.587 * g + 0.114 * b
            resolved = luminance > 0.78 ? fallback : Color(red: r * 0.72, green: g * 0.72, blue: b * 0.72)
        } else {
            resolved = Color(hex: hex)
        }

        colorLock.lock()
        if hexColorMap.count > 256 {
            hexColorMap.removeAll(keepingCapacity: true)
        }
        hexColorMap[key] = resolved
        colorLock.unlock()
        return resolved
    }
}

// MARK: - Stage File & Editor Link Logic (H-14 Parity)

enum OrbitStageLinkAction: Equatable {
    case openFile(OrbitPathLogic.FileTarget)
    case openExternalWeb(URL)
    case openMailto(URL)
    case openMathLightbox(title: String, tex: String, mathMl: String?)
    case blocked
    case ignored
}

enum OrbitStageLinkLogic {
    private static let disallowedSchemes: [String] = [
        "javascript:",
        "data:",
        "vbscript:",
        "blob:",
        "about:",
        "intent:",
        "content:",
        "android.resource:",
        "android-app:"
    ]

    private static let editorFilePrefixes: [String] = [
        "vscode://file/",
        "vscode-insiders://file/",
        "cursor://file/",
        "zed://file/"
    ]

    private static let editorDirectPrefixes: [String] = [
        "vscode://",
        "vscode-insiders://",
        "cursor://",
        "zed://"
    ]

    /// Safely encodes any raw Markdown link href (including relative workspace paths,
    /// spaces, `#L12-L40`, `:12:5`, and editor URLs) into a `URL` suitable for
    /// `NSAttributedString.Key.link` / `AttributedString.link`. Returns `nil` for disallowed schemes.
    static func encodeLinkAttributeURL(rawUrl: String) -> URL? {
        let trimmed = stripLeadingControlChars(rawUrl)
        guard !trimmed.isEmpty else { return nil }
        if isDisallowedScheme(trimmed) {
            return nil
        }
        if let direct = URL(string: trimmed),
           let scheme = direct.scheme?.lowercased(),
           (["http", "https", "mailto", "file", "vscode", "vscode-insiders", "cursor", "zed"].contains(scheme)
               || OrbitExternalLinkLogic.isSafeNonWebSchemeLink(trimmed)) {
            return direct
        }
        // Wrap arbitrary relative/local paths or unescaped editor URLs so neither
        // UITextView nor SwiftUI Text drops them or mangles `#L12-L40` / `:12:5`.
        let encoded = Data(trimmed.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "orbit-link://open?raw=\(encoded)")
    }

    static func encodeMathLightboxURL(tex: String, mathMl: String?) -> URL? {
        let texB64 = Data(tex.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var urlStr = "orbit-math://open?tex=\(texB64)"
        if let mathMl, !mathMl.isEmpty {
            let mlB64 = Data(mathMl.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            urlStr += "&ml=\(mlB64)"
        }
        return URL(string: urlStr)
    }

    static func isDisallowedScheme(_ raw: String) -> Bool {
        let normalized = stripLeadingControlChars(raw).lowercased()
        return disallowedSchemes.contains { normalized.hasPrefix($0) }
    }

    static func parse(url: URL, workspaceCwd: String? = nil) -> OrbitStageLinkAction {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "orbit-math" {
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let texEncoded = comps.queryItems?.first(where: { $0.name == "tex" })?.value,
               let tex = decodeBase64Url(texEncoded), !tex.isEmpty {
                let mlEncoded = comps.queryItems?.first(where: { $0.name == "ml" })?.value
                let mathMl = mlEncoded.flatMap(decodeBase64Url)
                return .openMathLightbox(title: OrbitL10n.tr("Math Formula"), tex: tex, mathMl: mathMl)
            }
            return .ignored
        }
        if scheme == "orbit-link" {
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let rawEncoded = comps.queryItems?.first(where: { $0.name == "raw" })?.value,
               let raw = decodeBase64Url(rawEncoded) {
                return parse(rawLink: raw, workspaceCwd: workspaceCwd)
            }
            return .ignored
        }
        return parse(rawLink: url.absoluteString, workspaceCwd: workspaceCwd)
    }

    static func parse(rawLink: String, workspaceCwd: String? = nil) -> OrbitStageLinkAction {
        let trimmed = stripLeadingControlChars(rawLink)
        guard !trimmed.isEmpty else { return .ignored }

        // 1. Strict dangerous scheme rejection
        if isDisallowedScheme(trimmed) {
            return .blocked
        }

        let lower = trimmed.lowercased()

        // 2. Pure in-document fragment (`#section`)
        if trimmed.hasPrefix("#") {
            return .ignored
        }

        // 3. External web links
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: trimmed) {
                return .openExternalWeb(url)
            }
            return .ignored
        }

        // 4. Mailto links
        if lower.hasPrefix("mailto:") {
            if let url = URL(string: trimmed) {
                return .openMailto(url)
            }
            return .ignored
        }

        // 5. Editor & `file://` deep links (`vscode://file/`, `vscode-insiders://`, `cursor://file/`, `zed://file/`, `file://`)
        if lower.hasPrefix("file://") {
            let stripped = extractFileUrlBody(trimmed)
            if let target = parseFilePathAndLocation(stripped, workspaceCwd: workspaceCwd) {
                return .openFile(target)
            }
            return .ignored
        }

        for prefix in editorFilePrefixes {
            if lower.hasPrefix(prefix) {
                let rest = String(trimmed.dropFirst(prefix.count))
                let decoded = rest.removingPercentEncoding ?? rest
                let normalized = ensureLeadingSlashIfUnixAbsolute(decoded)
                if let target = parseFilePathAndLocation(normalized, workspaceCwd: workspaceCwd) {
                    return .openFile(target)
                }
                return .ignored
            }
        }

        for prefix in editorDirectPrefixes {
            if lower.hasPrefix(prefix) {
                var rest = String(trimmed.dropFirst(prefix.count))
                if rest.lowercased().hasPrefix("file/") {
                    rest = String(rest.dropFirst("file/".count))
                } else if rest.lowercased().hasPrefix("/file/") {
                    rest = String(rest.dropFirst("/file/".count))
                }
                let decoded = rest.removingPercentEncoding ?? rest
                let normalized = ensureLeadingSlashIfUnixAbsolute(decoded)
                if let target = parseFilePathAndLocation(normalized, workspaceCwd: workspaceCwd) {
                    return .openFile(target)
                }
                return .ignored
            }
        }

        // 6. Safe non-web URI schemes (`tel:`, `sms:`, custom `app://...`) route to the OS,
        // while keeping Windows drive letters (`C:\...`) and `path:12` colon suffixes as file links.
        if OrbitExternalLinkLogic.isSafeNonWebSchemeLink(trimmed) {
            if let url = URL(string: trimmed) {
                return .openExternalWeb(url)
            }
            return .ignored
        }
        if hasUnrecognizedScheme(trimmed) {
            return .ignored
        }

        // 7. Bare absolute or workspace-relative file paths (`src/foo.rs#L12-L40`, `foo.swift:12:5`, `./README.md#12`)
        let decoded = trimmed.removingPercentEncoding ?? trimmed
        if looksLikeFilePath(decoded), let target = parseFilePathAndLocation(decoded, workspaceCwd: workspaceCwd) {
            return .openFile(target)
        }

        // Fallback to existing core link logic
        switch OrbitMarkdownLinkLogic.parseLink(trimmed, workspaceCwd: workspaceCwd) {
        case let .filePath(target):
            return .openFile(target)
        case let .externalWeb(url):
            return .openExternalWeb(url)
        case let .mailto(url):
            return .openMailto(url)
        case .anchor, .unknown:
            return .ignored
        }
    }

    /// Parses `#L12-L40`, `#L12-40`, `#L12C5`, `#L12`, `#12-40`, `#12`, `:12-20`, `:12:5`, `:12`
    /// and resolves relative to `workspaceCwd` when applicable.
    static func parseFilePathAndLocation(_ rawInput: String, workspaceCwd: String? = nil) -> OrbitPathLogic.FileTarget? {
        var working = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        // Drop query string if present (unless part of filename)
        if let qIdx = working.firstIndex(of: "?"), !working.contains("#") {
            working = String(working[..<qIdx])
        }

        var line: Int? = nil
        var endLine: Int? = nil

        // Fragment-based locations: `#L12-L40`, `#L12-40`, `#L12C5`, `#L12`, `#12-40`, `#12`
        if let hashIdx = working.lastIndex(of: "#") {
            let fragment = String(working[working.index(after: hashIdx)...])
            let base = String(working[..<hashIdx])
            let parsed = parseLineFragment(fragment)
            if parsed.line != nil {
                line = parsed.line
                endLine = parsed.endLine
                working = base
            }
        }

        // Colon-based locations: `:12-20`, `:12:5`, `:12`
        if line == nil {
            let parsed = stripTrailingColonLocation(working)
            if parsed.line != nil {
                working = parsed.path
                line = parsed.line
                endLine = parsed.endLine
            }
        }

        working = working.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        // Normalize leading `./`
        while working.hasPrefix("./") {
            working = String(working.dropFirst(2))
        }

        // Strip workspaceCwd prefix if matching so workspace file viewer resolves cleanly
        if let cwd = workspaceCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let cleanCwd = cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
            if working.hasPrefix(cleanCwd + "/") {
                working = String(working.dropFirst(cleanCwd.count + 1))
            }
        }

        guard !working.isEmpty else { return nil }
        return OrbitPathLogic.FileTarget(path: working, line: line, endLine: endLine)
    }

    private static func parseLineFragment(_ fragment: String) -> (line: Int?, endLine: Int?) {
        let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil) }

        // Strip optional leading `L` / `l`
        let upper = trimmed.uppercased()
        let cleaned = upper.hasPrefix("L") ? String(upper.dropFirst()) : upper

        // Handle range `12-L40`, `12-40`, `12C5-L40C2`
        if let dashIdx = cleaned.firstIndex(of: "-") {
            let leftPart = String(cleaned[..<dashIdx])
            var rightPart = String(cleaned[cleaned.index(after: dashIdx)...])
            if rightPart.hasPrefix("L") {
                rightPart = String(rightPart.dropFirst())
            }
            let startNum = leadingPositiveInt(leftPart)
            let endNum = leadingPositiveInt(rightPart)
            if let startNum {
                return (startNum, endNum)
            }
            return (nil, nil)
        }

        // Handle `12C5` or `12:5` or `12`
        if let num = leadingPositiveInt(cleaned) {
            return (num, nil)
        }
        return (nil, nil)
    }

    private static func leadingPositiveInt(_ raw: String) -> Int? {
        var digits = ""
        for ch in raw {
            if ch.isNumber {
                digits.append(ch)
            } else if ch == "C" || ch == ":" {
                break
            } else {
                return nil
            }
        }
        guard !digits.isEmpty, let value = Int(digits), value > 0 else { return nil }
        return value
    }

    private static func stripTrailingColonLocation(_ path: String) -> (path: String, line: Int?, endLine: Int?) {
        // Handle `:12-20` at end
        if let lastColon = path.lastIndex(of: ":") {
            let suffix = String(path[path.index(after: lastColon)...])
            let base = String(path[..<lastColon])
            if !base.isEmpty && base.count > 1 {
                if let dashIdx = suffix.firstIndex(of: "-") {
                    let s1 = String(suffix[..<dashIdx])
                    let s2 = String(suffix[suffix.index(after: dashIdx)...])
                    if let l1 = Int(s1), l1 > 0, let l2 = Int(s2), l2 > 0 {
                        return (base, l1, l2)
                    }
                }
                if let lastNum = Int(suffix), lastNum > 0 {
                    // Check for `:line:col`
                    if let prevColon = base.lastIndex(of: ":") {
                        let prevSuffix = String(base[base.index(after: prevColon)...])
                        let prevBase = String(base[..<prevColon])
                        if !prevBase.isEmpty && prevBase.count > 1, let lineNum = Int(prevSuffix), lineNum > 0 {
                            return (prevBase, lineNum, nil)
                        }
                    }
                    return (base, lastNum, nil)
                }
            }
        }
        return (path, nil, nil)
    }

    private static func extractFileUrlBody(_ raw: String) -> String {
        if let url = URL(string: raw), url.isFileURL {
            let p = url.path
            if let frag = url.fragment, !frag.isEmpty {
                return "\(p)#\(frag)"
            }
            return p
        }
        var rest = String(raw.dropFirst("file://".count))
        if rest.lowercased().hasPrefix("localhost/") {
            rest = String(rest.dropFirst("localhost".count))
        }
        return rest.removingPercentEncoding ?? rest
    }

    private static func ensureLeadingSlashIfUnixAbsolute(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        // Keep Windows paths (`C:/...` or `C:\...`) untouched
        if path.count >= 2 {
            let idx1 = path.index(after: path.startIndex)
            if path[path.startIndex].isLetter && path[idx1] == ":" {
                return path
            }
        }
        let firstSeg = path.split(separator: "/").first.map(String.init) ?? ""
        if ["Users", "home", "var", "tmp", "opt", "etc", "Volumes", "Workspace", "root"].contains(firstSeg) {
            return "/" + path
        }
        return path
    }

    private static func hasUnrecognizedScheme(_ raw: String) -> Bool {
        guard let colonIdx = raw.firstIndex(of: ":") else { return false }
        let prefix = String(raw[..<colonIdx])
        // Windows drive letter (`C:\...`) or single char is not a scheme
        if prefix.count <= 1 { return false }
        // File paths with line numbers (`src/foo.rs:12`) have `/` or `.` before `:`
        if prefix.contains("/") || prefix.contains(".") || prefix.contains("\\") { return false }
        let afterColon = raw[raw.index(after: colonIdx)...]
        // `README:12` where after colon is purely digits/range is a line suffix, not a scheme
        if let first = afterColon.first, first.isNumber { return false }
        return prefix.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" }
    }

    private static func looksLikeFilePath(_ raw: String) -> Bool {
        if raw.hasPrefix("/") || raw.hasPrefix("./") || raw.hasPrefix("../") || raw.hasPrefix("~/") {
            return true
        }
        if raw.contains("/") {
            return true
        }
        // Single filename with extension or line anchor (e.g. `Cargo.toml#L12`, `Package.swift:8`)
        let basePart = raw
            .split(separator: "#", maxSplits: 1).first.map(String.init) ?? raw
        let namePart = basePart
            .split(separator: ":", maxSplits: 1).first.map(String.init) ?? basePart
        if let dotIdx = namePart.lastIndex(of: "."), dotIdx > namePart.startIndex, dotIdx < namePart.index(before: namePart.endIndex) {
            let ext = namePart[namePart.index(after: dotIdx)...]
            return ext.count <= 12 && ext.allSatisfy { $0.isLetter || $0.isNumber }
        }
        return false
    }

    private static func stripLeadingControlChars(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
    }

    private static func decodeBase64Url(_ encoded: String) -> String? {
        var b64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64 += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Native Auto-Sizing Selectable TextView (Genuine iOS Range Selection)

struct OrbitSelectableTextView: UIViewRepresentable {
    private static var didPrewarmTextSystem = false

    @MainActor
    static func prewarmTextSystemIfNeeded() {
        guard !didPrewarmTextSystem else { return }
        didPrewarmTextSystem = true
        let sample = NSMutableAttributedString(
            string: "Orbit ",
            attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .regular)]
        )
        sample.append(NSAttributedString(
            string: "中文 ",
            attributes: [.font: UIFont.systemFont(ofSize: 15, weight: .semibold)]
        ))
        sample.append(NSAttributedString(
            string: "0123",
            attributes: [.font: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)]
        ))
        _ = sample.boundingRect(
            with: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let warmView = UITextView(usingTextLayoutManager: false)
        warmView.isEditable = false
        warmView.isScrollEnabled = false
        warmView.attributedText = sample
        _ = warmView.sizeThatFits(CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        _ = UITextInputMode.activeInputModes
        DispatchQueue.global(qos: .utility).async {
            let checker = UITextChecker()
            _ = checker.rangeOfMisspelledWord(
                in: "hello",
                range: NSRange(location: 0, length: 5),
                startingAt: 0,
                wrap: false,
                language: "en_US"
            )
        }
    }

    let attributedText: NSAttributedString
    var stretchesToProposedWidth: Bool = true
    var maxLines: Int = 0
    var isDarkAppearance: Bool = false
    var linkColor: UIColor = .systemBlue
    var workspaceCwd: String? = nil
    var onQuoteSelection: ((String) -> Void)? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil
    var onOpenMathLightbox: ((OrbitLightboxContent) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.tintColor = .systemBlue
        view.adjustsFontForContentSizeCategory = false
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(stretchesToProposedWidth ? .defaultLow : .required, for: .horizontal)
        syncContentIfNeeded(on: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        uiView.setContentHuggingPriority(stretchesToProposedWidth ? .defaultLow : .required, for: .horizontal)
        syncContentIfNeeded(on: uiView, coordinator: context.coordinator)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        context.coordinator.parent = self

        let measurementWidth = proposal.width.flatMap { $0.isFinite && $0 > 1 ? $0 : nil }
        let measureKey = OrbitStyledTextCache.MeasurementKey(
            text: attributedText,
            width: measurementWidth,
            maxLines: maxLines,
            stretchesToWidth: stretchesToProposedWidth,
            contentSizeCategory: uiView.traitCollection.preferredContentSizeCategory,
            layoutDirection: uiView.effectiveUserInterfaceLayoutDirection
        )
        return OrbitStyledTextCache.shared.measuredSize(forKey: measureKey) {
            if let safeProposed = measurementWidth {
                let measured = attributedText.boundingRect(
                    with: CGSize(width: safeProposed, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    context: nil
                )
                let cappedHeight = maxLines > 0
                    ? min(ceil(measured.height) + 4, ceil(CGFloat(maxLines) * 24.0) + 8)
                    : ceil(measured.height) + 4
                if stretchesToProposedWidth {
                    return CGSize(width: safeProposed, height: max(1, cappedHeight))
                } else {
                    let tightWidth = min(safeProposed, max(1, ceil(measured.width) + 2))
                    return CGSize(width: tightWidth, height: max(1, cappedHeight))
                }
            } else {
                let measured = attributedText.boundingRect(
                    with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    context: nil
                )
                let cappedHeight = maxLines > 0
                    ? min(ceil(measured.height) + 4, ceil(CGFloat(maxLines) * 24.0) + 8)
                    : ceil(measured.height) + 4
                return CGSize(width: max(1, ceil(measured.width) + 2), height: max(1, cappedHeight))
            }
        }
    }

    private func syncContentIfNeeded(on uiView: UITextView, coordinator: Coordinator) {
        if coordinator.lastIsDark != isDarkAppearance {
            uiView.overrideUserInterfaceStyle = isDarkAppearance ? .dark : .light
            coordinator.lastIsDark = isDarkAppearance
        }
        if coordinator.lastMaxLines != maxLines {
            uiView.textContainer.maximumNumberOfLines = maxLines
            uiView.textContainer.lineBreakMode = maxLines > 0 ? .byTruncatingTail : .byWordWrapping
            coordinator.lastMaxLines = maxLines
        }
        if coordinator.lastLinkColor != linkColor {
            uiView.linkTextAttributes = [
                .foregroundColor: linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
            coordinator.lastLinkColor = linkColor
        }
        let unchanged = coordinator.lastAttributedText.map { prev in
            prev === attributedText || prev.isEqual(to: attributedText)
        } ?? false
        if !unchanged {
            uiView.attributedText = attributedText
            coordinator.lastAttributedText = attributedText
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: OrbitSelectableTextView
        var lastAttributedText: NSAttributedString?
        var lastMaxLines: Int?
        var lastIsDark: Bool?
        var lastLinkColor: UIColor?

        init(parent: OrbitSelectableTextView) {
            self.parent = parent
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard let onQuote = parent.onQuoteSelection,
                  range.length > 0,
                  let text = textView.attributedText?.string,
                  let swiftRange = Range(range, in: text) else {
                return nil
            }
            let selected = String(text[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return nil }

            let quoteAction = UIAction(
                title: OrbitL10n.tr("Quote"),
                image: UIImage(systemName: "text.quote")
            ) { _ in
                onQuote(selected)
                textView.selectedTextRange = nil
            }
            var actions = suggestedActions
            actions.insert(quoteAction, at: min(1, actions.count))
            return UIMenu(children: actions)
        }

        func textView(
            _ textView: UITextView,
            shouldInteractWith URL: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            switch OrbitStageLinkLogic.parse(url: URL, workspaceCwd: parent.workspaceCwd) {
            case let .openFile(target):
                parent.onOpenFileLink?(target)
                return false
            case let .openExternalWeb(externalUrl):
                OrbitExternalLinkRouter.open(externalUrl)
                return false
            case let .openMailto(mailtoUrl):
                OrbitExternalLinkRouter.open(mailtoUrl)
                return false
            case let .openMathLightbox(title, tex, mathMl):
                parent.onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                return false
            case .blocked, .ignored:
                return false
            }
        }
    }
}

// MARK: - Markdown Models & RichMarkdownView

struct MarkdownTableModel: Equatable {
    let alignments: [FfiTableAlignment]
    let headers: [[FfiInlineSpan]]
    let rows: [[[FfiInlineSpan]]]

    init(
        alignments: [FfiTableAlignment] = [],
        headers: [[FfiInlineSpan]],
        rows: [[[FfiInlineSpan]]]
    ) {
        self.alignments = alignments
        self.headers = headers
        self.rows = rows
    }

    var columnCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    func alignment(forColumn col: Int) -> FfiTableAlignment {
        guard col < alignments.count else { return .none }
        return alignments[col]
    }
}

private enum MarkdownRenderSegment {
    case prose([FfiRichBlock])
    case checkListItem(checked: Bool, depth: UInt8, spans: [FfiInlineSpan])
    case blockQuote([FfiInlineSpan])
    case horizontalRule
    case mathBlock(tex: String, mathMl: String, unicodeFallback: String?)
    case codeBlock(language: String, rawCode: String, lines: [FfiHighlightedLine], diagramKind: String?, contentHash: String)
    case table(MarkdownTableModel)
}

private func resolveRustDiagramKind(_ raw: String?) -> FfiDiagramKind? {
    switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "mermaid": return .mermaid
    case "svg": return .svg
    case "graphviz", "dot": return .graphviz
    default: return nil
    }
}

struct RichMarkdownView: View {
    let blocks: [FfiRichBlock]
    var fallbackText: String = ""
    var isStreaming: Bool = false
    var workspaceCwd: String? = nil
    var rowKey: String? = nil
    var blockVersion: String? = nil
    var onQuoteSelection: ((String) -> Void)? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @State private var mathLightboxContent: OrbitLightboxContent? = nil

    private var segments: [MarkdownRenderSegment] {
        guard !blocks.isEmpty else {
            return parseFallbackSegments(from: fallbackText)
        }
        var out: [MarkdownRenderSegment] = []
        var proseBuffer: [FfiRichBlock] = []

        func flushProseBuffer() {
            guard !proseBuffer.isEmpty else { return }
            out.append(.prose(proseBuffer))
            proseBuffer.removeAll()
        }

        var idx = 0
        while idx < blocks.count {
            if case let .table(alignments, headers, rows) = blocks[idx] {
                flushProseBuffer()
                let model = MarkdownTableModel(
                    alignments: alignments,
                    headers: headers.map(\.spans),
                    rows: rows.map { $0.cells.map(\.spans) }
                )
                out.append(.table(model))
                idx += 1
                continue
            }
            if let tableRowCells = extractDelimitedTableCells(from: blocks[idx]) {
                var rawRows: [[[FfiInlineSpan]]] = [tableRowCells]
                var next = idx + 1
                while next < blocks.count, let moreCells = extractDelimitedTableCells(from: blocks[next]) {
                    rawRows.append(moreCells)
                    next += 1
                }
                if let model = normalizeTableModel(from: rawRows) {
                    flushProseBuffer()
                    out.append(.table(model))
                    idx = next
                    continue
                }
            }

            let block = blocks[idx]
            switch block {
            case .heading, .paragraph:
                proseBuffer.append(block)
                if proseBuffer.count >= 24 {
                    flushProseBuffer()
                }
            case let .listItem(_, _, checked, depth, spans):
                if let checked = checked {
                    flushProseBuffer()
                    out.append(.checkListItem(checked: checked, depth: depth, spans: spans))
                } else {
                    proseBuffer.append(block)
                    if proseBuffer.count >= 24 {
                        flushProseBuffer()
                    }
                }
            case let .blockQuote(spans):
                flushProseBuffer()
                out.append(.blockQuote(spans))
            case .horizontalRule:
                flushProseBuffer()
                out.append(.horizontalRule)
            case let .codeBlock(language, rawCode, lines, diagramKind, contentHash):
                flushProseBuffer()
                let lowerLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lowerLang == "math" || lowerLang == "latex" || lowerLang == "tex" {
                    out.append(.mathBlock(tex: rawCode, mathMl: "", unicodeFallback: nil))
                } else {
                    out.append(.codeBlock(language: language, rawCode: rawCode, lines: lines, diagramKind: diagramKind, contentHash: contentHash))
                }
            case let .mathBlock(tex, mathMl, unicodeFallback, _):
                flushProseBuffer()
                out.append(.mathBlock(tex: tex, mathMl: mathMl, unicodeFallback: unicodeFallback))
            case .table:
                break
            }
            idx += 1
        }
        flushProseBuffer()
        return out
    }

    var body: some View {
        let renderSegments = segments
        Group {
            if renderSegments.isEmpty {
                if !fallbackText.isEmpty {
                    OrbitSelectableTextView(
                        attributedText: buildPlainNSAttributed(fallbackText, color: UIColor(palette.fgPrimary)),
                        stretchesToProposedWidth: true,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary),
                        workspaceCwd: workspaceCwd,
                        onQuoteSelection: onQuoteSelection,
                        onOpenFileLink: onOpenFileLink,
                        onOpenMathLightbox: { mathLightboxContent = $0 }
                    )
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(renderSegments.enumerated()), id: \.offset) { segIdx, segment in
                        segmentView(segment, segmentIndex: segIdx)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .fullScreenCover(item: $mathLightboxContent) { content in
            OrbitMediaLightboxView(content: content) {
                mathLightboxContent = nil
            }
            .environment(\.orbitPalette, palette)
        }
    }

    @ViewBuilder
    private func segmentView(_ segment: MarkdownRenderSegment, segmentIndex: Int) -> some View {
        let segRowKey = rowKey.map { "\($0)#s\(segmentIndex)" }
        switch segment {
        case let .prose(proseBlocks):
            OrbitSelectableTextView(
                attributedText: buildMergedProseNSAttributed(proseBlocks, cacheRowKey: segRowKey),
                stretchesToProposedWidth: true,
                isDarkAppearance: palette.isDark,
                linkColor: UIColor(palette.primary),
                workspaceCwd: workspaceCwd,
                onQuoteSelection: onQuoteSelection,
                onOpenFileLink: onOpenFileLink,
                onOpenMathLightbox: { mathLightboxContent = $0 }
            )

        case let .checkListItem(checked, depth, spans):
            HStack(alignment: .firstTextBaseline, spacing: OrbitSpacing.sm) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(checked ? palette.primary : palette.fgMuted)

                OrbitSelectableTextView(
                    attributedText: buildCachedSingleInlineNSAttributed(
                        spans,
                        cacheRowKey: segRowKey,
                        headingLevel: 0,
                        baseColor: UIColor(palette.fgPrimary),
                        paragraphStyle: bodyParagraphStyle(spacingAfter: 0)
                    ),
                    stretchesToProposedWidth: true,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    workspaceCwd: workspaceCwd,
                    onQuoteSelection: onQuoteSelection,
                    onOpenFileLink: onOpenFileLink,
                    onOpenMathLightbox: { mathLightboxContent = $0 }
                )
            }
            .padding(.leading, CGFloat(min(depth, 6)) * 16)

        case let .blockQuote(spans):
            HStack(alignment: .top, spacing: OrbitSpacing.md) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(palette.fgMuted.opacity(0.35))
                    .frame(width: 2.5)

                OrbitSelectableTextView(
                    attributedText: buildCachedSingleInlineNSAttributed(
                        spans,
                        cacheRowKey: segRowKey,
                        headingLevel: 254,
                        baseColor: UIColor(palette.fgSecondary),
                        paragraphStyle: bodyParagraphStyle(spacingAfter: 0)
                    ),
                    stretchesToProposedWidth: true,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    workspaceCwd: workspaceCwd,
                    onQuoteSelection: onQuoteSelection,
                    onOpenFileLink: onOpenFileLink,
                    onOpenMathLightbox: { mathLightboxContent = $0 }
                )
            }
            .padding(.vertical, 2)

        case .horizontalRule:
            OrbitHairline()
                .padding(.vertical, OrbitSpacing.xs)

        case let .mathBlock(tex, mathMl, unicodeFallback):
            MathFormulaBlockView(
                tex: tex,
                mathMl: mathMl.isEmpty ? nil : mathMl,
                unicodeFallback: unicodeFallback,
                onExpandLightbox: { content in
                    mathLightboxContent = content
                }
            )

        case let .codeBlock(language, rawCode, lines, rustDiagramKind, contentHash):
            let resolvedDiagramKind = resolveRustDiagramKind(rustDiagramKind)
                ?? (contentHash.isEmpty ? detectDiagramKind(language: language, source: rawCode) : nil)
            if let diagramKind = resolvedDiagramKind {
                DiagramBlockView(
                    kind: diagramKind,
                    language: language,
                    rawCode: rawCode,
                    lines: lines,
                    isStreaming: isStreaming
                )
            } else {
                CodeBlockView(
                    language: language,
                    rawCode: rawCode,
                    lines: lines,
                    rowKey: segRowKey,
                    blockVersion: blockVersion
                )
            }

        case let .table(tableModel):
            MarkdownTableView(
                model: tableModel,
                workspaceCwd: workspaceCwd,
                onOpenFileLink: onOpenFileLink,
                onOpenMathLightbox: { mathLightboxContent = $0 },
                buildAttributed: { spans, baseColor, isHeader, cellKey in
                    let cacheKey = blockVersion.flatMap { version in
                        segRowKey.map { "\($0)|\(version)|\(cellKey)|\(isHeader ? 1 : 0)|\(palette.isDark ? 1 : 0)" }
                    }
                    return buildTableCellAttributed(
                        spans,
                        baseColor: baseColor,
                        isHeader: isHeader,
                        cacheKey: cacheKey
                    )
                }
            )
        }
    }

    // MARK: - Table Cell Extraction & Normalization

    private func extractDelimitedTableCells(from block: FfiRichBlock) -> [[FfiInlineSpan]]? {
        guard case let .paragraph(spans) = block else { return nil }
        let fullText = spans.map(\.text).joined()
        let lines = fullText.components(separatedBy: .newlines)
        if OrbitMarkdownLinkLogic.isASCIIBoxTableFalsePositive(lines) {
            return nil
        }
        guard fullText.contains("│") else { return nil }

        var cells: [[FfiInlineSpan]] = []
        var currentCell: [FfiInlineSpan] = []

        for span in spans {
            if span.text.contains("│") {
                let pieces = span.text.components(separatedBy: "│")
                for (pieceIdx, rawPiece) in pieces.enumerated() {
                    let trimmedPiece = pieceIdx == 0
                        ? rawPiece.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                        : (pieceIdx == pieces.count - 1
                            ? rawPiece.replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression)
                            : rawPiece.trimmingCharacters(in: .whitespaces))
                    if !trimmedPiece.isEmpty {
                        currentCell.append(
                            FfiInlineSpan(
                                text: trimmedPiece,
                                bold: span.bold,
                                italic: span.italic,
                                strikethrough: span.strikethrough,
                                inlineCode: span.inlineCode,
                                linkUrl: span.linkUrl,
                                mathMl: span.mathMl,
                                mathUnicode: span.mathUnicode,
                                mathComplex: span.mathComplex
                            )
                        )
                    }
                    if pieceIdx < pieces.count - 1 {
                        cells.append(currentCell)
                        currentCell = []
                    }
                }
            } else {
                currentCell.append(span)
            }
        }

        let trailingText = currentCell.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailingText.isEmpty {
            cells.append(currentCell)
        }

        return cells.count >= 2 ? cells : nil
    }

    private func normalizeTableModel(from rawRows: [[[FfiInlineSpan]]]) -> MarkdownTableModel? {
        guard let first = rawRows.first, !first.isEmpty else { return nil }

        if rawRows.count >= 2 {
            let secondCount = rawRows[1].count
            if secondCount >= 2 && first.count == secondCount * 2 {
                let headers = Array(first.prefix(secondCount))
                let firstDataRow = Array(first.dropFirst(secondCount))
                let body = [firstDataRow] + Array(rawRows.dropFirst())
                return MarkdownTableModel(headers: headers, rows: body)
            }
            return MarkdownTableModel(headers: first, rows: Array(rawRows.dropFirst()))
        } else if first.count >= 4 && first.count % 2 == 0 {
            let colCount = first.count / 2
            let headers = Array(first.prefix(colCount))
            let singleRow = Array(first.dropFirst(colCount))
            return MarkdownTableModel(headers: headers, rows: [singleRow])
        }
        return nil
    }

    private func parseFallbackSegments(from raw: String) -> [MarkdownRenderSegment] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lines = raw.components(separatedBy: .newlines)
        var segments: [MarkdownRenderSegment] = []
        var textBuffer: [String] = []
        var i = 0

        func flushTextBuffer() {
            let joined = textBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            textBuffer.removeAll()
            guard !joined.isEmpty else { return }
            segments.append(
                .prose([
                    .paragraph(spans: [
                        FfiInlineSpan(
                            text: joined,
                            bold: false,
                            italic: false,
                            strikethrough: false,
                            inlineCode: false,
                            linkUrl: nil,
                            mathMl: nil
                        )
                    ])
                ])
            )
        }

        while i < lines.count {
            if i + 1 < lines.count,
               lines[i].contains("|"),
               !OrbitMarkdownLinkLogic.isASCIIBoxTableFalsePositive([lines[i], lines[i + 1]]),
               isPipeSeparatorRow(lines[i + 1]) {
                flushTextBuffer()
                let headers = splitPipeRow(lines[i])
                let alignments = parsePipeAlignments(lines[i + 1])
                i += 2
                var rows: [[[FfiInlineSpan]]] = []
                while i < lines.count && lines[i].contains("|") {
                    let rowCells = splitPipeRow(lines[i])
                    if !rowCells.isEmpty {
                        rows.append(rowCells)
                    }
                    i += 1
                }
                if !headers.isEmpty {
                    segments.append(.table(MarkdownTableModel(alignments: alignments, headers: headers, rows: rows)))
                    continue
                }
            }
            textBuffer.append(lines[i])
            i += 1
        }
        flushTextBuffer()
        return segments
    }

    private func isPipeSeparatorRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private func parsePipeAlignments(_ line: String) -> [FfiTableAlignment] {
        var clean = line.trimmingCharacters(in: .whitespaces)
        if clean.hasPrefix("|") { clean.removeFirst() }
        if clean.hasSuffix("|") { clean.removeLast() }
        return clean.components(separatedBy: "|").map { cell in
            let t = cell.trimmingCharacters(in: .whitespaces)
            let left = t.hasPrefix(":")
            let right = t.hasSuffix(":")
            if left && right { return .center }
            if right { return .right }
            if left { return .left }
            return .none
        }
    }

    private func splitPipeRow(_ line: String) -> [[FfiInlineSpan]] {
        var clean = line.trimmingCharacters(in: .whitespaces)
        if clean.hasPrefix("|") { clean.removeFirst() }
        if clean.hasSuffix("|") { clean.removeLast() }
        return clean.components(separatedBy: "|").map { cell in
            [
                FfiInlineSpan(
                    text: cell.trimmingCharacters(in: .whitespaces),
                    bold: false,
                    italic: false,
                    strikethrough: false,
                    inlineCode: false,
                    linkUrl: nil,
                    mathMl: nil
                )
            ]
        }
    }

    // MARK: - NSAttributedString Builders for Rich Prose Range Selection

    private var inlineCodeFill: Color {
        palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.048)
    }

    private func uiFont(size: CGFloat, weight: UIFont.Weight, italic: Bool = false, monospaced: Bool = false) -> UIFont {
        let base = monospaced
            ? UIFont.monospacedSystemFont(ofSize: size, weight: weight)
            : UIFont.systemFont(ofSize: size, weight: weight)
        guard italic else { return base }
        if let desc = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            return UIFont(descriptor: desc, size: size)
        }
        return base
    }

    private func bodyParagraphStyle(spacingAfter: CGFloat) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = OrbitTypography.bodyLineSpacing
        p.paragraphSpacing = spacingAfter
        return p
    }

    private func buildPlainNSAttributed(_ text: String, color: UIColor) -> NSAttributedString {
        if let rk = rowKey, let bv = blockVersion {
            return OrbitStyledTextCache.shared.styledProse(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: 255,
                isDark: palette.isDark
            ) {
                NSAttributedString(
                    string: text,
                    attributes: [
                        .font: uiFont(size: 15, weight: .regular),
                        .foregroundColor: color,
                        .paragraphStyle: bodyParagraphStyle(spacingAfter: 0)
                    ]
                )
            }
        }
        let key = "plain:\(palette.isDark ? 1 : 0):\(text.hashValue):\(text.utf8.count)"
        return OrbitStyledTextCache.shared.attributedString(forKey: key) {
            NSAttributedString(
                string: text,
                attributes: [
                    .font: uiFont(size: 15, weight: .regular),
                    .foregroundColor: color,
                    .paragraphStyle: bodyParagraphStyle(spacingAfter: 0)
                ]
            )
        }
    }

    private func buildCachedSingleInlineNSAttributed(
        _ spans: [FfiInlineSpan],
        cacheRowKey: String?,
        headingLevel: UInt8,
        baseColor: UIColor,
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        if let rk = cacheRowKey, let bv = blockVersion {
            return OrbitStyledTextCache.shared.styledProse(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: headingLevel,
                isDark: palette.isDark
            ) {
                buildInlineNSAttributed(spans, baseColor: baseColor, paragraphStyle: paragraphStyle)
            }
        }
        return buildInlineNSAttributed(spans, baseColor: baseColor, paragraphStyle: paragraphStyle)
    }

    private func buildMergedProseNSAttributed(_ proseBlocks: [FfiRichBlock], cacheRowKey: String?) -> NSAttributedString {
        if let rk = cacheRowKey, let bv = blockVersion {
            let leadingHeading: UInt8 = {
                if case let .heading(lvl, _)? = proseBlocks.first { return lvl }
                return 0
            }()
            return OrbitStyledTextCache.shared.styledProse(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: leadingHeading,
                isDark: palette.isDark
            ) {
                buildMergedProseNSAttributedUncached(proseBlocks)
            }
        }
        var hasher = Hasher()
        hasher.combine(palette.isDark)
        hasher.combine(proseBlocks)
        let key = "prose:\(proseBlocks.count):\(hasher.finalize())"
        return OrbitStyledTextCache.shared.attributedString(forKey: key) {
            buildMergedProseNSAttributedUncached(proseBlocks)
        }
    }

    private func buildMergedProseNSAttributedUncached(_ proseBlocks: [FfiRichBlock]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let uiPrimary = UIColor(palette.fgPrimary)
        let uiSecondary = UIColor(palette.fgSecondary)

        for (idx, block) in proseBlocks.enumerated() {
            let isFirst = idx == 0
            let isLast = idx == proseBlocks.count - 1
            if !isFirst {
                out.append(NSAttributedString(string: "\n"))
            }

            switch block {
            case let .heading(level, spans):
                let p = NSMutableParagraphStyle()
                p.lineSpacing = OrbitTypography.subheadLineSpacing
                p.paragraphSpacingBefore = isFirst ? 0 : (level <= 2 ? 12 : 8)
                p.paragraphSpacing = isLast ? 0 : 6
                let headingSize: CGFloat = level == 1 ? 18 : (level == 2 ? 16 : 15)
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: headingSize,
                    isHeading: true,
                    paragraphStyle: p
                ))

            case let .paragraph(spans):
                let p = bodyParagraphStyle(spacingAfter: isLast ? 0 : 10)
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: 15,
                    isHeading: false,
                    paragraphStyle: p
                ))

            case let .listItem(ordered, index, _, depth, spans):
                let nestedIndent = CGFloat(min(depth, 6)) * 16
                let markerText = ordered ? "\(index)." : ""
                let markerGutter: CGFloat = ordered
                    ? max(28, CGFloat(markerText.count) * 8.5 + 4)
                    : 18
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = 4 + nestedIndent
                p.headIndent = 4 + nestedIndent + markerGutter
                p.tabStops = [NSTextTab(textAlignment: .left, location: 4 + nestedIndent + markerGutter)]
                p.lineSpacing = OrbitTypography.bodyLineSpacing
                p.paragraphSpacing = isLast ? 0 : 6

                let bulletGlyph: String = switch depth % 3 {
                case 1: "◦"
                case 2: "▪"
                default: "•"
                }
                let marker = ordered ? "\(markerText)\t" : "\(bulletGlyph)\t"
                let markerFont = ordered
                    ? uiFont(size: 13, weight: .medium)
                    : uiFont(size: 15, weight: .semibold)
                out.append(NSAttributedString(
                    string: marker,
                    attributes: [
                        .font: markerFont,
                        .foregroundColor: uiSecondary,
                        .paragraphStyle: p
                    ]
                ))
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: 15,
                    isHeading: false,
                    paragraphStyle: p
                ))

            default:
                break
            }
        }
        return out
    }

    private func buildInlineNSAttributed(
        _ spans: [FfiInlineSpan],
        baseColor: UIColor,
        baseSize: CGFloat = 15,
        isHeading: Bool = false,
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let uiPrimary = UIColor(palette.fgPrimary)
        let uiCodeFill = UIColor(inlineCodeFill)
        let uiLink = UIColor(palette.primary)

        let cleanedSpans = splitInlineMathSpans(spans)
        for span in cleanedSpans {
            var attrs: [NSAttributedString.Key: Any] = [
                .paragraphStyle: paragraphStyle
            ]
            let isMathSpan = !span.inlineCode && (span.mathMl != nil || span.mathUnicode != nil || span.mathComplex)
            if isMathSpan {
                attrs[.font] = uiFont(size: max(13, baseSize - 0.5), weight: .regular, italic: true)
                attrs[.foregroundColor] = UIColor(palette.accentSky)
                attrs[.backgroundColor] = UIColor(palette.accentSky.opacity(0.10))
                if span.mathComplex,
                   let mathUrl = OrbitStageLinkLogic.encodeMathLightboxURL(tex: span.text, mathMl: span.mathMl) {
                    attrs[.link] = mathUrl
                }
            } else if span.inlineCode {
                attrs[.font] = uiFont(size: 13, weight: .regular, monospaced: true)
                attrs[.foregroundColor] = uiPrimary
                attrs[.backgroundColor] = uiCodeFill
            } else if isHeading {
                attrs[.font] = uiFont(size: baseSize, weight: .semibold, italic: span.italic)
                attrs[.foregroundColor] = baseColor
            } else {
                attrs[.font] = uiFont(
                    size: baseSize,
                    weight: span.bold ? .semibold : .regular,
                    italic: span.italic
                )
                attrs[.foregroundColor] = baseColor
            }

            if span.strikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let rawUrl = span.linkUrl,
               let safeUrl = OrbitStageLinkLogic.encodeLinkAttributeURL(rawUrl: rawUrl) {
                attrs[.link] = safeUrl
                attrs[.foregroundColor] = uiLink
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }

            let renderedText: String
            if isMathSpan {
                if let unicode = span.mathUnicode, !unicode.isEmpty {
                    renderedText = unicode
                } else {
                    let formatted = OrbitMathFormatter.format(span.text)
                    let leading = span.text.hasPrefix(" ") ? " " : ""
                    let trailing = (span.text.hasSuffix(" ") && span.text.count > 1) ? " " : ""
                    renderedText = formatted.isEmpty ? span.text : "\(leading)\(formatted)\(trailing)"
                }
            } else {
                renderedText = span.text
            }
            out.append(NSAttributedString(string: renderedText, attributes: attrs))
        }
        return out
    }

    private func splitInlineMathSpans(_ spans: [FfiInlineSpan]) -> [FfiInlineSpan] {
        var result: [FfiInlineSpan] = []
        for span in spans {
            if span.inlineCode || span.linkUrl != nil || span.mathMl != nil || span.mathUnicode != nil || !span.text.contains("$") {
                result.append(span)
                continue
            }
            let text = span.text
            var cursor = text.startIndex
            while cursor < text.endIndex {
                guard let openIdx = text[cursor...].firstIndex(of: "$") else {
                    let rem = String(text[cursor...])
                    if !rem.isEmpty {
                        result.append(FfiInlineSpan(text: rem, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: span.mathMl))
                    }
                    break
                }
                let afterOpen = text.index(after: openIdx)
                if afterOpen < text.endIndex && text[afterOpen] == "$" {
                    let afterDoubleOpen = text.index(after: afterOpen)
                    if afterDoubleOpen < text.endIndex,
                       let closeDoubleRange = text.range(of: "$$", range: afterDoubleOpen..<text.endIndex) {
                        let inner = String(text[afterDoubleOpen..<closeDoubleRange.lowerBound])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !inner.isEmpty {
                            let prefix = String(text[cursor..<openIdx])
                            if !prefix.isEmpty {
                                result.append(FfiInlineSpan(text: prefix, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: span.mathMl))
                            }
                            let isComplex = inner.contains("\\frac") || inner.contains("\\sum") || inner.contains("\\int") || inner.contains("\\begin{")
                            result.append(FfiInlineSpan(
                                text: inner,
                                bold: false,
                                italic: true,
                                strikethrough: false,
                                inlineCode: false,
                                linkUrl: nil,
                                mathMl: inner,
                                mathUnicode: " \(OrbitMathFormatter.format(inner)) ",
                                mathComplex: isComplex
                            ))
                            cursor = closeDoubleRange.upperBound
                            continue
                        }
                    }
                }
                if afterOpen < text.endIndex,
                   let closeIdx = text[afterOpen...].firstIndex(of: "$"),
                   openIdx != closeIdx {
                    let inner = String(text[afterOpen..<closeIdx])
                    let looksLikeFormula = !inner.trimmingCharacters(in: .whitespaces).isEmpty
                        && !inner.contains("\n")
                        && (inner.rangeOfCharacter(from: CharacterSet(charactersIn: "+=*/^_{}\\<>αβγπ∑√")) != nil || inner.count <= 24)
                        && !(inner.first?.isNumber == true && !inner.contains("=") && !inner.contains("^") && !inner.contains("\\"))
                    if looksLikeFormula {
                        let prefix = String(text[cursor..<openIdx])
                        if !prefix.isEmpty {
                            result.append(FfiInlineSpan(text: prefix, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: span.mathMl))
                        }
                        let isComplex = inner.contains("\\frac") || inner.contains("\\sum") || inner.contains("\\int") || inner.contains("\\begin{")
                        result.append(FfiInlineSpan(
                            text: inner,
                            bold: false,
                            italic: true,
                            strikethrough: false,
                            inlineCode: false,
                            linkUrl: nil,
                            mathMl: inner,
                            mathUnicode: " \(OrbitMathFormatter.format(inner)) ",
                            mathComplex: isComplex
                        ))
                        cursor = text.index(after: closeIdx)
                        continue
                    }
                }
                let nextCursor = text.index(after: openIdx)
                let slice = String(text[cursor..<nextCursor])
                result.append(FfiInlineSpan(text: slice, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: span.mathMl))
                cursor = nextCursor
            }
        }
        return result
    }

    // MARK: - SwiftUI AttributedString Builder for Tables (H-13 & H-14)

    private func buildTableCellAttributed(
        _ spans: [FfiInlineSpan],
        baseColor: Color,
        isHeader: Bool,
        cacheKey: String?
    ) -> AttributedString {
        let builder: () -> AttributedString = {
            var result = AttributedString()
            for span in spans {
                let isMath = !span.inlineCode && (span.mathMl != nil || span.mathUnicode != nil || span.mathComplex)
                let cellText: String
                if isMath {
                    if let uni = span.mathUnicode, !uni.isEmpty {
                        cellText = uni
                    } else {
                        cellText = OrbitMathFormatter.format(span.text)
                    }
                } else {
                    cellText = span.text
                }
                var part = AttributedString(cellText)
                if isMath {
                    part.font = OrbitTypography.subheadItalic(.regular)
                    part.foregroundColor = palette.accentSky
                    if span.mathComplex,
                       let mathUrl = OrbitStageLinkLogic.encodeMathLightboxURL(tex: span.text, mathMl: span.mathMl) {
                        part.link = mathUrl
                    }
                } else if span.inlineCode {
                    part.font = .system(size: 13, weight: .regular, design: .monospaced)
                    part.foregroundColor = palette.fgPrimary
                    part.backgroundColor = inlineCodeFill
                } else if isHeader {
                    part.font = OrbitTypography.subhead(.semibold)
                    part.foregroundColor = baseColor
                } else if span.bold && span.italic {
                    part.font = OrbitTypography.subheadItalic(.semibold)
                    part.foregroundColor = baseColor
                } else if span.bold {
                    part.font = OrbitTypography.subhead(.semibold)
                    part.foregroundColor = baseColor
                } else if span.italic {
                    part.font = OrbitTypography.subheadItalic(.regular)
                    part.foregroundColor = baseColor
                } else {
                    part.font = OrbitTypography.subhead(.regular)
                    part.foregroundColor = baseColor
                }

                if span.strikethrough {
                    part.strikethroughStyle = .single
                }
                if let rawUrl = span.linkUrl,
                   let safeUrl = OrbitStageLinkLogic.encodeLinkAttributeURL(rawUrl: rawUrl) {
                    part.link = safeUrl
                    part.foregroundColor = palette.primary
                    part.underlineStyle = .single
                }
                result.append(part)
            }
            return result
        }
        if let cacheKey {
            return OrbitStyledTextCache.shared.swiftAttributedString(forKey: cacheKey, build: builder)
        }
        return builder()
    }
}

// MARK: - Horizontal-Scrolling GFM Markdown Table View (H-13 + H-14 File Link Routing)

struct MarkdownTableView: View {
    let model: MarkdownTableModel
    var workspaceCwd: String? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil
    var onOpenMathLightbox: ((OrbitLightboxContent) -> Void)? = nil
    let buildAttributed: ([FfiInlineSpan], Color, Bool, String) -> AttributedString

    @Environment(\.orbitPalette) private var palette
    @State private var availableWidth: CGFloat = 0

    private func cellSpans(in row: [[FfiInlineSpan]], at col: Int) -> [FfiInlineSpan] {
        guard col < row.count else { return [] }
        return row[col]
    }

    private func frameAlignment(for alignment: FfiTableAlignment) -> Alignment {
        switch alignment {
        case .center: return .center
        case .right: return .trailing
        case .left, .none: return .leading
        }
    }

    private func textAlignment(for alignment: FfiTableAlignment) -> TextAlignment {
        switch alignment {
        case .center: return .center
        case .right: return .trailing
        case .left, .none: return .leading
        }
    }

    var body: some View {
        let colCount = max(1, model.columnCount)

        ZStack(alignment: .trailing) {
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { col in
                            let colAlign = model.alignment(forColumn: col)
                            Text(buildAttributed(cellSpans(in: model.headers, at: col), palette.fgPrimary, true, "h:\(col)"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .multilineTextAlignment(textAlignment(for: colAlign))
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, OrbitSpacing.sm)
                                .frame(maxWidth: .infinity, alignment: frameAlignment(for: colAlign))
                                .overlay(alignment: .leading) {
                                    if col > 0 { OrbitHairline(axis: .vertical) }
                                }
                        }
                    }
                    .background(palette.subtleFill)

                    ForEach(Array(model.rows.enumerated()), id: \.offset) { rowIdx, row in
                        OrbitHairline()
                            .gridCellUnsizedAxes(.horizontal)

                        GridRow {
                            ForEach(0..<colCount, id: \.self) { col in
                                let colAlign = model.alignment(forColumn: col)
                                Text(buildAttributed(cellSpans(in: row, at: col), palette.fgPrimary, false, "r\(rowIdx):\(col)"))
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .multilineTextAlignment(textAlignment(for: colAlign))
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .padding(.vertical, OrbitSpacing.sm)
                                    .frame(maxWidth: .infinity, alignment: frameAlignment(for: colAlign))
                                    .overlay(alignment: .leading) {
                                        if col > 0 { OrbitHairline(axis: .vertical) }
                                    }
                            }
                        }
                        .background(rowIdx % 2 == 1 ? palette.subtleFill.opacity(0.45) : Color.clear)
                    }
                }
                .frame(minWidth: availableWidth > 1 ? availableWidth : nil, alignment: .leading)
                .textSelection(.enabled)
                .environment(\.openURL, OpenURLAction { url in
                    switch OrbitStageLinkLogic.parse(url: url, workspaceCwd: workspaceCwd) {
                    case let .openFile(target):
                        onOpenFileLink?(target)
                        return .handled
                    case let .openExternalWeb(externalUrl):
                        OrbitExternalLinkRouter.open(externalUrl)
                        return .handled
                    case let .openMailto(mailtoUrl):
                        OrbitExternalLinkRouter.open(mailtoUrl)
                        return .handled
                    case let .openMathLightbox(title, tex, mathMl):
                        onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                        return .handled
                    case .blocked, .ignored:
                        return .handled
                    }
                })
            }

            if colCount >= 3 {
                LinearGradient(
                    colors: [Color.clear, palette.code.opacity(0.88)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 20)
                .allowsHitTesting(false)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        if abs(availableWidth - geo.size.width) > 0.5 {
                            availableWidth = geo.size.width
                        }
                    }
                    .onChange(of: geo.size.width) { w in
                        if abs(availableWidth - w) > 0.5 {
                            availableWidth = w
                        }
                    }
            }
        )
        .background(palette.code)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }
}

// MARK: - Math Formula Block View (H-18 Unified Lightbox Support)

struct MathFormulaBlockView: View {
    let tex: String
    var mathMl: String? = nil
    var unicodeFallback: String? = nil
    var onExpandLightbox: ((OrbitLightboxContent) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @State private var copied = false
    @State private var showSourceTex = false
    @State private var localLightbox: OrbitLightboxContent? = nil

    private var cleanedTex: String {
        tex.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var renderedMath: String {
        if showSourceTex { return cleanedTex }
        if let fb = unicodeFallback?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            return fb
        }
        return OrbitMathFormatter.format(cleanedTex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: OrbitSpacing.xs) {
                HStack(spacing: 5) {
                    Image(systemName: "function")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                    Text("math")
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button {
                    showSourceTex.toggle()
                } label: {
                    Text(showSourceTex ? OrbitL10n.tr("Formatted") : "TeX")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    openMathLightbox()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Expand Math Formula"))

                Button {
                    UIPasteboard.general.string = cleanedTex
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Copy Math Formula"))
            }
            .padding(.leading, OrbitSpacing.md)
            .padding(.trailing, OrbitSpacing.xs)
            .frame(height: 32)
            .background(palette.isDark ? Color.white.opacity(0.025) : Color.black.opacity(0.022))

            OrbitHairline()

            ScrollView(.horizontal, showsIndicators: true) {
                Text(renderedMath)
                    .font(showSourceTex ? OrbitTypography.code(.regular) : .system(size: 15.5, weight: .medium, design: .serif).italic())
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, OrbitSpacing.md)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                openMathLightbox()
            }
        }
        .background(palette.code)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .fullScreenCover(item: $localLightbox) { content in
            OrbitMediaLightboxView(content: content) {
                localLightbox = nil
            }
            .environment(\.orbitPalette, palette)
        }
    }

    private func openMathLightbox() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let content = OrbitLightboxContent.math(
            title: OrbitL10n.tr("Math Formula"),
            tex: cleanedTex,
            mathMl: mathMl
        )
        if let onExpandLightbox {
            onExpandLightbox(content)
        } else {
            localLightbox = content
        }
    }
}

// MARK: - Syntax-Highlighted Code Block with 1-Tap Copy, Line Count & Line Numbers Toggle

struct CodeBlockView: View {
    let language: String
    let rawCode: String
    let lines: [FfiHighlightedLine]
    var rowKey: String? = nil
    var blockVersion: String? = nil

    @Environment(\.orbitPalette) private var palette
    @State private var copied = false
    @State private var showLineNumbers = false
    @State private var showAllLines = false

    private static let maxPreviewLineCount = 80

    private var displayLanguage: String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "code" : trimmed.lowercased()
    }

    private var splitRawLines: [String] {
        var split = rawCode.components(separatedBy: "\n")
        if split.count > 1 && split.last == "" {
            split.removeLast()
        }
        return split
    }

    var body: some View {
        let displayLanguage = displayLanguage
        let isDiff = displayLanguage == "diff" || displayLanguage == "patch"
        let fallbackLines = lines.isEmpty || isDiff ? splitRawLines : []
        let effectiveLineCount = lines.isEmpty || isDiff ? fallbackLines.count : lines.count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(displayLanguage)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)

                    if effectiveLineCount >= 8 {
                        Text("· \(effectiveLineCount) lines")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted.opacity(0.85))
                    }
                }

                Spacer()

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeOut(duration: 0.15)) {
                        showLineNumbers.toggle()
                    }
                } label: {
                    Text("#")
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(showLineNumbers ? palette.primary : palette.fgMuted)
                        .frame(width: 24, height: 24)
                        .background(
                            Capsule()
                                .fill(showLineNumbers ? palette.primary.opacity(0.10) : Color.clear)
                        )
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showLineNumbers ? "Hide Line Numbers" : "Show Line Numbers")

                Button {
                    copyCode()
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                        .orbitSymbolReplaceTransition()
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Copied Code Block" : "Copy Code Block")
            }
            .padding(.leading, OrbitSpacing.md)
            .padding(.trailing, OrbitSpacing.xs)
            .frame(height: 34)
            .background(palette.isDark ? Color.white.opacity(0.025) : Color.black.opacity(0.022))

            OrbitHairline()

            ScrollView(.horizontal, showsIndicators: true) {
                let visibleCap = showAllLines ? Int.max : Self.maxPreviewLineCount
                if isDiff {
                    OrbitSelectableTextView(
                        attributedText: buildDiffCodeNSAttributed(fallbackLines: fallbackLines, maxLinesCount: visibleCap, includeLineNumbers: showLineNumbers),
                        stretchesToProposedWidth: false,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary)
                    )
                    .padding(OrbitSpacing.md)
                } else if lines.isEmpty {
                    OrbitSelectableTextView(
                        attributedText: buildFallbackCodeNSAttributed(fallbackLines: fallbackLines, maxLinesCount: visibleCap, includeLineNumbers: showLineNumbers),
                        stretchesToProposedWidth: false,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary)
                    )
                    .padding(OrbitSpacing.md)
                } else {
                    OrbitSelectableTextView(
                        attributedText: buildHighlightedCodeNSAttributed(maxLinesCount: visibleCap, includeLineNumbers: showLineNumbers),
                        stretchesToProposedWidth: false,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary)
                    )
                    .padding(OrbitSpacing.md)
                }
            }

            if effectiveLineCount > Self.maxPreviewLineCount {
                OrbitHairline()
                Button {
                    showAllLines.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showAllLines ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                        Text(showAllLines ? OrbitL10n.tr("Show fewer lines") : OrbitL10n.fmt("Show all %d lines", effectiveLineCount))
                            .font(OrbitTypography.meta(.medium))
                    }
                    .foregroundStyle(palette.primary)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(palette.code)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func copyCode() {
        UIPasteboard.general.string = rawCode
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeOut(duration: 0.15)) {
            copied = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            withAnimation(.easeIn(duration: 0.2)) {
                copied = false
            }
        }
    }

    private func codeUIFont(bold: Bool, italic: Bool) -> UIFont {
        let base = UIFont.monospacedSystemFont(ofSize: 12, weight: bold ? .semibold : .regular)
        guard italic,
              let desc = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic)) else {
            return base
        }
        return UIFont(descriptor: desc, size: 12)
    }

    private func codeParagraphStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = OrbitTypography.metaLineSpacing
        return p
    }

    private func linePrefix(index: Int, widthDigits: Int) -> String {
        let num = "\(index + 1)"
        let pad = max(0, widthDigits - num.count)
        return String(repeating: " ", count: pad) + num + "  "
    }

    private func cachedCode(
        kindTag: String,
        visibleCount: Int,
        includeLineNumbers: Bool,
        fallbackKey: String,
        build: () -> NSAttributedString
    ) -> NSAttributedString {
        if let rk = rowKey, let bv = blockVersion {
            return OrbitStyledTextCache.shared.styledCode(
                rowKey: "\(kindTag):\(rk)",
                blockVersion: bv,
                showLineNumbers: includeLineNumbers,
                visibleLineCount: visibleCount,
                isDark: palette.isDark,
                build: build
            )
        }
        return OrbitStyledTextCache.shared.attributedString(forKey: fallbackKey, build: build)
    }

    private func buildDiffCodeNSAttributed(fallbackLines: [String], maxLinesCount: Int, includeLineNumbers: Bool) -> NSAttributedString {
        let visibleCount = min(fallbackLines.count, maxLinesCount)
        let key = "codediff:\(palette.isDark ? 1 : 0):\(includeLineNumbers ? 1 : 0):\(visibleCount):\(rawCode.hashValue):\(rawCode.utf8.count)"
        return cachedCode(kindTag: "diff", visibleCount: visibleCount, includeLineNumbers: includeLineNumbers, fallbackKey: key) {
            let out = NSMutableAttributedString()
            let p = codeParagraphStyle()
            let baseFont = codeUIFont(bold: false, italic: false)
            let uiPrimary = UIColor(palette.fgPrimary)
            let uiMuted = UIColor(palette.fgMuted)
            let uiAdded = UIColor(palette.added)
            let uiRemoved = UIColor(palette.removed)
            let uiHunk = UIColor(palette.primary)
            let addBg = uiAdded.withAlphaComponent(0.10)
            let remBg = uiRemoved.withAlphaComponent(0.10)
            let digits = max(2, "\(fallbackLines.count)".count)

            for idx in 0..<visibleCount {
                if idx > 0 {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: p]))
                }
                let rawLine = fallbackLines[idx]
                let isAdd = rawLine.hasPrefix("+") && !rawLine.hasPrefix("+++")
                let isRem = rawLine.hasPrefix("-") && !rawLine.hasPrefix("---")
                let isHunk = rawLine.hasPrefix("@@")
                let fg: UIColor = isAdd ? uiAdded : (isRem ? uiRemoved : (isHunk ? uiHunk : uiPrimary))
                let bg: UIColor? = isAdd ? addBg : (isRem ? remBg : nil)

                if includeLineNumbers {
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: baseFont,
                        .foregroundColor: uiMuted,
                        .paragraphStyle: p
                    ]
                    if let bg { attrs[.backgroundColor] = bg }
                    out.append(NSAttributedString(string: linePrefix(index: idx, widthDigits: digits), attributes: attrs))
                }
                var bodyAttrs: [NSAttributedString.Key: Any] = [
                    .font: baseFont,
                    .foregroundColor: fg,
                    .paragraphStyle: p
                ]
                if let bg { bodyAttrs[.backgroundColor] = bg }
                out.append(NSAttributedString(string: rawLine, attributes: bodyAttrs))
            }
            return out
        }
    }

    private func buildFallbackCodeNSAttributed(fallbackLines: [String], maxLinesCount: Int, includeLineNumbers: Bool) -> NSAttributedString {
        let visibleCount = min(fallbackLines.count, maxLinesCount)
        let key = "codefb:\(palette.isDark ? 1 : 0):\(includeLineNumbers ? 1 : 0):\(visibleCount):\(rawCode.hashValue):\(rawCode.utf8.count)"
        return cachedCode(kindTag: "fb", visibleCount: visibleCount, includeLineNumbers: includeLineNumbers, fallbackKey: key) {
            if !includeLineNumbers && visibleCount >= fallbackLines.count {
                return NSAttributedString(
                    string: rawCode.hasSuffix("\n") ? String(rawCode.dropLast()) : rawCode,
                    attributes: [
                        .font: codeUIFont(bold: false, italic: false),
                        .foregroundColor: UIColor(palette.fgPrimary),
                        .paragraphStyle: codeParagraphStyle()
                    ]
                )
            }
            let out = NSMutableAttributedString()
            let p = codeParagraphStyle()
            let baseFont = codeUIFont(bold: false, italic: false)
            let uiPrimary = UIColor(palette.fgPrimary)
            let uiMuted = UIColor(palette.fgMuted)
            let digits = max(2, "\(fallbackLines.count)".count)
            for idx in 0..<visibleCount {
                if idx > 0 {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: p]))
                }
                if includeLineNumbers {
                    out.append(NSAttributedString(
                        string: linePrefix(index: idx, widthDigits: digits),
                        attributes: [.font: baseFont, .foregroundColor: uiMuted, .paragraphStyle: p]
                    ))
                }
                out.append(NSAttributedString(
                    string: fallbackLines[idx],
                    attributes: [.font: baseFont, .foregroundColor: uiPrimary, .paragraphStyle: p]
                ))
            }
            return out
        }
    }

    private func buildHighlightedCodeNSAttributed(maxLinesCount: Int, includeLineNumbers: Bool) -> NSAttributedString {
        let visibleCount = min(lines.count, maxLinesCount)
        var hasher = Hasher()
        hasher.combine(palette.isDark)
        hasher.combine(includeLineNumbers)
        hasher.combine(visibleCount)
        hasher.combine(lines.count)
        if let first = lines.first { hasher.combine(first) }
        if let last = lines.last { hasher.combine(last) }
        let key = "codehl:\(lines.count):\(visibleCount):\(hasher.finalize())"
        return cachedCode(kindTag: "hl", visibleCount: visibleCount, includeLineNumbers: includeLineNumbers, fallbackKey: key) {
            let out = NSMutableAttributedString()
            let p = codeParagraphStyle()
            let baseFont = codeUIFont(bold: false, italic: false)
            let uiPrimary = UIColor(palette.fgPrimary)
            let uiMuted = UIColor(palette.fgMuted)
            let digits = max(2, "\(lines.count)".count)

            for idx in 0..<visibleCount {
                let line = lines[idx]
                if idx > 0 {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: p]))
                }
                if includeLineNumbers {
                    out.append(NSAttributedString(
                        string: linePrefix(index: idx, widthDigits: digits),
                        attributes: [.font: baseFont, .foregroundColor: uiMuted, .paragraphStyle: p]
                    ))
                }
                for token in line.tokens {
                    let fg = token.fgHex.isEmpty ? uiPrimary : UIColor(adjustedTokenColor(hex: token.fgHex))
                    out.append(NSAttributedString(
                        string: token.text,
                        attributes: [
                            .font: codeUIFont(bold: token.bold, italic: token.italic),
                            .foregroundColor: fg,
                            .paragraphStyle: p
                        ]
                    ))
                }
            }
            return out
        }
    }

    private func adjustedTokenColor(hex: String) -> Color {
        OrbitStyledTextCache.shared.cachedColor(hex: hex, isDark: palette.isDark, fallback: palette.fgPrimary)
    }
}
