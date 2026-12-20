import Foundation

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
