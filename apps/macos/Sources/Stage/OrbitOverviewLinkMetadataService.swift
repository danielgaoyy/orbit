import AppKit
import CryptoKit
import Foundation
import ImageIO
import Observation
import os

// MARK: - Native macOS Link Metadata & Favicon Service (Browser-Tab Title + Site Icon)

public struct OrbitResolvedLinkMetadata: Equatable, Sendable {
    public let title: String?
    public let siteName: String?
    public let faviconURL: String?
    public let fetchedAtEpochSec: TimeInterval

    public init(
        title: String?,
        siteName: String? = nil,
        faviconURL: String? = nil,
        fetchedAtEpochSec: TimeInterval
    ) {
        self.title = title
        self.siteName = siteName
        self.faviconURL = faviconURL
        self.fetchedAtEpochSec = fetchedAtEpochSec
    }
}

struct OrbitParsedHTMLMetadata: Equatable, Sendable {
    let title: String?
    let siteName: String?
    let faviconCandidates: [URL]
}

// MARK: - Pure HTML <head> Metadata Parser, Auth-Wall Filter & SSRF Guard

enum OrbitLinkHTMLMetadataParser {
    private static let genericShellTitles: Set<String> = [
        "飞书云文档",
        "飞书文档",
        "飞书",
        "feishu",
        "feishu docs",
        "lark",
        "lark docs",
        "notion",
        "figma",
        "linear",
        "google docs",
        "google sheets",
        "google slides",
        "google drive",
        "腾讯文档",
        "语雀",
        "yuque",
        "confluence",
        "jira",
        "github",
        "gitlab",
        "vercel",
        "x",
        "twitter",
        "home",
        "index",
        "document",
    ]

    private static let unhelpfulExactTitles: Set<String> = [
        "login",
        "log in",
        "sign in",
        "signin",
        "sign up",
        "sso",
        "authorize",
        "authorization",
        "authenticate",
        "authentication",
        "登录",
        "登陆",
        "飞书登录",
        "登录 - 飞书",
        "飞书 - 登录",
        "登录飞书",
        "账号登录",
        "统一身份认证",
        "扫码登录",
        "安全验证",
        "访问受限",
        "无权访问",
        "权限不足",
        "just a moment",
        "just a moment...",
        "attention required!",
        "attention required",
        "access denied",
        "forbidden",
        "403 forbidden",
        "404 not found",
        "page not found",
        "not found",
        "bad gateway",
        "service unavailable",
        "internal server error",
        "error",
        "redirecting",
        "redirecting...",
        "loading",
        "loading...",
        "untitled",
        "verify you are human",
        "checking your browser",
        "please wait",
        "please wait...",
    ]

    private static let unhelpfulTitlePrefixes: [String] = [
        "sign in to ",
        "log in to ",
        "login to ",
        "signin to ",
        "登录到",
        "登录 - ",
        "登录｜",
        "登录|",
        "403 ",
        "404 ",
        "500 ",
        "502 ",
        "503 ",
    ]

    private static let authHostPrefixes: [String] = [
        "accounts.",
        "account.",
        "login.",
        "signin.",
        "passport.",
        "sso.",
        "auth.",
        "oauth.",
        "id.",
    ]

    private static let authPathMarkers: [String] = [
        "/login",
        "/signin",
        "/sign-in",
        "/sign_in",
        "/accounts/page/login",
        "/passport/",
        "/oauth",
        "/sso",
        "/auth/login",
        "/session/new",
    ]

    /// Normalizes a URL for deduplication & cache lookups (lowercased scheme+host, trimmed trailing slash).
    static func normalizedCacheKey(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed) else {
            var key = trimmed.lowercased()
            while key.hasSuffix("/") { key.removeLast() }
            return key
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        var result = components.string ?? trimmed
        while result.count > 1 && result.hasSuffix("/") && components.query == nil {
            result.removeLast()
        }
        return result
    }

    /// Decodes raw HTML bytes honoring HTTP header encoding or `<meta charset="...">` before UTF-8 fallback.
    static func decodeHTMLString(data: Data, headerEncodingName: String?) -> String {
        if let headerEncodingName,
           let enc = stringEncoding(fromIANAName: headerEncodingName),
           let decoded = String(data: data, encoding: enc) {
            return decoded
        }
        let asciiPrefix = String(decoding: data.prefix(2048), as: UTF8.self)
        if let metaCharset = sniffMetaCharset(in: asciiPrefix),
           let enc = stringEncoding(fromIANAName: metaCharset),
           let decoded = String(data: data, encoding: enc) {
            return decoded
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let gb18030 = stringEncoding(fromIANAName: "gb18030"),
           let decoded = String(data: data, encoding: gb18030) {
            return decoded
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Parses `<title>`, `og:title`, `twitter:title`, `og:site_name`, and ranked raster favicon URLs from HTML.
    static func parse(
        html: String,
        originalURL: URL,
        finalURL: URL
    ) -> OrbitParsedHTMLMetadata {
        let headHTML = extractHeadSlice(from: html)
        let rawTitle = extractTagInnerText(tag: "title", in: headHTML)
            .map(decodeHTMLEntities)
            .map(collapseWhitespace)
            .flatMap { $0.isEmpty ? nil : $0 }

        let metaTags = extractTags(named: "meta", in: headHTML)
        var ogTitle: String?
        var twitterTitle: String?
        var siteName: String?

        for attrs in metaTags {
            let prop = (attrs["property"] ?? attrs["name"] ?? "").lowercased()
            guard let rawContent = attrs["content"] else { continue }
            let content = collapseWhitespace(decodeHTMLEntities(rawContent))
            guard !content.isEmpty else { continue }
            switch prop {
            case "og:title":
                if ogTitle == nil { ogTitle = content }
            case "twitter:title":
                if twitterTitle == nil { twitterTitle = content }
            case "og:site_name", "application-name":
                if siteName == nil { siteName = content }
            default:
                break
            }
        }

        let authRedirected = isLikelyAuthRedirect(originalURL: originalURL, finalURL: finalURL)
        let resolvedTitle: String? = {
            guard !authRedirected else { return nil }
            let cleanTitle = rawTitle.flatMap { isUnhelpfulPageTitle($0) ? nil : $0 }
            let cleanOgTitle = ogTitle.flatMap { isUnhelpfulPageTitle($0) ? nil : $0 }
            let cleanTwitterTitle = twitterTitle.flatMap { isUnhelpfulPageTitle($0) ? nil : $0 }

            if let cleanTitle {
                // SPAs like Feishu Docs / Notion / Figma often serve a bare shell `<title>`
                // ("飞书云文档", "Notion") while SSR populates the true document title in `og:title`.
                if isGenericShellTitle(cleanTitle, siteName: siteName),
                   let betterSocial = cleanOgTitle ?? cleanTwitterTitle,
                   !isGenericShellTitle(betterSocial, siteName: siteName) {
                    return truncateTitle(betterSocial)
                }
                return truncateTitle(cleanTitle)
            }
            if let cleanOgTitle {
                return truncateTitle(cleanOgTitle)
            }
            if let cleanTwitterTitle {
                return truncateTitle(cleanTwitterTitle)
            }
            return nil
        }()

        let favicons = extractFaviconCandidates(
            in: headHTML,
            originalURL: originalURL,
            finalURL: finalURL
        )

        return OrbitParsedHTMLMetadata(
            title: resolvedTitle,
            siteName: siteName,
            faviconCandidates: favicons
        )
    }

    static func isLikelyAuthRedirect(originalURL: URL, finalURL: URL) -> Bool {
        let origHost = originalURL.host?.lowercased() ?? ""
        let finalHost = finalURL.host?.lowercased() ?? ""
        let origPath = originalURL.path.lowercased()
        let finalPath = finalURL.path.lowercased()

        let origAlreadyAuth = authHostPrefixes.contains(where: { origHost.hasPrefix($0) })
            || authPathMarkers.contains(where: { origPath.contains($0) })
        if origAlreadyAuth {
            return false
        }

        if finalHost != origHost, authHostPrefixes.contains(where: { finalHost.hasPrefix($0) }) {
            return true
        }
        if authPathMarkers.contains(where: { finalPath.contains($0) }) {
            return true
        }
        return false
    }

    static func isUnhelpfulPageTitle(_ title: String) -> Bool {
        let normalized = collapseWhitespace(title).lowercased()
        guard !normalized.isEmpty else { return true }
        if unhelpfulExactTitles.contains(normalized) {
            return true
        }
        if unhelpfulTitlePrefixes.contains(where: { normalized.hasPrefix($0) }) {
            return true
        }
        return false
    }

    static func isGenericShellTitle(_ title: String, siteName: String?) -> Bool {
        let normalized = collapseWhitespace(title).lowercased()
        if genericShellTitles.contains(normalized) {
            return true
        }
        if let siteName, !siteName.isEmpty, normalized == collapseWhitespace(siteName).lowercased() {
            return true
        }
        return false
    }

    /// Blocks public-to-private SSRF redirects (loopback, link-local, cloud metadata) while still
    /// allowing direct local dev previews (`localhost` / `127.0.0.1` / `::1`) when requested as `.local`.
    static func isAllowedFetchURL(_ url: URL, allowLoopback: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        let isLoopback = isLoopbackHost(host)
        if isLoopback {
            return allowLoopback
        }
        if isLinkLocalOrMetadataHost(host) {
            return false
        }
        return true
    }

    static func isAllowedRedirect(from originalURL: URL, to targetURL: URL, allowLoopback: Bool) -> Bool {
        guard isAllowedFetchURL(targetURL, allowLoopback: allowLoopback) else {
            return false
        }
        let origHost = originalURL.host?.lowercased() ?? ""
        let targetHost = targetURL.host?.lowercased() ?? ""
        // Never allow a non-private origin to redirect into RFC1918 private LAN space.
        if !isPrivateIPv4Host(origHost) && !isLoopbackHost(origHost) && isPrivateIPv4Host(targetHost) {
            return false
        }
        return true
    }

    static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var idx = input.startIndex

        while idx < input.endIndex {
            if input[idx] == "&",
               let semi = input[idx...].firstIndex(of: ";"),
               input.distance(from: idx, to: semi) <= 12
            {
                let entityStart = input.index(after: idx)
                let entity = String(input[entityStart..<semi])
                if let decoded = decodeSingleEntity(entity) {
                    out.append(decoded)
                    idx = input.index(after: semi)
                    continue
                }
            }
            out.append(input[idx])
            idx = input.index(after: idx)
        }
        return out
    }

    /// Picks the best fallback `/favicon.ico` origin URLs when HTML has no `<link rel="icon">` or HTML fetch fails.
    static func fallbackOriginFaviconURLs(originalURL: URL, finalURL: URL?) -> [URL] {
        var candidates: [URL] = []
        var seen: Set<String> = []
        func appendOrigin(_ base: URL) {
            guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: true),
                  comps.scheme != nil, comps.host != nil else { return }
            comps.path = "/favicon.ico"
            comps.query = nil
            comps.fragment = nil
            if let url = comps.url, seen.insert(url.absoluteString.lowercased()).inserted {
                candidates.append(url)
            }
        }
        appendOrigin(originalURL)
        if let finalURL {
            appendOrigin(finalURL)
        }
        return candidates
    }

    // MARK: - Internal Helpers

    private static func truncateTitle(_ title: String, maxChars: Int = 96) -> String {
        guard title.count > maxChars else { return title }
        return String(title.prefix(maxChars - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func collapseWhitespace(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var inSpace = true
        for scalar in input.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !inSpace {
                    out.append(" ")
                    inSpace = true
                }
            } else {
                out.unicodeScalars.append(scalar)
                inSpace = false
            }
        }
        if out.hasSuffix(" ") {
            out.removeLast()
        }
        return out
    }

    private static func extractHeadSlice(from html: String) -> String {
        if let headEnd = html.range(of: "</head>", options: [.caseInsensitive]) {
            return String(html[..<headEnd.upperBound])
        }
        if let bodyStart = html.range(of: "<body", options: [.caseInsensitive]) {
            return String(html[..<bodyStart.lowerBound])
        }
        return String(html.prefix(65_536))
    }

    private static func extractTagInnerText(tag: String, in html: String) -> String? {
        guard let openStart = html.range(of: "<\(tag)", options: [.caseInsensitive]) else {
            return nil
        }
        guard let openEnd = html[openStart.upperBound...].firstIndex(of: ">") else {
            return nil
        }
        let contentStart = html.index(after: openEnd)
        guard let closeStart = html[contentStart...].range(of: "</\(tag)", options: [.caseInsensitive]) else {
            return nil
        }
        return String(html[contentStart..<closeStart.lowerBound])
    }

    private static func extractTags(named tagName: String, in html: String) -> [[String: String]] {
        var results: [[String: String]] = []
        var searchStart = html.startIndex
        let needle = "<\(tagName)"

        while searchStart < html.endIndex,
              let tagStart = html.range(of: needle, options: [.caseInsensitive], range: searchStart..<html.endIndex)
        {
            let afterName = tagStart.upperBound
            if afterName < html.endIndex {
                let nextChar = html[afterName]
                guard nextChar.isWhitespace || nextChar == ">" || nextChar == "/" else {
                    searchStart = afterName
                    continue
                }
            }
            guard let tagClose = findTagClosingBracket(in: html, from: afterName) else {
                break
            }
            let attrSlice = html[afterName..<tagClose]
            let attrs = parseAttributes(in: attrSlice)
            if !attrs.isEmpty {
                results.append(attrs)
            }
            searchStart = html.index(after: tagClose)
        }
        return results
    }

    private static func findTagClosingBracket(in html: String, from start: String.Index) -> String.Index? {
        var idx = start
        var quote: Character? = nil
        while idx < html.endIndex {
            let ch = html[idx]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ">" {
                return idx
            }
            idx = html.index(after: idx)
        }
        return nil
    }

    private static func parseAttributes(in slice: Substring) -> [String: String] {
        var attrs: [String: String] = [:]
        var idx = slice.startIndex

        while idx < slice.endIndex {
            while idx < slice.endIndex && (slice[idx].isWhitespace || slice[idx] == "/") {
                idx = slice.index(after: idx)
            }
            guard idx < slice.endIndex else { break }

            let nameStart = idx
            while idx < slice.endIndex && !slice[idx].isWhitespace && slice[idx] != "=" && slice[idx] != "/" {
                idx = slice.index(after: idx)
            }
            let name = slice[nameStart..<idx].lowercased()
            guard !name.isEmpty else { break }

            while idx < slice.endIndex && slice[idx].isWhitespace {
                idx = slice.index(after: idx)
            }
            guard idx < slice.endIndex && slice[idx] == "=" else {
                attrs[name] = ""
                continue
            }
            idx = slice.index(after: idx) // skip '='
            while idx < slice.endIndex && slice[idx].isWhitespace {
                idx = slice.index(after: idx)
            }
            guard idx < slice.endIndex else { break }

            let value: String
            if slice[idx] == "\"" || slice[idx] == "'" {
                let q = slice[idx]
                idx = slice.index(after: idx)
                let valStart = idx
                while idx < slice.endIndex && slice[idx] != q {
                    idx = slice.index(after: idx)
                }
                value = String(slice[valStart..<idx])
                if idx < slice.endIndex {
                    idx = slice.index(after: idx)
                }
            } else {
                let valStart = idx
                while idx < slice.endIndex && !slice[idx].isWhitespace {
                    idx = slice.index(after: idx)
                }
                value = String(slice[valStart..<idx])
            }
            attrs[name] = value
        }
        return attrs
    }

    private static func extractFaviconCandidates(
        in headHTML: String,
        originalURL: URL,
        finalURL: URL
    ) -> [URL] {
        let linkTags = extractTags(named: "link", in: headHTML)
        struct ScoredCandidate {
            let url: URL
            let score: Int
            let order: Int
        }
        var scored: [ScoredCandidate] = []
        var seen: Set<String> = []

        for (index, attrs) in linkTags.enumerated() {
            guard let relRaw = attrs["rel"], let hrefRaw = attrs["href"] else { continue }
            let href = decodeHTMLEntities(hrefRaw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !href.isEmpty else { continue }

            let relTokens = Set(relRaw.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init))
            let isIcon = relTokens.contains("icon")
            let isAppleTouch = relTokens.contains("apple-touch-icon") || relTokens.contains("apple-touch-icon-precomposed")
            let isMaskIcon = relTokens.contains("mask-icon")
            guard (isIcon || isAppleTouch) && !isMaskIcon else { continue }

            guard let resolved = resolveFaviconURL(href: href, baseURL: finalURL) else { continue }
            let lowerURL = resolved.absoluteString.lowercased()
            guard seen.insert(lowerURL).inserted else { continue }

            let typeAttr = (attrs["type"] ?? "").lowercased()
            let pathExt = resolved.pathExtension.lowercased()
            let isSVG = typeAttr.contains("svg") || pathExt == "svg" || lowerURL.hasPrefix("data:image/svg")
            let sizes = parseMaxIconDimension(attrs["sizes"])

            var score = 0
            if isSVG {
                // `CGImageSource` does not rasterize SVG directly, so rank raster icons ahead of SVG.
                score = 10
            } else if isIcon {
                score = 100
                if pathExt == "png" || typeAttr.contains("png") || lowerURL.hasPrefix("data:image/png") {
                    score += 20
                } else if pathExt == "ico" || typeAttr.contains("icon") {
                    score += 15
                }
                if let sizes {
                    if sizes >= 32 && sizes <= 128 {
                        score += 25
                    } else if sizes > 128 {
                        score += 15
                    } else if sizes >= 16 {
                        score += 5
                    }
                }
            } else if isAppleTouch {
                score = 85
            }

            scored.append(ScoredCandidate(url: resolved, score: score, order: index))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.order < rhs.order
        }

        var result = scored.filter { $0.score > 10 }.map(\.url)
        for fallback in fallbackOriginFaviconURLs(originalURL: originalURL, finalURL: finalURL) {
            if seen.insert(fallback.absoluteString.lowercased()).inserted {
                result.append(fallback)
            }
        }
        return result
    }

    private static func resolveFaviconURL(href: String, baseURL: URL) -> URL? {
        if href.lowercased().hasPrefix("data:image/") {
            return URL(string: href)
        }
        return URL(string: href, relativeTo: baseURL)?.absoluteURL
    }

    private static func parseMaxIconDimension(_ raw: String?) -> Int? {
        guard let raw, !raw.isEmpty else { return nil }
        var best: Int? = nil
        for token in raw.lowercased().split(whereSeparator: { $0.isWhitespace }) {
            let parts = token.split(separator: "x")
            if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) {
                let dim = max(w, h)
                best = max(best ?? 0, dim)
            }
        }
        return best
    }

    private static func sniffMetaCharset(in prefix: String) -> String? {
        let lower = prefix.lowercased()
        guard let range = lower.range(of: "charset=") else { return nil }
        var idx = range.upperBound
        while idx < lower.endIndex && (lower[idx].isWhitespace || lower[idx] == "\"" || lower[idx] == "'") {
            idx = lower.index(after: idx)
        }
        let start = idx
        while idx < lower.endIndex {
            let ch = lower[idx]
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" {
                idx = lower.index(after: idx)
            } else {
                break
            }
        }
        let name = String(lower[start..<idx])
        return name.isEmpty ? nil : name
    }

    private static func stringEncoding(fromIANAName name: String) -> String.Encoding? {
        let cfEnc = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cfEnc != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
    }

    private static func decodeSingleEntity(_ entity: String) -> String? {
        if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
            let hex = entity.dropFirst(2)
            if let value = UInt32(hex, radix: 16), let scalar = UnicodeScalar(value) {
                return String(scalar)
            }
            return nil
        }
        if entity.hasPrefix("#") {
            let dec = entity.dropFirst(1)
            if let value = UInt32(dec, radix: 10), let scalar = UnicodeScalar(value) {
                return String(scalar)
            }
            return nil
        }
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "mdash": return "—"
        case "ndash": return "–"
        case "middot": return "·"
        case "bull": return "•"
        case "hellip": return "…"
        case "copy": return "©"
        case "laquo": return "«"
        case "raquo": return "»"
        case "lsquo": return "‘"
        case "rsquo": return "’"
        case "ldquo": return "“"
        case "rdquo": return "”"
        default: return nil
        }
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return clean == "localhost"
            || clean.hasSuffix(".localhost")
            || clean == "::1"
            || clean == "0.0.0.0"
            || clean.hasPrefix("127.")
    }

    private static func isLinkLocalOrMetadataHost(_ host: String) -> Bool {
        let clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return clean.hasPrefix("169.254.")
            || clean.hasPrefix("fe80:")
            || clean == "metadata.google.internal"
    }

    private static func isPrivateIPv4Host(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 >= 0 && $0 <= 255 }) else {
            return false
        }
        if parts[0] == 10 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        return false
    }
}

// MARK: - CoreGraphics Multi-Size ICO / PNG / WebP Retina Favicon Rasterizer

enum OrbitFaviconDecoder {
    /// Decodes ICO/PNG/WebP/JPEG/GIF bytes into a crisp `32×32` px (`16×16` pt @2x) Retina `NSImage`,
    /// picking the sharpest representation in multi-frame `.ico` files.
    static func decodeRetinaFavicon(from data: Data, maxPixelSize: Int = 32) -> (image: NSImage, pngData: Data)? {
        guard !data.isEmpty, data.count <= 262_144 else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        // Select the frame closest to >= 32px (or the largest available) for crisp Retina rendering.
        var bestIndex = 0
        var bestDim = 0
        for idx in 0..<count {
            let props = CGImageSourceCopyPropertiesAtIndex(source, idx, nil) as? [CFString: Any]
            let w = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
            let h = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
            let dim = max(w, h)
            guard dim > 0 else { continue }
            if bestDim == 0 {
                bestDim = dim
                bestIndex = idx
            } else if bestDim < maxPixelSize && dim > bestDim {
                bestDim = dim
                bestIndex = idx
            } else if bestDim >= maxPixelSize && dim >= maxPixelSize && dim < bestDim {
                bestDim = dim
                bestIndex = idx
            }
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, bestIndex, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, bestIndex, nil) else {
            return nil
        }
        guard cgImage.width >= 4, cgImage.height >= 4 else { return nil }

        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: 16, height: 16))
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            return nil
        }
        return (nsImage, pngData)
    }

    static func decodeDataURI(_ url: URL) -> Data? {
        let raw = url.absoluteString
        guard raw.lowercased().hasPrefix("data:image/"),
              let comma = raw.firstIndex(of: ",") else {
            return nil
        }
        let header = raw[..<comma].lowercased()
        let payload = String(raw[raw.index(after: comma)...])
        if header.contains(";base64") {
            return Data(base64Encoded: payload, options: [.ignoreUnknownCharacters])
        }
        return payload.removingPercentEncoding?.data(using: .utf8)
    }
}

// MARK: - Redirect-Validating Ephemeral URLSession Delegate

private final class OrbitLinkRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let originalURL: URL
    let allowLoopback: Bool

    init(originalURL: URL, allowLoopback: Bool) {
        self.originalURL = originalURL
        self.allowLoopback = allowLoopback
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let nextURL = request.url,
              OrbitLinkHTMLMetadataParser.isAllowedRedirect(
                  from: originalURL,
                  to: nextURL,
                  allowLoopback: allowLoopback
              ) else {
            return nil
        }
        return request
    }
}

// MARK: - Persistent + In-Memory Observable Metadata & Favicon Store

@MainActor
@Observable
final class OrbitOverviewLinkMetadataService {
    static let shared = OrbitOverviewLinkMetadataService()

    private struct DiskEntry: Codable, Sendable {
        let title: String?
        let siteName: String?
        let faviconURL: String?
        let faviconFileName: String?
        let fetchedAtEpochSec: TimeInterval
    }

    /// Keyed by `OrbitLinkHTMLMetadataParser.normalizedCacheKey(for:)`.
    /// Read directly by `OrbitOverviewLinkRow` so rows re-render only when their metadata arrives.
    private(set) var metadataByURLKey: [String: OrbitResolvedLinkMetadata] = [:]
    /// Monotonic counter bumped when a favicon image loads into `faviconCache` so rows display icons cleanly.
    private(set) var faviconRevision: UInt64 = 0

    @ObservationIgnored private let faviconImageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()
    @ObservationIgnored private var faviconKeyByURLKey: [String: String] = [:]
    @ObservationIgnored private var faviconKeyByHost: [String: String] = [:]
    @ObservationIgnored private var diskEntries: [String: DiskEntry] = [:]
    @ObservationIgnored private var inFlightTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var diskPersistTask: Task<Void, Never>?
    @ObservationIgnored private let cacheDirectory: URL
    @ObservationIgnored private let iconsDirectory: URL
    @ObservationIgnored private let sessionConfiguration: URLSessionConfiguration
    @ObservationIgnored private let maxConcurrentFetches = 4
    @ObservationIgnored private var activeFetchCount = 0
    @ObservationIgnored private var pendingQueue: [(key: String, url: String, isLocal: Bool)] = []

    private static let externalSuccessTTL: TimeInterval = 24 * 60 * 60
    private static let externalEmptyTTL: TimeInterval = 15 * 60
    private static let localTTL: TimeInterval = 30
    private static let maxDiskEntries = 512
    private nonisolated static let maxHTMLBytes = 98_304
    private nonisolated static let maxFaviconBytes = 262_144

    init(
        cacheDirectory: URL? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        let baseDir = cacheDirectory ?? {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return caches.appendingPathComponent("dev.orbit.desktop/link-metadata", isDirectory: true)
        }()
        self.cacheDirectory = baseDir
        self.iconsDirectory = baseDir.appendingPathComponent("icons", isDirectory: true)

        if let sessionConfiguration {
            self.sessionConfiguration = sessionConfiguration
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.httpCookieStorage = nil
            config.urlCache = nil
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 4.5
            config.timeoutIntervalForResource = 6.0
            self.sessionConfiguration = config
        }

        loadDiskIndex()
    }

    func metadata(for rawURL: String) -> OrbitResolvedLinkMetadata? {
        let key = OrbitLinkHTMLMetadataParser.normalizedCacheKey(for: rawURL)
        return metadataByURLKey[key]
    }

    func favicon(for rawURL: String) -> NSImage? {
        _ = faviconRevision
        let key = OrbitLinkHTMLMetadataParser.normalizedCacheKey(for: rawURL)
        let hostKey = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased()
        let iconFile = faviconKeyByURLKey[key] ?? hostKey.flatMap { faviconKeyByHost[$0] }
        if let iconFile {
            if let cached = faviconImageCache.object(forKey: iconFile as NSString) {
                return cached
            }
            let fileURL = iconsDirectory.appendingPathComponent(iconFile)
            if let data = try? Data(contentsOf: fileURL),
               let img = NSImage(data: data) {
                img.size = NSSize(width: 16, height: 16)
                faviconImageCache.setObject(img, forKey: iconFile as NSString)
                return img
            }
        }
        return nil
    }

    /// Triggers an idempotent, deduplicated background fetch if metadata is missing or stale.
    func prefetchIfNeeded(url rawURL: String, isLocal: Bool) {
        let key = OrbitLinkHTMLMetadataParser.normalizedCacheKey(for: rawURL)
        guard !key.isEmpty else { return }
        if inFlightTasks[key] != nil || pendingQueue.contains(where: { $0.key == key }) {
            return
        }

        let now = Date().timeIntervalSince1970
        if let existing = metadataByURLKey[key] {
            let hasUsefulData = existing.title != nil || faviconKeyByURLKey[key] != nil
            let ttl: TimeInterval = isLocal
                ? Self.localTTL
                : (hasUsefulData ? Self.externalSuccessTTL : Self.externalEmptyTTL)
            if now - existing.fetchedAtEpochSec < ttl {
                return
            }
        }

        if activeFetchCount < maxConcurrentFetches {
            startFetch(key: key, rawURL: rawURL, isLocal: isLocal)
        } else {
            pendingQueue.append((key: key, url: rawURL, isLocal: isLocal))
        }
    }

    /// Test-friendly async entry point that fetches and awaits completion directly.
    func resolveNow(url rawURL: String, isLocal: Bool) async {
        let key = OrbitLinkHTMLMetadataParser.normalizedCacheKey(for: rawURL)
        guard !key.isEmpty else { return }
        if let existingTask = inFlightTasks[key] {
            await existingTask.value
            return
        }
        startFetch(key: key, rawURL: rawURL, isLocal: isLocal)
        if let task = inFlightTasks[key] {
            await task.value
        }
    }

    func purgeMemoryCaches() {
        faviconImageCache.removeAllObjects()
    }

    // MARK: - Fetch Pipeline

    private func startFetch(key: String, rawURL: String, isLocal: Bool) {
        activeFetchCount += 1
        let config = sessionConfiguration
        let iconsDir = iconsDirectory

        let task = Task<Void, Never> { [weak self] in
            let outcome = await Self.performNetworkFetch(
                rawURL: rawURL,
                isLocal: isLocal,
                sessionConfiguration: config
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finishFetch(
                    key: key,
                    isLocal: isLocal,
                    outcome: outcome,
                    iconsDir: iconsDir
                )
            }
        }
        inFlightTasks[key] = task
    }

    private func finishFetch(
        key: String,
        isLocal: Bool,
        outcome: FetchOutcome,
        iconsDir: URL
    ) {
        inFlightTasks.removeValue(forKey: key)
        activeFetchCount = max(0, activeFetchCount - 1)

        let now = Date().timeIntervalSince1970
        let prev = metadataByURLKey[key]
        let mergedTitle = outcome.title ?? prev?.title
        let mergedSiteName = outcome.siteName ?? prev?.siteName
        let mergedFaviconURL = outcome.faviconURL ?? prev?.faviconURL

        var persistedIconFile = faviconKeyByURLKey[key]
        if let iconPNG = outcome.faviconPNG, let iconImage = outcome.faviconImage {
            let iconCacheSeed = outcome.faviconURL ?? key
            let fileName = "\(Self.sha256Prefix(iconCacheSeed)).png"
            faviconImageCache.setObject(iconImage, forKey: fileName as NSString)
            faviconKeyByURLKey[key] = fileName
            if let hostKey = URL(string: key)?.host?.lowercased(), !hostKey.isEmpty {
                faviconKeyByHost[hostKey] = fileName
            }
            persistedIconFile = fileName
            faviconRevision &+= 1
            if !isLocal {
                Task.detached(priority: .utility) {
                    try? FileManager.default.createDirectory(at: iconsDir, withIntermediateDirectories: true)
                    let target = iconsDir.appendingPathComponent(fileName)
                    try? iconPNG.write(to: target, options: .atomic)
                }
            }
        }

        let resolved = OrbitResolvedLinkMetadata(
            title: mergedTitle,
            siteName: mergedSiteName,
            faviconURL: mergedFaviconURL,
            fetchedAtEpochSec: now
        )
        metadataByURLKey[key] = resolved

        if !isLocal {
            diskEntries[key] = DiskEntry(
                title: mergedTitle,
                siteName: mergedSiteName,
                faviconURL: mergedFaviconURL,
                faviconFileName: persistedIconFile,
                fetchedAtEpochSec: now
            )
            scheduleDiskPersist()
        }

        drainPendingQueue()
    }

    private func drainPendingQueue() {
        while activeFetchCount < maxConcurrentFetches, !pendingQueue.isEmpty {
            let next = pendingQueue.removeFirst()
            if inFlightTasks[next.key] == nil {
                startFetch(key: next.key, rawURL: next.url, isLocal: next.isLocal)
            }
        }
    }

    private struct FetchOutcome: @unchecked Sendable {
        let title: String?
        let siteName: String?
        let faviconURL: String?
        let faviconImage: NSImage?
        let faviconPNG: Data?
    }

    private nonisolated static func performNetworkFetch(
        rawURL: String,
        isLocal: Bool,
        sessionConfiguration: URLSessionConfiguration
    ) async -> FetchOutcome {
        guard let targetURL = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              OrbitLinkHTMLMetadataParser.isAllowedFetchURL(targetURL, allowLoopback: isLocal) else {
            return FetchOutcome(title: nil, siteName: nil, faviconURL: nil, faviconImage: nil, faviconPNG: nil)
        }

        let delegate = OrbitLinkRedirectGuardDelegate(originalURL: targetURL, allowLoopback: isLocal)
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: targetURL)
        request.httpMethod = "GET"
        request.timeoutInterval = isLocal ? 1.8 : 4.5
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")
        let preferredLang = Locale.preferredLanguages.prefix(2).joined(separator: ", ")
        if !preferredLang.isEmpty {
            request.setValue("\(preferredLang),en;q=0.8", forHTTPHeaderField: "Accept-Language")
        }

        var parsedMeta: OrbitParsedHTMLMetadata?
        var finalURL: URL = targetURL

        do {
            let (asyncBytes, response) = try await session.bytes(for: request)
            if let responseURL = response.url {
                finalURL = responseURL
            }
            if let http = response as? HTTPURLResponse {
                let statusOK = (200...399).contains(http.statusCode)
                let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                let isHTML = contentType.isEmpty
                    || contentType.contains("text/html")
                    || contentType.contains("application/xhtml+xml")
                if statusOK && isHTML {
                    var buffer = Data()
                    buffer.reserveCapacity(16_384)
                    let closeMarkerBytes: [UInt8] = Array("</head>".utf8)

                    for try await byte in asyncBytes {
                        buffer.append(byte)
                        if buffer.count >= maxHTMLBytes {
                            break
                        }
                        if byte == UInt8(ascii: ">"), buffer.count >= 7 {
                            let tail = buffer.suffix(7)
                            let matchesHeadClose = zip(tail, closeMarkerBytes).allSatisfy { raw, expected in
                                let lower = (raw >= 65 && raw <= 90) ? (raw + 32) : raw
                                return lower == expected
                            }
                            if matchesHeadClose {
                                break
                            }
                        }
                    }
                    let html = OrbitLinkHTMLMetadataParser.decodeHTMLString(
                        data: buffer,
                        headerEncodingName: http.textEncodingName
                    )
                    parsedMeta = OrbitLinkHTMLMetadataParser.parse(
                        html: html,
                        originalURL: targetURL,
                        finalURL: finalURL
                    )
                }
            }
        } catch {
            // Fall through to `/favicon.ico` origin attempt below when page GET fails or times out.
        }

        let faviconCandidates = parsedMeta?.faviconCandidates
            ?? OrbitLinkHTMLMetadataParser.fallbackOriginFaviconURLs(originalURL: targetURL, finalURL: finalURL)

        var resolvedFaviconURL: String?
        var resolvedImage: NSImage?
        var resolvedPNG: Data?

        for candidate in faviconCandidates.prefix(4) {
            if candidate.scheme?.lowercased() == "data" {
                if let rawData = OrbitFaviconDecoder.decodeDataURI(candidate),
                   let decoded = OrbitFaviconDecoder.decodeRetinaFavicon(from: rawData) {
                    resolvedFaviconURL = candidate.absoluteString
                    resolvedImage = decoded.image
                    resolvedPNG = decoded.pngData
                    break
                }
                continue
            }

            guard OrbitLinkHTMLMetadataParser.isAllowedFetchURL(candidate, allowLoopback: isLocal) else {
                continue
            }
            var iconReq = URLRequest(url: candidate)
            iconReq.httpMethod = "GET"
            iconReq.timeoutInterval = isLocal ? 1.5 : 3.5
            iconReq.setValue("image/png,image/x-icon,image/vnd.microsoft.icon,image/webp,image/*;q=0.8", forHTTPHeaderField: "Accept")
            iconReq.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )

            do {
                let (iconBytes, iconResp) = try await session.bytes(for: iconReq)
                if let http = iconResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    continue
                }
                var iconData = Data()
                iconData.reserveCapacity(8_192)
                var exceededLimit = false
                for try await byte in iconBytes {
                    iconData.append(byte)
                    if iconData.count > maxFaviconBytes {
                        exceededLimit = true
                        break
                    }
                }
                guard !exceededLimit, !iconData.isEmpty else { continue }
                if let decoded = OrbitFaviconDecoder.decodeRetinaFavicon(from: iconData) {
                    resolvedFaviconURL = candidate.absoluteString
                    resolvedImage = decoded.image
                    resolvedPNG = decoded.pngData
                    break
                }
            } catch {
                continue
            }
        }

        return FetchOutcome(
            title: parsedMeta?.title,
            siteName: parsedMeta?.siteName,
            faviconURL: resolvedFaviconURL,
            faviconImage: resolvedImage,
            faviconPNG: resolvedPNG
        )
    }

    // MARK: - Bounded Disk Cache Persistence

    private func loadDiskIndex() {
        let indexURL = cacheDirectory.appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([String: DiskEntry].self, from: data) else {
            return
        }
        let now = Date().timeIntervalSince1970
        for (key, entry) in decoded {
            // Drop expired entries older than 7 days on startup.
            if now - entry.fetchedAtEpochSec > 7 * 24 * 60 * 60 { continue }
            diskEntries[key] = entry
            metadataByURLKey[key] = OrbitResolvedLinkMetadata(
                title: entry.title,
                siteName: entry.siteName,
                faviconURL: entry.faviconURL,
                fetchedAtEpochSec: entry.fetchedAtEpochSec
            )
            if let fileName = entry.faviconFileName, !fileName.isEmpty {
                faviconKeyByURLKey[key] = fileName
                if let hostKey = URL(string: key)?.host?.lowercased(), !hostKey.isEmpty {
                    faviconKeyByHost[hostKey] = fileName
                }
            }
        }
    }

    private func scheduleDiskPersist() {
        diskPersistTask?.cancel()
        let snapshot: [String: DiskEntry]
        if diskEntries.count > Self.maxDiskEntries {
            let trimmed = diskEntries.sorted { $0.value.fetchedAtEpochSec > $1.value.fetchedAtEpochSec }
                .prefix(Self.maxDiskEntries)
            snapshot = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
            diskEntries = snapshot
        } else {
            snapshot = diskEntries
        }
        let dir = cacheDirectory
        diskPersistTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let indexURL = dir.appendingPathComponent("index.json")
            if let encoded = try? JSONEncoder().encode(snapshot) {
                try? encoded.write(to: indexURL, options: .atomic)
            }
        }
    }

    private nonisolated static func sha256Prefix(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}
