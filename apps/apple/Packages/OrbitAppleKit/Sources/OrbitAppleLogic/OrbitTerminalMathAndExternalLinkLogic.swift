import Foundation

public enum OrbitSearchHighlightLogic {
    public struct Segment: Equatable, Sendable {
        public let text: String
        public let highlighted: Bool
        public init(text: String, highlighted: Bool) {
            self.text = text
            self.highlighted = highlighted
        }
    }

    /// Parses `<mark>...</mark>` HTML highlight tags returned by SQLite FTS5 `snippet()`.
    public static func segments(from raw: String) -> [Segment] {
        guard raw.contains("<mark>") else {
            return raw.isEmpty ? [] : [Segment(text: raw, highlighted: false)]
        }
        var out: [Segment] = []
        var idx = raw.startIndex
        while idx < raw.endIndex {
            if let openRange = raw.range(of: "<mark>", range: idx..<raw.endIndex) {
                if openRange.lowerBound > idx {
                    out.append(Segment(text: String(raw[idx..<openRange.lowerBound]), highlighted: false))
                }
                if let closeRange = raw.range(of: "</mark>", range: openRange.upperBound..<raw.endIndex) {
                    let hit = String(raw[openRange.upperBound..<closeRange.lowerBound])
                    if !hit.isEmpty {
                        out.append(Segment(text: hit, highlighted: true))
                    }
                    idx = closeRange.upperBound
                } else {
                    let rest = String(raw[openRange.upperBound..<raw.endIndex])
                        .replacingOccurrences(of: "</mark>", with: "")
                    if !rest.isEmpty {
                        out.append(Segment(text: rest, highlighted: true))
                    }
                    break
                }
            } else {
                let tail = String(raw[idx..<raw.endIndex])
                    .replacingOccurrences(of: "</mark>", with: "")
                if !tail.isEmpty {
                    out.append(Segment(text: tail, highlighted: false))
                }
                break
            }
        }
        return out
    }
}

public enum OrbitEndpointLogic {
    /// Strips Clash/Surge RFC 2544 fake-IP TUN (`198.18.*` / `198.19.*`) and link-local `169.254.*`
    /// endpoints when genuine LAN endpoints exist.
    public static func sanitizeDirectEndpoints(_ endpoints: [String]) -> [String] {
        let cleaned = endpoints.filter { ep in
            let lower = ep.lowercased()
            return !lower.contains("198.18.")
                && !lower.contains("198.19.")
                && !lower.contains("169.254.")
        }
        return cleaned.isEmpty ? endpoints : cleaned
    }

    /// Extracts compact host:port disambiguation label when multiple hosts share the same displayName.
    public static func disambiguationSuffix(
        hostId: String,
        remotePort: UInt16,
        directEndpoints: [String]
    ) -> String {
        if let first = sanitizeDirectEndpoints(directEndpoints).first,
           let url = URL(string: first),
           let h = url.host, !h.isEmpty {
            let p = url.port ?? Int(remotePort)
            return "\(h):\(p)"
        }
        return ":\(remotePort) · \(String(hostId.prefix(6)))"
    }
}

public enum OrbitTerminalScrollbackLogic {
    public static let defaultMaxLines = 5000

    /// Merges newly visible terminal screen rows into bounded scrollback history, preserving scrolled-off prefix
    /// lines and clamping the buffer to `maxLines` lines.
    public static func merge(
        history: [String],
        visibleLines: [String],
        windowRows: Int,
        maxLines: Int = defaultMaxLines
    ) -> [String] {
        guard !visibleLines.isEmpty else { return history }
        let safeWindowRows = max(1, windowRows)
        var next = history
        if next.isEmpty {
            next = visibleLines
        } else {
            let maxOverlap = min(next.count, visibleLines.count)
            var matchedOverlap = 0
            if maxOverlap > 0 {
                let firstVisible = visibleLines[0]
                for overlap in stride(from: maxOverlap, through: 1, by: -1) {
                    guard next[next.count - overlap] == firstVisible else { continue }
                    if next.suffix(overlap).elementsEqual(visibleLines.prefix(overlap)) {
                        matchedOverlap = overlap
                        break
                    }
                }
            }
            if matchedOverlap > 0 {
                next.append(contentsOf: visibleLines.dropFirst(matchedOverlap))
            } else if next.count > safeWindowRows {
                let prefixCount = next.count - safeWindowRows
                let prefix = Array(next.prefix(prefixCount))
                let prevScreen = Array(next.suffix(safeWindowRows))
                if let firstNew = visibleLines.first,
                   !firstNew.isEmpty,
                   let shiftIdx = prevScreen.firstIndex(of: firstNew),
                   shiftIdx > 0 {
                    var combined = prefix
                    combined.append(contentsOf: prevScreen.prefix(shiftIdx))
                    combined.append(contentsOf: visibleLines)
                    next = combined
                } else if prevScreen != visibleLines {
                    next = prefix + visibleLines
                }
            } else if next != visibleLines {
                next = visibleLines
            }
        }
        let effectiveLimit = max(1, maxLines)
        if next.count > effectiveLimit {
            next = Array(next.suffix(effectiveLimit))
        }
        return next
    }
}

public enum OrbitMathFormatter {
    private static let commandSymbols: [String: String] = [
        "infty": "∞", "partial": "∂", "nabla": "∇",
        "sum": "∑", "prod": "∏", "int": "∫",
        "sqrt": "√", "pm": "±", "mp": "∓",
        "times": "×", "cdot": "·", "div": "÷",
        "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥",
        "neq": "≠", "ne": "≠", "approx": "≈", "equiv": "≡",
        "propto": "∝", "rightarrow": "→", "leftarrow": "←",
        "leftrightarrow": "↔", "Rightarrow": "⇒", "Leftrightarrow": "⇔",
        "to": "→", "in": "∈", "notin": "∉",
        "subset": "⊂", "subseteq": "⊆", "cup": "∪", "cap": "∩",
        "forall": "∀", "exists": "∃",
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ",
        "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "lambda": "λ", "mu": "μ", "nu": "ν",
        "xi": "ξ", "pi": "π", "rho": "ρ", "sigma": "σ",
        "tau": "τ", "phi": "φ", "varphi": "φ", "chi": "χ",
        "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
        "Sigma": "∑", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "left": "", "right": "", "quad": "  ",
        ",": " ", ";": " "
    ]

    private static let textCommandNames: Set<String> = [
        "operatorname", "mathbf", "mathrm", "text"
    ]

    private static let superscripts: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
        "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "n": "ⁿ", "i": "ⁱ", "x": "ˣ", "k": "ᵏ", "T": "ᵀ"
    ]

    private static let subscripts: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
        "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
        "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "n": "ₙ", "x": "ₓ"
    ]

    private static let superscriptValues: Set<Character> = Set(superscripts.values)
    private static let subscriptValues: Set<Character> = Set(subscripts.values)

    /// Converts common LaTeX inline/display formulas into clean Unicode math typography
    /// without rendering raw backslashes or brace noise.
    public static func format(_ rawTex: String) -> String {
        var text = rawTex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return text }

        if text.contains("\\") {
            // Expand \frac{num}{den} and \text{...} before single-pass command replacement.
            text = replaceFrac(text)
            text = replaceTextCommands(text)
            text = replaceSymbols(text)
        }

        if text.contains("^") {
            text = replaceScripts(text, marker: "^", table: superscripts, scriptValues: superscriptValues)
        }
        if text.contains("_") {
            text = replaceScripts(text, marker: "_", table: subscripts, scriptValues: subscriptValues)
        }
        if text.contains("{") || text.contains("}") {
            text = text.replacingOccurrences(of: "{", with: "(")
            text = text.replacingOccurrences(of: "}", with: ")")
        }

        if text.contains("  ") {
            var collapsed = ""
            collapsed.reserveCapacity(text.count)
            var previousWasSpace = false
            for ch in text {
                if ch == " " {
                    if !previousWasSpace {
                        collapsed.append(ch)
                        previousWasSpace = true
                    }
                } else {
                    collapsed.append(ch)
                    previousWasSpace = false
                }
            }
            text = collapsed
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceSymbols(_ input: String) -> String {
        guard input.contains("\\") else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            let ch = input[i]
            if ch == "\\" {
                let next = input.index(after: i)
                guard next < input.endIndex else {
                    out.append(ch)
                    break
                }
                let first = input[next]
                if first.isASCII && first.isLetter {
                    var end = input.index(after: next)
                    while end < input.endIndex, input[end].isASCII && input[end].isLetter {
                        end = input.index(after: end)
                    }
                    let name = String(input[next..<end])
                    if let replacement = commandSymbols[name] {
                        out.append(contentsOf: replacement)
                    } else {
                        out.append(contentsOf: input[i..<end])
                    }
                    i = end
                    continue
                } else if let replacement = commandSymbols[String(first)] {
                    out.append(contentsOf: replacement)
                    i = input.index(after: next)
                    continue
                }
            }
            out.append(ch)
            i = input.index(after: i)
        }
        return out
    }

    private static func replaceTextCommands(_ input: String) -> String {
        guard input.contains("\\") else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            let ch = input[i]
            if ch == "\\" {
                let next = input.index(after: i)
                if next < input.endIndex, input[next].isASCII && input[next].isLetter {
                    var end = input.index(after: next)
                    while end < input.endIndex, input[end].isASCII && input[end].isLetter {
                        end = input.index(after: end)
                    }
                    let name = String(input[next..<end])
                    if textCommandNames.contains(name) {
                        var idx = end
                        while idx < input.endIndex && input[idx].isWhitespace {
                            idx = input.index(after: idx)
                        }
                        if idx < input.endIndex && input[idx] == "{",
                           let grp = extractBracedGroup(in: input, from: idx) {
                            let inner = replaceTextCommands(grp.content)
                            if let prev = out.last, !prev.isWhitespace && !inner.isEmpty {
                                out.append(" ")
                            }
                            out.append(contentsOf: inner)
                            i = grp.nextIndex
                            continue
                        }
                    }
                    out.append(contentsOf: input[i..<end])
                    i = end
                    continue
                }
            }
            out.append(ch)
            i = input.index(after: i)
        }
        return out
    }

    private static func replaceFrac(_ input: String) -> String {
        guard input.contains("\\frac") else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var searchStart = input.startIndex
        while searchStart < input.endIndex,
              let fracRange = input.range(of: "\\frac", range: searchStart..<input.endIndex) {
            if fracRange.upperBound < input.endIndex,
               input[fracRange.upperBound].isASCII && input[fracRange.upperBound].isLetter {
                out.append(contentsOf: input[searchStart..<fracRange.upperBound])
                searchStart = fracRange.upperBound
                continue
            }
            out.append(contentsOf: input[searchStart..<fracRange.lowerBound])
            var idx = fracRange.upperBound
            while idx < input.endIndex && input[idx].isWhitespace {
                idx = input.index(after: idx)
            }
            guard let num = extractBracedGroup(in: input, from: idx),
                  let den = extractBracedGroup(in: input, from: num.nextIndex) else {
                searchStart = fracRange.upperBound
                continue
            }
            let numExpanded = replaceFrac(num.content)
            let denExpanded = replaceFrac(den.content)
            let numStr = (numExpanded.count <= 3 && !numExpanded.contains("/")) ? numExpanded : "(\(numExpanded))"
            let denStr = (denExpanded.count <= 3 && !denExpanded.contains("/")) ? denExpanded : "(\(denExpanded))"
            out.append(contentsOf: "\(numStr)/\(denStr)")
            searchStart = den.nextIndex
        }
        if searchStart < input.endIndex {
            out.append(contentsOf: input[searchStart..<input.endIndex])
        }
        return out
    }

    private static func extractBracedGroup(in text: String, from start: String.Index) -> (content: String, nextIndex: String.Index)? {
        var idx = start
        while idx < text.endIndex && text[idx].isWhitespace {
            idx = text.index(after: idx)
        }
        guard idx < text.endIndex else { return nil }
        if text[idx] != "{" {
            let next = text.index(after: idx)
            return (String(text[idx]), next)
        }
        var depth = 0
        let contentStart = text.index(after: idx)
        var cursor = idx
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    let next = text.index(after: cursor)
                    return (String(text[contentStart..<cursor]), next)
                }
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private static func replaceScripts(
        _ input: String,
        marker: Character,
        table: [Character: Character],
        scriptValues: Set<Character>
    ) -> String {
        guard input.contains(marker) else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            let ch = input[i]
            if ch == marker {
                let nextIdx = input.index(after: i)
                if nextIdx < input.endIndex {
                    if input[nextIdx] == "{" {
                        if let grp = extractBracedGroup(in: input, from: nextIdx) {
                            let inner = replaceScripts(grp.content, marker: marker, table: table, scriptValues: scriptValues)
                            let converted: [Character?] = inner.map { c in
                                if let m = table[c] { return m }
                                if scriptValues.contains(c) { return c }
                                return nil
                            }
                            if converted.allSatisfy({ $0 != nil }) {
                                out.append(contentsOf: converted.compactMap { $0 })
                                i = grp.nextIndex
                                continue
                            } else {
                                out.append(ch)
                                out.append(contentsOf: inner.map { c in
                                    if let m = table[c] { return m }
                                    return c
                                })
                                i = grp.nextIndex
                                continue
                            }
                        }
                    } else if let mapped = table[input[nextIdx]] {
                        out.append(mapped)
                        i = input.index(after: nextIdx)
                        continue
                    }
                }
            }
            out.append(ch)
            i = input.index(after: i)
        }
        return out
    }
}

// MARK: - Host Connection Refresh Policy

public enum OrbitHostConnectionPhase: String, Equatable, Sendable {
    case onlineDirect = "online_direct"
    case onlineRelay = "online_relay"
    case connectingDirect = "connecting_direct"
    case connectingRelay = "connecting_relay"
    case disconnected = "disconnected"
}

public enum OrbitHostConnectionLogic {
    public static func isOnline(_ phase: OrbitHostConnectionPhase?) -> Bool {
        phase == .onlineDirect || phase == .onlineRelay
    }

    public static func isConnecting(_ phase: OrbitHostConnectionPhase?) -> Bool {
        phase == .connectingDirect || phase == .connectingRelay
    }

    /// Passive refreshes (pull-to-refresh, host switching) only initiate `connectHost`
    /// when a host is disconnected or unknown. Online and already-connecting hosts preserve
    /// their live encrypted session so in-band refresh requests run without re-handshaking.
    public static func shouldConnectOnRefresh(_ phase: OrbitHostConnectionPhase?) -> Bool {
        !isOnline(phase) && !isConnecting(phase)
    }
}

// MARK: - Multi-Host Fleet Health Summary (Sidebar Footer Pill)

public struct OrbitFleetHealthSummary: Equatable, Sendable {
    public let total: Int
    public let online: Int
    public let connecting: Int
    public let offline: Int
    public let shouldShowPill: Bool

    public init(total: Int, online: Int, connecting: Int, offline: Int, shouldShowPill: Bool) {
        self.total = total
        self.online = online
        self.connecting = connecting
        self.offline = offline
        self.shouldShowPill = shouldShowPill
    }
}

public enum OrbitFleetHealthLogic {
    public static func summarize(phases: [OrbitHostConnectionPhase]) -> OrbitFleetHealthSummary {
        var online = 0
        var connecting = 0
        var offline = 0
        for phase in phases {
            if OrbitHostConnectionLogic.isOnline(phase) {
                online += 1
            } else if OrbitHostConnectionLogic.isConnecting(phase) {
                connecting += 1
            } else {
                offline += 1
            }
        }
        let total = phases.count
        return OrbitFleetHealthSummary(
            total: total,
            online: online,
            connecting: connecting,
            offline: offline,
            shouldShowPill: total > 1 || offline > 0 || connecting > 0
        )
    }
}

// MARK: - Universal First-Principles External Link Classification & Routing

public enum OrbitExternalLinkMode: Equatable, Sendable {
    /// Probe OS-registered Universal Links first for public web URLs, then fall back to
    /// an in-app `SFSafariViewController` that preserves cookies, AutoFill, Passkeys, and
    /// does not dismiss currently presented Orbit modal sheets.
    case smart
    /// Skip Universal Links probe and in-app Safari; open directly in the default system browser.
    case externalBrowser
}

public enum OrbitExternalLinkClassification: Equatable, Sendable {
    case publicWeb
    case localOrPrivateWeb
    case nonWebScheme
    case unsupported
}

public enum OrbitExternalLinkLaunchStep: Equatable, Sendable {
    case universalLinkOnly
    case inAppSafari
    case systemBrowser
}

public enum OrbitExternalLinkLogic {
    private static let dangerousSchemes: Set<String> = [
        "javascript", "data", "vbscript", "blob", "file", "about", "intent",
        "content", "android.resource", "android-app",
        "applescript", "smb", "afp", "ssh", "sftp", "telnet", "vnc", "rdp",
        "ftp", "ftps", "itms-services", "x-man-page", "help", "orbit",
        "nfs", "cifs", "ldap", "ldaps", "dict", "jar", "view-source", "ms-msdt", "search-ms"
    ]

    private static let internalOrEditorSchemes: Set<String> = [
        "orbit-link", "orbit-math", "vscode", "vscode-insiders", "cursor", "zed"
    ]

    /// Strict allowlist of safe non-web external app schemes permitted for `scheme://...` launches.
    private static let safeAuthorityNonWebSchemes: Set<String> = [
        "facetime", "facetime-audio", "maps", "calshow",
        "slack", "xcode", "linear", "notion", "figma", "github-mac", "x-github-client",
        "discord", "zoommtg", "zoomus", "msteams", "tg", "whatsapp", "signal",
        "obsidian", "raycast", "things", "bear", "craftdocs", "itms-apps",
        "spotify", "music", "podcasts", "shortcuts", "notes", "reminders",
        "lark", "feishu", "dingtalk", "weixin", "wechat"
    ]

    private static let opaqueSafeNonWebSchemes: Set<String> = [
        "mailto", "tel", "sms", "smsto", "facetime", "facetime-audio", "geo", "calshow", "maps"
    ]

    public static func extractValidScheme(from rawUrl: String) -> String? {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colonIdx = trimmed.firstIndex(of: ":") else { return nil }
        let scheme = String(trimmed[..<colonIdx]).lowercased()
        // Reject single-letter prefixes (e.g. Windows drive `C:\...`) and non-RFC3986 characters.
        guard scheme.count > 1,
              let first = scheme.first,
              first.isASCII && first.isLetter,
              scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "." || $0 == "-") }) else {
            return nil
        }
        return scheme
    }

    public static func isDangerousScheme(_ rawUrl: String) -> Bool {
        guard let scheme = extractValidScheme(from: rawUrl) else { return false }
        return dangerousSchemes.contains(scheme)
    }

    /// Returns true strictly for allowlisted safe non-web external schemes (`mailto:`, `tel:`,
    /// `sms:`, `slack://`, `linear://`, `notion://`, `figma://`, `xcode://`, `github-mac://`, etc.)
    /// while blocking dangerous/arbitrary schemes (`applescript`, `smb`, `ssh`, `ftp`, `orbit`,
    /// `itms-services`, `x-man-page`, `help`, etc.), editor file schemes, and `file:line` suffixes.
    public static func isSafeNonWebSchemeLink(_ rawUrl: String) -> Bool {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = extractValidScheme(from: trimmed) else { return false }
        if scheme == "http" || scheme == "https"
            || dangerousSchemes.contains(scheme)
            || internalOrEditorSchemes.contains(scheme) {
            return false
        }
        let afterColon = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: scheme.count + 1)...])
        guard !afterColon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if afterColon.hasPrefix("//") {
            return afterColon.count > 2 && safeAuthorityNonWebSchemes.contains(scheme)
        }
        return opaqueSafeNonWebSchemes.contains(scheme)
    }

    public static func classify(_ rawUrl: String) -> OrbitExternalLinkClassification {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let scheme = extractValidScheme(from: trimmed) else {
            return .unsupported
        }

        if dangerousSchemes.contains(scheme) || internalOrEditorSchemes.contains(scheme) {
            return .unsupported
        }

        if scheme == "http" || scheme == "https" {
            guard let host = extractNormalizedHost(from: trimmed) else {
                return .unsupported
            }
            return isLoopbackOrPrivateHost(host) ? .localOrPrivateWeb : .publicWeb
        }

        return isSafeNonWebSchemeLink(trimmed) ? .nonWebScheme : .unsupported
    }

    public static func launchOrder(
        classification: OrbitExternalLinkClassification,
        mode: OrbitExternalLinkMode = .smart
    ) -> [OrbitExternalLinkLaunchStep] {
        switch classification {
        case .unsupported:
            return []
        case .nonWebScheme:
            return [.systemBrowser]
        case .publicWeb:
            switch mode {
            case .smart:
                return [.universalLinkOnly, .inAppSafari, .systemBrowser]
            case .externalBrowser:
                return [.systemBrowser]
            }
        case .localOrPrivateWeb:
            switch mode {
            case .smart:
                return [.inAppSafari, .systemBrowser]
            case .externalBrowser:
                return [.systemBrowser]
            }
        }
    }

    public static func extractNormalizedHost(from rawUrl: String) -> String? {
        let candidateHost: String?
        if let components = URLComponents(string: rawUrl), let h = components.host, !h.isEmpty {
            candidateHost = h
        } else {
            candidateHost = extractHostFallback(from: rawUrl)
        }
        guard var host = candidateHost?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return nil
        }
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count > 2 {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        let lower = host.lowercased()
        return lower.isEmpty ? nil : lower
    }

    private static func extractHostFallback(from rawUrl: String) -> String? {
        guard let range = rawUrl.range(of: "://") else { return nil }
        let afterScheme = rawUrl[range.upperBound...]
        let endIdx = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = String(afterScheme[..<endIdx])
        let hostPort: String
        if let atIdx = authority.lastIndex(of: "@") {
            hostPort = String(authority[authority.index(after: atIdx)...])
        } else {
            hostPort = authority
        }
        guard !hostPort.isEmpty else { return nil }
        if hostPort.hasPrefix("[") {
            guard let closeIdx = hostPort.firstIndex(of: "]") else { return nil }
            let inner = String(hostPort[hostPort.index(after: hostPort.startIndex)..<closeIdx])
            return inner.isEmpty ? nil : inner
        }
        let host = hostPort.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return host.isEmpty ? nil : host
    }

    public static func isLoopbackOrPrivateHost(_ normalizedHost: String) -> Bool {
        if normalizedHost == "localhost"
            || normalizedHost.hasSuffix(".localhost")
            || normalizedHost.hasSuffix(".local")
            || normalizedHost.hasSuffix(".internal")
            || normalizedHost.hasSuffix(".lan")
            || normalizedHost.hasSuffix(".home.arpa")
            || normalizedHost.hasSuffix(".ts.net")
            || normalizedHost == "::1"
            || normalizedHost == "::"
            || normalizedHost == "0:0:0:0:0:0:0:0"
            || normalizedHost == "0:0:0:0:0:0:0:1" {
            return true
        }

        if !normalizedHost.contains(".") && !normalizedHost.contains(":") {
            // Single-label intranet hostname (e.g. `devbox`, `gitlab`, `jira`)
            return !normalizedHost.isEmpty
        }

        if let octets = parseIpv4Octets(normalizedHost) {
            return isPrivateOrLoopbackIpv4(b0: octets[0], b1: octets[1])
        }

        if normalizedHost.contains(":") {
            if let bytes = parseIpv6Bytes(normalizedHost) {
                // Unspecified `::` / `0:0:0:0:0:0:0:0`
                if bytes.allSatisfy({ $0 == 0 }) {
                    return true
                }
                // Loopback `::1` / `0:0:0:0:0:0:0:1`
                if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
                    return true
                }
                // Unique Local Address `fc00::/7`
                if (bytes[0] & 0xFE) == 0xFC {
                    return true
                }
                // Link-Local `fe80::/10`
                if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
                    return true
                }
                // IPv4-mapped `::ffff:0:0/96` (`::ffff:127.0.0.1`, `::ffff:10.0.0.1`, `::ffff:7f00:1`, etc.)
                let isIpv4Mapped = bytes[0..<10].allSatisfy({ $0 == 0 })
                    && bytes[10] == 0xFF
                    && bytes[11] == 0xFF
                // Deprecated IPv4-compatible `::/96`
                let isIpv4Compatible = bytes[0..<12].allSatisfy({ $0 == 0 })
                if isIpv4Mapped || isIpv4Compatible {
                    return isPrivateOrLoopbackIpv4(b0: Int(bytes[12]), b1: Int(bytes[13]))
                }
                return false
            }

            let firstHextet = normalizedHost.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            if firstHextet.hasPrefix("fc") || firstHextet.hasPrefix("fd") {
                return true
            }
            if firstHextet.hasPrefix("fe8")
                || firstHextet.hasPrefix("fe9")
                || firstHextet.hasPrefix("fea")
                || firstHextet.hasPrefix("feb") {
                return true
            }
        }

        return false
    }

    private static func isPrivateOrLoopbackIpv4(b0: Int, b1: Int) -> Bool {
        b0 == 127
            || b0 == 10
            || b0 == 0
            || (b0 == 172 && (16...31).contains(b1))
            || (b0 == 192 && b1 == 168)
            || (b0 == 169 && b1 == 254)
            || (b0 == 100 && (64...127).contains(b1))
    }

    private static func parseIpv6Bytes(_ rawHost: String) -> [UInt8]? {
        let host: String
        if let pct = rawHost.firstIndex(of: "%") {
            host = String(rawHost[..<pct])
        } else {
            host = rawHost
        }
        guard !host.isEmpty, host.contains(":") else { return nil }

        let halves: [String]
        if let range = host.range(of: "::") {
            let left = String(host[..<range.lowerBound])
            let right = String(host[range.upperBound...])
            if right.contains("::") { return nil }
            halves = [left, right]
        } else {
            halves = [host]
        }

        func parseGroupList(_ part: String, allowTrailingIpv4: Bool) -> [UInt16]? {
            if part.isEmpty { return [] }
            let rawGroups = part.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            var out: [UInt16] = []
            for (idx, group) in rawGroups.enumerated() {
                if allowTrailingIpv4 && idx == rawGroups.count - 1 && group.contains(".") {
                    guard let octets = parseIpv4Octets(group) else { return nil }
                    out.append(UInt16((octets[0] << 8) | octets[1]))
                    out.append(UInt16((octets[2] << 8) | octets[3]))
                    continue
                }
                guard !group.isEmpty, group.count <= 4,
                      let val = UInt16(group, radix: 16) else {
                    return nil
                }
                out.append(val)
            }
            return out
        }

        let words: [UInt16]
        if halves.count == 1 {
            guard let parsed = parseGroupList(halves[0], allowTrailingIpv4: true),
                  parsed.count == 8 else {
                return nil
            }
            words = parsed
        } else {
            guard let leftWords = parseGroupList(halves[0], allowTrailingIpv4: false),
                  let rightWords = parseGroupList(halves[1], allowTrailingIpv4: true),
                  leftWords.count + rightWords.count <= 8 else {
                return nil
            }
            let zeroFill = 8 - (leftWords.count + rightWords.count)
            words = leftWords + Array(repeating: UInt16(0), count: zeroFill) + rightWords
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for w in words {
            bytes.append(UInt8((w >> 8) & 0xFF))
            bytes.append(UInt8(w & 0xFF))
        }
        return bytes
    }

    private static func parseIpv4Octets(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let val = Int(part), (0...255).contains(val) else {
                return nil
            }
            octets.append(val)
        }
        return octets
    }
}

public enum OrbitModalQueueLogic {
    public static func enqueue<T: Equatable>(
        _ next: T, into queue: [T], currentlyPresented: T?, isDismissing: Bool
    ) -> [T] {
        if !isDismissing && currentlyPresented == next && queue.isEmpty { return queue }
        if queue.last == next { return queue }
        return queue + [next]
    }

    public static func dequeue<T>(from queue: [T]) -> (next: T?, remaining: [T]) {
        (queue.first, Array(queue.dropFirst()))
    }
}

public enum OrbitDateLogic {
    public static func parseRfc3339EpochSeconds(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var bytes = trimmed.utf8.makeIterator()
        func digits(_ count: Int) -> Int? {
            var value = 0
            for _ in 0..<count {
                guard let byte = bytes.next(), (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }

        guard let year = digits(4), bytes.next() == 45,
              let month = digits(2), (1...12).contains(month), bytes.next() == 45,
              let day = digits(2), let separator = bytes.next(),
              separator == 84 || separator == 116 || separator == 32,
              let hour = digits(2), hour < 24, bytes.next() == 58,
              let minute = digits(2), minute < 60, bytes.next() == 58,
              let second = digits(2), second <= 60 else { return nil }
        let leapYear = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let monthLength: Int
        switch month {
        case 2: monthLength = leapYear ? 29 : 28
        case 4, 6, 9, 11: monthLength = 30
        default: monthLength = 31
        }
        guard (1...monthLength).contains(day) else { return nil }

        var zone = bytes.next()
        var fraction = 0.0
        if zone == 46 {
            var place = 0.1
            zone = bytes.next()
            guard let first = zone, (48...57).contains(first) else { return nil }
            while let byte = zone, (48...57).contains(byte) {
                fraction += Double(byte - 48) * place
                place *= 0.1
                zone = bytes.next()
            }
        }

        let offset: Int
        switch zone {
        case 90, 122:
            offset = 0
        case 43, 45:
            guard let hours = digits(2), hours < 24, bytes.next() == 58,
                  let minutes = digits(2), minutes < 60 else { return nil }
            offset = (hours * 3600 + minutes * 60) * (zone == 43 ? 1 : -1)
        default:
            return nil
        }
        guard bytes.next() == nil else { return nil }

        // Hinnant's civil calendar conversion starts each year in March.
        let adjustedYear = year - (month <= 2 ? 1 : 0)
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yearOfEra = adjustedYear - era * 400
        let marchMonth = month + (month > 2 ? -3 : 9)
        let dayOfYear = (153 * marchMonth + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        // Fold `:60` leap seconds cleanly onto POSIX second `59` (or monotonic fraction if `:60` vs `:59`).
        let posixSecond = min(second, 59)
        let leapBump = second == 60 ? 0.999_999_9 : 0.0
        return TimeInterval(days * 86_400 + hour * 3600 + minute * 60 + posixSecond - offset) + max(fraction, leapBump)
    }

    /// Compares two RFC 3339 timestamps numerically first (preventing `'Z' > '.'` / `'Z' > '+'`
    /// ASCII ordering bugs across fractional seconds and timezone offsets), falling back to
    /// lexical order only when neither string parses as RFC 3339.
    public static func compareRfc3339(_ lhs: String, _ rhs: String) -> ComparisonResult {
        switch (parseRfc3339EpochSeconds(lhs), parseRfc3339EpochSeconds(rhs)) {
        case let (l?, r?):
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
            return .orderedSame
        case (_?, nil):
            return .orderedDescending
        case (nil, _?):
            return .orderedAscending
        case (nil, nil):
            if lhs < rhs { return .orderedAscending }
            if lhs > rhs { return .orderedDescending }
            return .orderedSame
        }
    }
}
