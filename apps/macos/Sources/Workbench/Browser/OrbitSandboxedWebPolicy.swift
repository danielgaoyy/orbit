import Foundation

// MARK: - Strictly Sandboxed `WKWebView` Policy & Active Preview Tunnel Parser

public enum OrbitSandboxedWebPolicy {
    /// Checks whether a host string is an allowed local/loopback HTTP host:
    /// `127.0.0.1`, `0.0.0.0`, `localhost`, `*.localhost`, `[::1]` / `::1`, or `*.local`.
    public static func isLoopbackOrLocalHTTPHost(_ rawHost: String) -> Bool {
        let host = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        guard !host.isEmpty else { return false }
        return host == "127.0.0.1"
            || host == "0.0.0.0"
            || host == "localhost"
            || host == "::1"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
    }

    /// Strict scheme allowlist for sandboxed `WKWebView` panes (MCP Apps & Browser Preview):
    /// - When `isInlineHtmlMode == true` (untrusted HTML/SVG artifact loaded with `baseURL: nil`),
    ///   ONLY `about:blank` is permitted so artifacts cannot redirect to external `https://` or
    ///   loopback `http://127.0.0.1` services!
    /// - In Browser Preview mode, allows `https://`, loopback/local `http://` (`localhost`,
    ///   `*.localhost`, `127.0.0.1`, `0.0.0.0`, `[::1]`, `*.local`), and `about:blank`;
    ///   strictly blocks `file://`, `data:text/html`, `javascript:`, and arbitrary OS schemes.
    public static func isAllowedNavigationURL(_ url: URL, isInlineHtmlMode: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        // Reject credentialed URLs (`https://user:pass@host`) to prevent credential leakage and
        // phishing / authority confusion inside sandboxed browser panes.
        if url.user != nil || url.password != nil {
            return false
        }
        if isInlineHtmlMode {
            return scheme == "about" && url.absoluteString.lowercased() == "about:blank"
        }
        switch scheme {
        case "https":
            guard let host = url.host, !host.isEmpty else { return false }
            return true
        case "about":
            return url.absoluteString.lowercased() == "about:blank"
        case "http":
            guard let host = url.host, !host.isEmpty else { return false }
            return isLoopbackOrLocalHTTPHost(host)
        default:
            return false
        }
    }

    /// Zero-copy first non-whitespace UTF-8 byte HTML detector (skips optional UTF-8 BOM, never
    /// allocates a trimmed copy of a multi-megabyte artifact just to check for a leading `<`).
    public static func looksLikeInlineHtml(_ content: String) -> Bool {
        let utf8 = content.utf8
        var idx = utf8.startIndex
        if utf8.count >= 3 {
            let b0 = utf8[idx]
            let i1 = utf8.index(after: idx)
            let b1 = utf8[i1]
            let i2 = utf8.index(after: i1)
            let b2 = utf8[i2]
            if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF {
                idx = utf8.index(after: i2)
            }
        }
        while idx < utf8.endIndex {
            let byte = utf8[idx]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                idx = utf8.index(after: idx)
                continue
            }
            return byte == 0x3C // '<'
        }
        return false
    }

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

    /// Normalizes shorthand browser inputs (`:3000`, `localhost:5173`, `::1`, `mybox.local:8080`, `docs.dev`)
    /// into canonical `URL` instances for sandboxed preview & popout validation.
    public static func normalizeSmartURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed == "::1" || trimmed.hasPrefix("::1/") || trimmed.hasPrefix("::1?") || trimmed.hasPrefix("::1#") {
            let suffix = String(trimmed.dropFirst(3))
            return URL(string: "http://[::1]\(suffix)")
        }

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
           isLoopbackOrLocalHTTPHost(host) {
            return probe
        }

        return URL(string: "https://\(trimmed)")
    }
}

public struct OrbitActivePreviewTunnelEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let hostId: String
    public let port: UInt16
    public let localUrl: String

    public init(id: String, hostId: String, port: UInt16, localUrl: String) {
        self.id = id
        self.hostId = hostId
        self.port = port
        self.localUrl = localUrl
    }
}

public enum OrbitActivePreviewTunnelLogic {
    public static func parseTunnels(from map: [String: String]) -> [OrbitActivePreviewTunnelEntry] {
        map.compactMap { key, localUrl -> OrbitActivePreviewTunnelEntry? in
            let cleanUrl = localUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanUrl.isEmpty, let sep = key.range(of: "::") else { return nil }
            let hostId = String(key[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let portStr = String(key[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostId.isEmpty, let port = UInt16(portStr), port > 0 else { return nil }
            return OrbitActivePreviewTunnelEntry(id: key, hostId: hostId, port: port, localUrl: cleanUrl)
        }.sorted { lhs, rhs in
            if lhs.hostId != rhs.hostId { return lhs.hostId < rhs.hostId }
            return lhs.port < rhs.port
        }
    }
}
