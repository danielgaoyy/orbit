import Foundation

// MARK: - CommonMark-Aware Inline Artifact Directives (`inline-artifact-directives.ts`)

public struct OrbitParsedInlineArtifactDirective: Equatable, Hashable, Sendable {
    public let id: String?
    public let title: String?
    public let resourceUri: String?
    /// UTF-16 offset into the source message text.
    public let index: Int

    public init(id: String?, title: String?, resourceUri: String?, index: Int) {
        self.id = id
        self.title = title
        self.resourceUri = resourceUri
        self.index = index
    }
}

public enum OrbitInlineArtifactDirectives {
    private static let orbitArtifactTagBytes: [UInt8] = Array("<orbit-artifact".utf8)
    private static let agentEmbedTagBytes: [UInt8] = Array("<agent-embed".utf8)
    private static let orbitArtifactTagUnits: [UInt16] = Array("<orbit-artifact".utf16)
    private static let agentEmbedTagUnits: [UInt16] = Array("<agent-embed".utf16)

    private static func isAsciiSpace(_ unit: UInt16) -> Bool {
        unit == 32 || unit == 9 || unit == 10 || unit == 13 || unit == 11 || unit == 12
    }

    private static func asciiLower(_ unit: UInt16) -> UInt16 {
        (unit >= 65 && unit <= 90) ? (unit + 32) : unit
    }

    private static func findQuotedTagEnd(in units: [UInt16], start: Int, maxLen: Int = 4096) -> Int? {
        var quote: UInt16?
        let end = min(units.count, start + maxLen)
        var i = start
        while i < end {
            let ch = units[i]
            if let activeQuote = quote {
                if ch == activeQuote { quote = nil }
            } else if ch == 34 /* " */ || ch == 39 /* ' */ {
                quote = ch
            } else if ch == 62 /* > */ {
                return i
            }
            i += 1
        }
        return nil
    }

    private static func parseDirectiveAttributes(in units: [UInt16], start: Int, end: Int) -> [String: String] {
        var attrs: [String: String] = [:]
        var i = start

        func slice(_ s: Int, _ e: Int) -> String {
            String(decoding: units[s..<e], as: UTF16.self)
        }

        while i < end {
            while i < end && isAsciiSpace(units[i]) { i += 1 }
            if i >= end { break }
            let keyStart = i
            while i < end && !isAsciiSpace(units[i]) && units[i] != 61 /* = */ && units[i] != 47 /* / */ {
                i += 1
            }
            let key = slice(keyStart, i).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key.isEmpty {
                i += 1
                continue
            }
            while i < end && isAsciiSpace(units[i]) { i += 1 }
            if i >= end || units[i] != 61 /* = */ {
                attrs[key] = "true"
                continue
            }
            i += 1
            while i < end && isAsciiSpace(units[i]) { i += 1 }
            if i >= end { break }
            let val: String
            if units[i] == 34 /* " */ || units[i] == 39 /* ' */ {
                let q = units[i]
                i += 1
                let valStart = i
                while i < end && units[i] != q { i += 1 }
                val = slice(valStart, i)
                if i < end { i += 1 }
            } else {
                let valStart = i
                while i < end && !isAsciiSpace(units[i]) { i += 1 }
                val = slice(valStart, i)
            }
            attrs[key] = val
        }
        return attrs
    }

    private static func matchesTagAt(_ units: [UInt16], index: Int, needleLower: [UInt16]) -> Bool {
        let len = needleLower.count
        guard index + len <= units.count else { return false }
        for offset in 0..<len {
            if asciiLower(units[index + offset]) != needleLower[offset] {
                return false
            }
        }
        let afterPos = index + len
        if afterPos >= units.count {
            return true
        }
        let after = units[afterPos]
        return isAsciiSpace(after) || after == 62 /* > */ || after == 47 /* / */
    }

    /// Zero-allocation ASCII case-insensitive substring probe so 30Hz streaming prose skips
    /// allocating any UTF-16 buffer when no directive tag is present.
    private static func containsAsciiCaseInsensitive(_ haystack: String, needleAsciiLower: [UInt8]) -> Bool {
        let utf8 = haystack.utf8
        let n = needleAsciiLower.count
        guard n > 0, utf8.count >= n else { return false }
        let firstNeedle = needleAsciiLower[0]
        var start = utf8.startIndex
        var remaining = utf8.count
        while remaining >= n {
            var b = utf8[start]
            if b >= 65 && b <= 90 { b &+= 32 }
            if b == firstNeedle {
                var idx = utf8.index(after: start)
                var j = 1
                var matched = true
                while j < n {
                    var cb = utf8[idx]
                    if cb >= 65 && cb <= 90 { cb &+= 32 }
                    if cb != needleAsciiLower[j] {
                        matched = false
                        break
                    }
                    idx = utf8.index(after: idx)
                    j += 1
                }
                if matched { return true }
            }
            start = utf8.index(after: start)
            remaining -= 1
        }
        return false
    }

    /// Advances past a single newline (`\r\n`, `\n`, or `\r`) at `idx` in `units`.
    private static func indexAfterNewline(_ units: [UInt16], at idx: Int) -> Int {
        guard idx < units.count else { return idx }
        if units[idx] == 13 /* \r */ {
            return (idx + 1 < units.count && units[idx + 1] == 10 /* \n */) ? (idx + 2) : (idx + 1)
        }
        if units[idx] == 10 /* \n */ {
            return idx + 1
        }
        return idx
    }

    /// Extracts `<orbit-artifact>` / `<agent-embed>` directives in a single UTF-16 pass,
    /// skipping CommonMark fenced code blocks and inline backtick spans (stopping inline
    /// backtick scans at `\n\n` paragraph breaks).
    public static func extract(from text: String) -> [OrbitParsedInlineArtifactDirective] {
        guard containsAsciiCaseInsensitive(text, needleAsciiLower: orbitArtifactTagBytes)
            || containsAsciiCaseInsensitive(text, needleAsciiLower: agentEmbedTagBytes) else {
            return []
        }

        let units = Array(text.utf16)
        let count = units.count
        var out: [OrbitParsedInlineArtifactDirective] = []
        var i = 0
        var atLineStart = true

        while i < count && out.count < 16 {
            if atLineStart {
                var p = i
                while p < count && (units[p] == 32 /* ' ' */ || units[p] == 9 /* '\t' */) {
                    p += 1
                }
                if p < count && (units[p] == 96 /* ` */ || units[p] == 126 /* ~ */) {
                    let fenceChar = units[p]
                    var q = p
                    while q < count && units[q] == fenceChar { q += 1 }
                    let fenceLen = q - p
                    var lineEnd = q
                    var hasBacktickInInfo = false
                    while lineEnd < count && units[lineEnd] != 10 && units[lineEnd] != 13 {
                        if units[lineEnd] == 96 { hasBacktickInInfo = true }
                        lineEnd += 1
                    }
                    if fenceLen >= 3 && !(fenceChar == 96 && hasBacktickInInfo) {
                        i = indexAfterNewline(units, at: lineEnd)
                        // Skip fenced block lines until a matching closing fence or EOF.
                        while i < count {
                            var lp = i
                            while lp < count && (units[lp] == 32 || units[lp] == 9) { lp += 1 }
                            var lq = lp
                            while lq < count && units[lq] == fenceChar { lq += 1 }
                            let closeRun = lq - lp
                            var closeLineEnd = lq
                            var onlySpacesAfter = true
                            while closeLineEnd < count && units[closeLineEnd] != 10 && units[closeLineEnd] != 13 {
                                if units[closeLineEnd] != 32 && units[closeLineEnd] != 9 {
                                    onlySpacesAfter = false
                                }
                                closeLineEnd += 1
                            }
                            i = indexAfterNewline(units, at: closeLineEnd)
                            if closeRun >= fenceLen && onlySpacesAfter {
                                break
                            }
                        }
                        atLineStart = true
                        continue
                    }
                }
                atLineStart = false
            }

            let unit = units[i]
            if unit == 13 /* \r */ || unit == 10 /* \n */ {
                i = indexAfterNewline(units, at: i)
                atLineStart = true
                continue
            }

            if unit == 96 /* ` */ {
                let openStart = i
                while i < count && units[i] == 96 { i += 1 }
                let tickLen = i - openStart
                var scan = i
                var closeEnd = -1
                while scan < count {
                    let su = units[scan]
                    if su == 96 {
                        let runStart = scan
                        while scan < count && units[scan] == 96 { scan += 1 }
                        if scan - runStart == tickLen {
                            closeEnd = scan
                            break
                        }
                    } else if su == 13 || su == 10 {
                        let afterFirstNl = indexAfterNewline(units, at: scan)
                        var blankCheck = afterFirstNl
                        while blankCheck < count && (units[blankCheck] == 32 || units[blankCheck] == 9) {
                            blankCheck += 1
                        }
                        if blankCheck < count && (units[blankCheck] == 13 || units[blankCheck] == 10) {
                            // Blank-line paragraph break terminates unclosed inline backtick scan.
                            break
                        }
                        scan = afterFirstNl
                    } else {
                        scan += 1
                    }
                }
                if closeEnd != -1 {
                    i = closeEnd
                }
                continue
            }

            if unit == 60 /* < */ {
                let matchedTagLen: Int
                if matchesTagAt(units, index: i, needleLower: orbitArtifactTagUnits) {
                    matchedTagLen = orbitArtifactTagUnits.count
                } else if matchesTagAt(units, index: i, needleLower: agentEmbedTagUnits) {
                    matchedTagLen = agentEmbedTagUnits.count
                } else {
                    matchedTagLen = 0
                }
                if matchedTagLen > 0 {
                    let attrStart = i + matchedTagLen
                    guard let tagEnd = findQuotedTagEnd(in: units, start: attrStart) else {
                        i = attrStart
                        continue
                    }
                    let attrs = parseDirectiveAttributes(in: units, start: attrStart, end: tagEnd)
                    func pick(_ keys: String...) -> String? {
                        for key in keys {
                            if let val = attrs[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                                return val
                            }
                        }
                        return nil
                    }
                    out.append(
                        OrbitParsedInlineArtifactDirective(
                            id: pick("id", "artifact_id"),
                            title: pick("title", "name"),
                            resourceUri: pick("resource_uri", "resourceuri", "uri", "src"),
                            index: i
                        )
                    )
                    i = tagEnd + 1
                    continue
                }
            }

            i += 1
        }
        return out
    }
}

// MARK: - Link Target Parser & Suffix Resolution (`apps/desktop/src/lib/file-links.ts`)

public enum OrbitParsedLinkTarget: Equatable, Hashable, Sendable {
    case anchor(fragment: String)
    case external(url: String)
    case browser(url: String)
    case file(rawPath: String, startLine: Int?, endLine: Int?, column: Int?)
}

public enum OrbitLinkTargetParser {
    private static let disallowedSchemes: Set<String> = [
        "javascript:", "data:", "vbscript:", "blob:", "about:",
    ]
    private static let editorFileSchemes: Set<String> = [
        "vscode:", "vscode-insiders:", "zed:", "cursor:",
    ]
    private static let lineHashRegex = try? NSRegularExpression(
        pattern: #"^L?(\d+)(?:[C:](\d+))?(?:\s*[-–—]\s*L?(\d+)(?:[C:](\d+))?)?$"#,
        options: [.caseInsensitive]
    )
    private static let rangeColonRegex = try? NSRegularExpression(
        pattern: #"^(.*?):L?(\d+)(?::(\d+))?\s*[-–—]\s*L?(\d+)(?::(\d+))?$"#,
        options: [.caseInsensitive]
    )
    private static let lineColRegex = try? NSRegularExpression(
        pattern: #"^(.*?):L?(\d+):(\d+)$"#,
        options: [.caseInsensitive]
    )
    private static let singleLineRegex = try? NSRegularExpression(
        pattern: #"^(.*?):L?(\d+)$"#,
        options: [.caseInsensitive]
    )
    private static let schemeRegex = try? NSRegularExpression(
        pattern: #"^([a-zA-Z][a-zA-Z0-9+.-]*):"#
    )

    private static func safeDecodePercent(_ value: String) -> String {
        guard value.contains("%") else { return value }
        return value.removingPercentEncoding ?? value
    }

    private static func parsePositiveInt(_ raw: String?) -> Int? {
        guard let raw, let n = Int(raw), n > 0 else { return nil }
        return n
    }

    public static func normalizeLineRange(
        startLine: Int?,
        endLine: Int?
    ) -> (startLine: Int?, endLine: Int?) {
        let start = (startLine ?? 0) > 0 ? startLine : nil
        let end = (endLine ?? 0) > 0 ? endLine : nil
        guard let s = start else {
            return end != nil ? (end, nil) : (nil, nil)
        }
        guard let e = end, e != s else {
            return (s, nil)
        }
        return e > s ? (s, e) : (e, s)
    }

    public static func formatLineRangeLabel(startLine: Int?, endLine: Int?) -> String? {
        let range = normalizeLineRange(startLine: startLine, endLine: endLine)
        guard let start = range.startLine else { return nil }
        if let end = range.endLine, end > start {
            return "L\(start)–\(end)"
        }
        return "L\(start)"
    }

    private static func parseLineHash(_ rawHash: String) -> (startLine: Int?, endLine: Int?, column: Int?)? {
        let hash = rawHash.hasPrefix("#") ? String(rawHash.dropFirst()) : rawHash
        let trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let regex = lineHashRegex else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, options: [], range: range),
              let startRange = Range(match.range(at: 1), in: trimmed),
              let start = parsePositiveInt(String(trimmed[startRange]))
        else {
            return nil
        }
        let col: Int? = match.range(at: 2).location != NSNotFound
            ? Range(match.range(at: 2), in: trimmed).flatMap { parsePositiveInt(String(trimmed[$0])) }
            : nil
        let end: Int? = match.range(at: 3).location != NSNotFound
            ? Range(match.range(at: 3), in: trimmed).flatMap { parsePositiveInt(String(trimmed[$0])) }
            : nil
        let norm = normalizeLineRange(startLine: start, endLine: end)
        return (norm.startLine, norm.endLine, col)
    }

    private static func stripPathLineSuffix(
        _ rawPath: String
    ) -> (path: String, startLine: Int?, endLine: Int?, column: Int?) {
        if let hashIdx = rawPath.firstIndex(of: "#"), hashIdx > rawPath.startIndex {
            let base = String(rawPath[..<hashIdx])
            let fragment = String(rawPath[rawPath.index(after: hashIdx)...])
            let hashRange = parseLineHash(fragment)
            let stripped = stripPathLineSuffix(base)
            if let hashRange {
                return (stripped.path, hashRange.startLine, hashRange.endLine, hashRange.column)
            }
            return stripped
        }

        let nsRange = NSRange(rawPath.startIndex..<rawPath.endIndex, in: rawPath)

        if let regex = rangeColonRegex,
           let match = regex.firstMatch(in: rawPath, options: [], range: nsRange),
           let pathRange = Range(match.range(at: 1), in: rawPath),
           !rawPath[pathRange].isEmpty,
           let startRange = Range(match.range(at: 2), in: rawPath),
           let start = parsePositiveInt(String(rawPath[startRange]))
        {
            let col: Int? = match.range(at: 3).location != NSNotFound
                ? Range(match.range(at: 3), in: rawPath).flatMap { parsePositiveInt(String(rawPath[$0])) }
                : nil
            let end: Int? = match.range(at: 4).location != NSNotFound
                ? Range(match.range(at: 4), in: rawPath).flatMap { parsePositiveInt(String(rawPath[$0])) }
                : nil
            let norm = normalizeLineRange(startLine: start, endLine: end)
            return (String(rawPath[pathRange]), norm.startLine, norm.endLine, col)
        }

        if let regex = lineColRegex,
           let match = regex.firstMatch(in: rawPath, options: [], range: nsRange),
           let pathRange = Range(match.range(at: 1), in: rawPath),
           !rawPath[pathRange].isEmpty,
           let startRange = Range(match.range(at: 2), in: rawPath),
           let colRange = Range(match.range(at: 3), in: rawPath),
           let start = parsePositiveInt(String(rawPath[startRange]))
        {
            let col = parsePositiveInt(String(rawPath[colRange]))
            return (String(rawPath[pathRange]), start, nil, col)
        }

        if let regex = singleLineRegex,
           let match = regex.firstMatch(in: rawPath, options: [], range: nsRange),
           let pathRange = Range(match.range(at: 1), in: rawPath),
           !rawPath[pathRange].isEmpty,
           let startRange = Range(match.range(at: 2), in: rawPath),
           let start = parsePositiveInt(String(rawPath[startRange]))
        {
            return (String(rawPath[pathRange]), start, nil, nil)
        }

        return (rawPath, nil, nil, nil)
    }

    private static func isLocalHostname(_ hostname: String) -> Bool {
        let host = hostname.lowercased()
        return host == "localhost"
            || host == "127.0.0.1"
            || host == "0.0.0.0"
            || host == "::1"
            || host == "[::1]"
            || host.hasSuffix(".localhost")
    }

    private static func hasWindowsDrivePrefix(_ value: String) -> Bool {
        let chars = Array(value)
        guard chars.count >= 3, chars[0].isASCII && chars[0].isLetter, chars[1] == ":" else {
            return false
        }
        return chars[2] == "/" || chars[2] == "\\"
    }

    private static func stripLeadingSlashBeforeWindowsDrive(_ pathname: String) -> String {
        if pathname.hasPrefix("/") {
            let dropped = String(pathname.dropFirst())
            if hasWindowsDrivePrefix(dropped) {
                return dropped
            }
        }
        return pathname
    }

    public static func parse(_ rawHref: String) -> OrbitParsedLinkTarget? {
        var trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(#"\\?\unc\"#) {
            trimmed = "//" + trimmed.dropFirst(8)
        } else if trimmed.hasPrefix(#"\\?\"#) {
            trimmed = String(trimmed.dropFirst(4))
        }
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("#") {
            return .anchor(fragment: String(trimmed.dropFirst()))
        }

        let hasWinDrive = hasWindowsDrivePrefix(trimmed)
        if !hasWinDrive, let regex = schemeRegex {
            let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, options: [], range: nsRange),
               let schemeRange = Range(match.range(at: 1), in: trimmed)
            {
                let scheme = "\(trimmed[schemeRange].lowercased()):"
                if disallowedSchemes.contains(scheme)
                    || (scheme != "file:" && OrbitExternalLinkLogic.isDangerousScheme(trimmed)) {
                    return nil
                }
                if scheme == "mailto:" {
                    return .external(url: trimmed)
                }
                if scheme == "http:" || scheme == "https:" {
                    guard let comps = URLComponents(string: trimmed), let host = comps.host, !host.isEmpty else {
                        return nil
                    }
                    return isLocalHostname(host) ? .browser(url: trimmed) : .external(url: trimmed)
                }
                if scheme == "file:" {
                    if let comps = URLComponents(string: trimmed) {
                        let hashInfo = comps.fragment.flatMap { parseLineHash($0) }
                        var pathname = safeDecodePercent(comps.percentEncodedPath)
                        if let host = comps.host, !host.isEmpty, host.lowercased() != "localhost" {
                            pathname = "//\(host)\(pathname)"
                        }
                        pathname = stripLeadingSlashBeforeWindowsDrive(pathname)
                        let stripped = stripPathLineSuffix(pathname)
                        let range = normalizeLineRange(
                            startLine: hashInfo?.startLine ?? stripped.startLine,
                            endLine: hashInfo?.endLine ?? stripped.endLine
                        )
                        guard !stripped.path.isEmpty else { return nil }
                        return .file(
                            rawPath: stripped.path,
                            startLine: range.startLine,
                            endLine: range.endLine,
                            column: hashInfo?.column ?? stripped.column
                        )
                    } else {
                        let lowerTrimmed = trimmed.lowercased()
                        let prefixLen = lowerTrimmed.hasPrefix("file://") ? "file://".count : "file:".count
                        let withoutPrefix = safeDecodePercent(String(trimmed.dropFirst(prefixLen)))
                        let stripped = stripPathLineSuffix(withoutPrefix)
                        guard !stripped.path.isEmpty else { return nil }
                        return .file(
                            rawPath: stripped.path,
                            startLine: stripped.startLine,
                            endLine: stripped.endLine,
                            column: stripped.column
                        )
                    }
                }
                if editorFileSchemes.contains(scheme) {
                    guard let comps = URLComponents(string: trimmed),
                          comps.host?.lowercased() == "file"
                    else {
                        return nil
                    }
                    let hashInfo = comps.fragment.flatMap { parseLineHash($0) }
                    var pathname = safeDecodePercent(comps.percentEncodedPath)
                    if pathname.hasPrefix("//") {
                        pathname = String(pathname.dropFirst())
                    }
                    pathname = stripLeadingSlashBeforeWindowsDrive(pathname)
                    let stripped = stripPathLineSuffix(pathname)
                    let range = normalizeLineRange(
                        startLine: hashInfo?.startLine ?? stripped.startLine,
                        endLine: hashInfo?.endLine ?? stripped.endLine
                    )
                    guard !stripped.path.isEmpty else { return nil }
                    return .file(
                        rawPath: stripped.path,
                        startLine: range.startLine,
                        endLine: range.endLine,
                        column: hashInfo?.column ?? stripped.column
                    )
                }
                if trimmed.contains("://") {
                    return nil
                }
            }
        }

        let stripped = stripPathLineSuffix(trimmed)
        let decodedPath = safeDecodePercent(stripped.path).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decodedPath.isEmpty else { return nil }
        return .file(
            rawPath: decodedPath,
            startLine: stripped.startLine,
            endLine: stripped.endLine,
            column: stripped.column
        )
    }

    private static func slashPath(_ value: String) -> String {
        var s = value.replacingOccurrences(of: "\\", with: "/")
        if s.lowercased().hasPrefix("//?/unc/") {
            s = "//" + s.dropFirst(8)
        } else if s.hasPrefix("//?/") && hasWindowsDrivePrefix(String(s.dropFirst(4))) {
            s = String(s.dropFirst(4))
        }
        return s
    }

    private static func isAbsoluteHostPath(_ value: String) -> Bool {
        let s = slashPath(value)
        return s.hasPrefix("/") || hasWindowsDrivePrefix(s)
    }

    private static func normalizeHostPath(_ value: String) -> String {
        let path = slashPath(value)
        let root: String
        if path.hasPrefix("~/") {
            root = "~/"
        } else if hasWindowsDrivePrefix(path) {
            root = String(path.prefix(3))
        } else if path.hasPrefix("//") {
            let parts = path.dropFirst(2).split(separator: "/", omittingEmptySubsequences: true)
            if parts.count >= 2 {
                root = "//\(parts[0])/\(parts[1])/"
            } else {
                root = "//"
            }
        } else if path.hasPrefix("/") {
            root = "/"
        } else {
            root = ""
        }

        let tail = String(path.dropFirst(min(root.count, path.count)))
        var parts: [String] = []
        for seg in tail.split(separator: "/", omittingEmptySubsequences: true) {
            let s = String(seg)
            if s == "." { continue }
            if s == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if root.isEmpty {
                    parts.append(s)
                }
            } else {
                parts.append(s)
            }
        }
        return root + parts.joined(separator: "/")
    }

    public static func resolvePathAgainstBase(
        linkPath: String,
        baseFilePath: String?
    ) -> (direct: String, fallback: String) {
        let path = slashPath(linkPath.trimmingCharacters(in: .whitespacesAndNewlines))
        let clean = isAbsoluteHostPath(path) ? normalizeHostPath(path) : path
        let base = slashPath(baseFilePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        guard let slashIdx = base.lastIndex(of: "/"),
              !isAbsoluteHostPath(clean),
              !clean.hasPrefix("~/")
        else {
            return (clean, clean)
        }
        let prefix = String(base[...slashIdx])
        let direct = normalizeHostPath(prefix + clean)
        return (direct.isEmpty ? clean : direct, clean)
    }

    public static func normalizeWorkspacePathCandidate(_ rawPath: String, cwd: String? = nil) -> String {
        let path = slashPath(rawPath.trimmingCharacters(in: .whitespacesAndNewlines))
        let clean = isAbsoluteHostPath(path) ? normalizeHostPath(path) : path
        guard !clean.isEmpty else { return clean }
        if clean.hasPrefix("./") {
            return String(clean.dropFirst(2))
        }
        if let cwd, cwd != "~" {
            var cleanCwd = slashPath(cwd.trimmingCharacters(in: .whitespacesAndNewlines))
            while cleanCwd.hasSuffix("/") { cleanCwd.removeLast() }
            if !cleanCwd.isEmpty {
                let caseInsensitive = hasWindowsDrivePrefix(cleanCwd) || cleanCwd.hasPrefix("//")
                let candidateKey = caseInsensitive ? clean.lowercased() : clean
                let prefixKey = (caseInsensitive ? cleanCwd.lowercased() : cleanCwd) + "/"
                if candidateKey.hasPrefix(prefixKey) {
                    return String(clean.dropFirst(cleanCwd.count + 1))
                }
            }
        }
        return clean
    }

    /// Finds a unique workspace file matching `candidate` exactly or by `/<candidate>` suffix.
    public static func resolveUniqueWorkspaceFileSuffix(
        candidate: String,
        workspaceFiles: [String]
    ) -> String? {
        guard !workspaceFiles.isEmpty else { return nil }
        var clean = candidate
        if clean.hasPrefix("./") { clean = String(clean.dropFirst(2)) }
        while clean.hasPrefix("/") { clean.removeFirst() }
        guard !clean.isEmpty else { return nil }

        if workspaceFiles.contains(clean) {
            return clean
        }

        let suffix = "/\(clean)"
        var matched: String?
        for file in workspaceFiles {
            if file == clean || file.hasSuffix(suffix) {
                if let existing = matched, existing != file {
                    return nil // Ambiguous suffix
                }
                matched = file
            }
        }
        return matched
    }
}
