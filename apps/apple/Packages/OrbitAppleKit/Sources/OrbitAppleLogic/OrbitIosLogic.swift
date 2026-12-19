import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// MARK: - Path & File Target Logic

public enum OrbitPathLogic {
    /// Normalizes path separators (including Windows verbatim `\\?\` / `\\?\UNC\` prefixes),
    /// collapses repeated slashes, and drops trailing slashes except for `/`.
    public static func normalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var stripped = trimmed
        let uncPrefix = "\\\\?\\unc\\"
        if stripped.count >= uncPrefix.count,
           stripped.prefix(uncPrefix.count).lowercased() == uncPrefix {
            stripped = "\\\\" + String(stripped.dropFirst(uncPrefix.count))
        } else if stripped.hasPrefix("\\\\?\\") {
            stripped = String(stripped.dropFirst(4))
        }

        let isUnc = stripped.hasPrefix("\\\\") || stripped.hasPrefix("//")
        var result = stripped.replacingOccurrences(of: "\\", with: "/")
        // Preserve URL scheme slashes when normalizing file URLs elsewhere; here collapse repeated slashes.
        while result.contains("//") {
            result = result.replacingOccurrences(of: "//", with: "/")
        }
        if isUnc, result.hasPrefix("/") {
            result = "/" + result
        }
        if result.count > 1, result.hasSuffix("/") {
            let chars = Array(result)
            let isDriveRoot = chars.count == 3 && chars[0].isLetter && chars[1] == ":" && chars[2] == "/"
            if !isDriveRoot && result != "//" {
                result.removeLast()
            }
        }
        return result
    }

    public static func workspaceScopeKey(hostId: String, cwd: String) -> String {
        "\(hostId)::\(normalizePath(cwd))"
    }

    public static func areCanonicalPathsEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalizePath(lhs)
        let b = normalizePath(rhs)
        return !a.isEmpty && a == b
    }

    /// Abbreviates `/Users/<name>`, `/home/<name>`, or `<Drive>:/Users/<name>` prefixes to `~`.
    public static func compactPath(_ raw: String) -> String {
        let norm = normalizePath(raw)
        guard !norm.isEmpty else { return "" }

        for homePrefix in ["/Users/", "/home/"] {
            if norm.hasPrefix(homePrefix) {
                let rest = String(norm.dropFirst(homePrefix.count))
                if let slashIdx = rest.firstIndex(of: "/") {
                    let tail = String(rest[slashIdx...])
                    return "~" + tail
                }
                if !rest.isEmpty {
                    return "~"
                }
            }
        }

        let chars = Array(norm)
        if chars.count >= 9,
           chars[0].isLetter,
           chars[1] == ":",
           chars[2] == "/" {
            let afterDrive = String(chars.dropFirst(3))
            if afterDrive.lowercased().hasPrefix("users/") {
                let rest = String(afterDrive.dropFirst("users/".count))
                if let slashIdx = rest.firstIndex(of: "/") {
                    let tail = String(rest[slashIdx...])
                    return "~" + tail
                }
                if !rest.isEmpty {
                    return "~"
                }
            }
        }
        return norm
    }

    /// Shortens long paths while keeping up to the trailing two path components for orientation.
    public static func shortPath(_ raw: String) -> String {
        let compacted = compactPath(raw)
        guard !compacted.isEmpty else { return "" }
        if compacted == "/" || compacted == "~" {
            return compacted
        }

        let parts = compacted.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count <= 2 {
            return compacted
        }
        if compacted.hasPrefix("~/"), parts.count == 3 {
            return compacted
        }
        return ".../" + parts.suffix(2).joined(separator: "/")
    }

    /// Returns the relative path inside `cwd` when `rawPath` lies inside `cwd` (handling `~` vs `/Users/<name>`),
    /// `.` when equal to `cwd`, or `shortPath(rawPath)` when outside `cwd`.
    public static func stripWorkspacePrefix(_ rawPath: String, cwd: String) -> String {
        let trimmedRaw = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else { return "" }

        let normPath = normalizePath(trimmedRaw)
        let normCwd = normalizePath(cwd)
        let compactRaw = compactPath(normPath)
        let compactCwd = compactPath(normCwd)

        if !normCwd.isEmpty {
            let isWindowsPath: (String) -> Bool = { p in
                let chars = Array(p)
                return p.hasPrefix("//") || (chars.count >= 2 && chars[0].isLetter && chars[1] == ":")
            }
            let caseFold = isWindowsPath(normPath) && isWindowsPath(normCwd)
            if normPath == normCwd
                || compactRaw == compactCwd
                || (caseFold && normPath.lowercased() == normCwd.lowercased()) {
                return "."
            }
            for (candidatePath, candidateCwd) in [(normPath, normCwd), (compactRaw, compactCwd)] where !candidateCwd.isEmpty {
                let prefix = candidateCwd == "/" ? "/" : (candidateCwd.hasSuffix("/") ? candidateCwd : candidateCwd + "/")
                if candidatePath.hasPrefix(prefix) {
                    let rel = String(candidatePath.dropFirst(prefix.count))
                    return rel.isEmpty ? "." : rel
                }
                if caseFold, candidatePath.lowercased().hasPrefix(prefix.lowercased()) {
                    let rel = String(candidatePath.dropFirst(prefix.count))
                    return rel.isEmpty ? "." : rel
                }
            }
        }

        if normPath.hasPrefix("./") {
            return String(normPath.dropFirst(2))
        }
        if !normPath.hasPrefix("/") && !normPath.hasPrefix("~/") && normPath != "~" {
            return normPath
        }
        return shortPath(normPath)
    }

    /// Returns the workspace-relative path for display labels, keeping relative directory structure intact.
    public static func shortFileLabel(_ path: String, rootCwd: String) -> String {
        stripWorkspacePrefix(path, cwd: rootCwd)
    }

    /// Resolves a board or file reference into a full or workspace-relative path without discarding parent folders.
    public static func resolveWorkspaceFilePath(_ reference: String, rootCwd: String?) -> String {
        let parsed = parseFileTargetAndLine(reference, cwd: nil)
        let path = parsed.path
        guard let rootCwd, !rootCwd.isEmpty else {
            return path
        }
        let normPath = normalizePath(path)
        let normRoot = normalizePath(rootCwd)
        let compactRoot = compactPath(normRoot)
        let compactTarget = compactPath(normPath)
        if normPath.hasPrefix("/") || normPath.hasPrefix("~") {
            let prefix = normRoot == "/" ? "/" : normRoot + "/"
            if normPath.hasPrefix(prefix) {
                return String(normPath.dropFirst(prefix.count))
            }
            let compactPrefix = compactRoot == "/" ? "/" : compactRoot + "/"
            if compactTarget.hasPrefix(compactPrefix) {
                return String(compactTarget.dropFirst(compactPrefix.count))
            }
            return normPath
        }
        if normPath.hasPrefix("./") {
            return String(normPath.dropFirst(2))
        }
        return normPath
    }

    public static func basename(_ path: String) -> String {
        let norm = normalizePath(path)
        guard !norm.isEmpty else { return "" }
        if norm == "/" || norm == "~" { return norm }
        return (norm as NSString).lastPathComponent
    }

    public static func pathExtension(_ path: String) -> String {
        let parsed = parseFileTargetAndLine(path, cwd: nil)
        return (parsed.path as NSString).pathExtension.lowercased()
    }

    public static func isPreviewableImagePath(_ path: String) -> Bool {
        switch pathExtension(path) {
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "ico", "heic", "tiff", "tif":
            return true
        default:
            return false
        }
    }

    /// Returns `true` for raster image files that should open directly in the full-screen native
    /// image gallery without passing through the half-sheet file viewer (excludes `.svg`, which
    /// the daemon serves as `content_kind = "text"` XML source).
    public static func isDirectImagePreviewPath(_ path: String) -> Bool {
        switch pathExtension(path) {
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico", "heic", "heif", "avif", "tiff", "tif":
            return true
        default:
            return false
        }
    }

    public static func isMarkdownPath(_ path: String) -> Bool {
        switch pathExtension(path) {
        case "md", "mdx", "markdown", "rmd":
            return true
        default:
            return false
        }
    }

    public struct FileTarget: Equatable, Sendable {
        public let path: String
        public let line: Int?
        public let endLine: Int?

        public init(path: String, line: Int? = nil, endLine: Int? = nil) {
            self.path = path
            self.line = line
            self.endLine = endLine
        }
    }

    /// Parses file references such as `file:///path/to/file.swift#L12-L20`, `src/foo.rs:42`, or `src/foo.rs:42:5`.
    public static func parseFileTargetAndLine(_ rawTarget: String, cwd: String? = nil) -> FileTarget {
        var working = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        if working.hasPrefix("file://") {
            if let url = URL(string: working), url.isFileURL {
                let pathPart = url.path
                if let fragment = url.fragment, !fragment.isEmpty {
                    working = pathPart + "#" + fragment
                } else {
                    working = pathPart
                }
            } else {
                working = String(working.dropFirst("file://".count))
                if let decoded = working.removingPercentEncoding {
                    working = decoded
                }
            }
        }

        var line: Int?
        var endLine: Int?

        if let hashRange = working.range(of: "#", options: .backwards) {
            let fragment = String(working[hashRange.upperBound...])
            let base = String(working[..<hashRange.lowerBound])
            let parsedRange = parseLineFragment(fragment)
            if parsedRange.line != nil {
                line = parsedRange.line
                endLine = parsedRange.endLine
                working = base
            }
        }

        if line == nil {
            // Match trailing `:line` or `:line:column` without breaking Windows drive prefixes (`C:\...`).
            let parts = working.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 2, let lastNum = Int(parts[parts.count - 1]), lastNum > 0 {
                if parts.count >= 3, let prevNum = Int(parts[parts.count - 2]), prevNum > 0 {
                    // `:line:col`
                    let prefixParts = parts.dropLast(2)
                    let joined = prefixParts.joined(separator: ":")
                    if !joined.isEmpty {
                        working = joined
                        line = prevNum
                    }
                } else {
                    let prefixParts = parts.dropLast(1)
                    let joined = prefixParts.joined(separator: ":")
                    if !joined.isEmpty {
                        working = joined
                        line = lastNum
                    }
                }
            }
        }

        let normalized = normalizePath(working)
        let resolved: String
        if let cwd, !cwd.isEmpty {
            resolved = stripWorkspacePrefix(normalized, cwd: cwd)
        } else {
            resolved = normalized
        }
        return FileTarget(path: resolved, line: line, endLine: endLine)
    }

    private static func parseLineFragment(_ fragment: String) -> (line: Int?, endLine: Int?) {
        let upper = fragment.uppercased()
        guard upper.hasPrefix("L") else { return (nil, nil) }
        let body = String(upper.dropFirst())
        if let dashIdx = body.firstIndex(of: "-") {
            let startStr = String(body[..<dashIdx]).replacingOccurrences(of: "L", with: "")
            let endStr = String(body[body.index(after: dashIdx)...]).replacingOccurrences(of: "L", with: "")
            if let start = Int(startStr), start > 0 {
                let end = Int(endStr)
                return (start, (end ?? 0) > 0 ? end : nil)
            }
            return (nil, nil)
        }
        if let single = Int(body), single > 0 {
            return (single, nil)
        }
        return (nil, nil)
    }
}

// MARK: - Directory Browser Path & Breadcrumb Logic (Shared by DirectoryBrowserSheet & Tests)

public struct DirectoryBreadcrumbSegment: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let targetPath: String
    public let isEllipsis: Bool

    public init(id: String, label: String, targetPath: String, isEllipsis: Bool = false) {
        self.id = id
        self.label = label
        self.targetPath = targetPath
        self.isEllipsis = isEllipsis
    }
}

public enum OrbitDirectoryPathLogic {
    public static func stripWindowsVerbatimPrefix(_ path: String) -> String {
        let uncPrefix = "\\\\?\\unc\\"
        if path.count >= uncPrefix.count,
           path.prefix(uncPrefix.count).lowercased() == uncPrefix {
            return "\\\\" + String(path.dropFirst(uncPrefix.count))
        }
        if path.hasPrefix("\\\\?\\") {
            return String(path.dropFirst(4))
        }
        return path
    }

    public static func isWindowsDrivePath(_ path: String) -> Bool {
        let clean = stripWindowsVerbatimPrefix(path)
        let chars = Array(clean)
        guard chars.count >= 2, chars[0].isLetter, chars[1] == ":" else { return false }
        return chars.count == 2 || chars[2] == "\\" || chars[2] == "/"
    }

    public static func isUncPath(_ path: String) -> Bool {
        let clean = stripWindowsVerbatimPrefix(path)
        return clean.hasPrefix("\\\\") || clean.hasPrefix("//")
    }

    /// Returns `true` when `path` uses Windows path semantics (verbatim `\\?\`, drive root `C:...`, or UNC).
    /// POSIX paths starting with a single `/` (even when filenames contain `\`) always return `false`.
    public static func isWindowsPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\\\\?\\") {
            return true
        }
        return isWindowsDrivePath(trimmed) || isUncPath(trimmed)
    }

    /// Filters Orbit managed worktree paths for both Windows (`\worktrees\`, case-insensitive)
    /// and POSIX (`/worktrees/`, slash-only & case-sensitive so POSIX filenames containing `\` stay intact).
    public static func isWorktreePath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isWindowsPath(trimmed) || (!trimmed.hasPrefix("/") && trimmed.contains("\\")) {
            return OrbitPathLogic.normalizePath(trimmed).lowercased().contains("/worktrees/")
        }
        // POSIX: split strictly on `/` and match exact `worktrees` parent directory component.
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return false }
        return parts.dropLast().contains("worktrees")
    }

    public static func resolveCurrentPath(listingPath: String?, fallbackCwd: String) -> String {
        let raw = listingPath ?? fallbackCwd
        let trimmed = stripWindowsVerbatimPrefix(
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        return trimmed.isEmpty ? "~" : trimmed
    }

    public static func resolveFolderName(for path: String) -> String {
        let rawTrimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = stripWindowsVerbatimPrefix(rawTrimmed)
        if clean.isEmpty { return "~" }
        if clean == "~" || clean == "/" || clean == "\\" {
            return clean
        }
        let chars = Array(clean)
        if chars.count == 2, chars[0].isLetter, chars[1] == ":" {
            return "\(clean)\\"
        }
        if chars.count == 3, chars[0].isLetter, chars[1] == ":", (chars[2] == "\\" || chars[2] == "/") {
            return clean
        }
        if isUncPath(clean) {
            let parts = String(clean.dropFirst(2))
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
            if parts.count == 2 {
                let sep = clean.hasPrefix("\\\\") ? "\\" : "/"
                return "\(sep)\(sep)\(parts[0])\(sep)\(parts[1])"
            }
            if let last = parts.last, !last.isEmpty {
                return last
            }
            return clean
        }
        if isWindowsDrivePath(clean) {
            let rest = chars.count > 2 ? String(chars.dropFirst(2)) : ""
            let parts = rest
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
            return parts.last ?? clean
        }
        // POSIX path: split strictly on `/` so literal backslashes in filenames are preserved.
        let parts = clean.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        return parts.last ?? clean
    }

    public static func computeBreadcrumbSegments(for path: String) -> [DirectoryBreadcrumbSegment] {
        let rawTrimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = stripWindowsVerbatimPrefix(rawTrimmed)
        if trimmed.isEmpty || trimmed == "~" {
            return [DirectoryBreadcrumbSegment(id: "root_~", label: "~", targetPath: "~")]
        }
        if trimmed == "/" || trimmed == "\\" {
            return [DirectoryBreadcrumbSegment(id: "root_/", label: "/", targetPath: "/")]
        }

        var segments: [DirectoryBreadcrumbSegment] = []

        if isWindowsDrivePath(trimmed) {
            let chars = Array(trimmed)
            let drivePrefix = String(chars[0...1])
            let sep = trimmed.count == 2 || trimmed.contains("\\") ? "\\" : "/"
            let driveRoot = "\(drivePrefix)\(sep)"
            segments.append(DirectoryBreadcrumbSegment(
                id: "drive_\(driveRoot)",
                label: driveRoot,
                targetPath: driveRoot
            ))
            let rest = chars.count > 2 ? String(chars.dropFirst(2)) : ""
            let parts = rest
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
            var running = drivePrefix
            for (idx, part) in parts.enumerated() {
                running += "\(sep)\(part)"
                segments.append(DirectoryBreadcrumbSegment(
                    id: "seg_\(idx)_\(running)",
                    label: part,
                    targetPath: running
                ))
            }
        } else if isUncPath(trimmed) {
            let sep = trimmed.hasPrefix("\\\\") ? "\\" : "/"
            let parts = String(trimmed.dropFirst(2))
                .split(whereSeparator: { $0 == "/" || $0 == "\\" })
                .map(String.init)
                .filter { !$0.isEmpty }
            if parts.count >= 2 {
                let shareRoot = "\(sep)\(sep)\(parts[0])\(sep)\(parts[1])"
                segments.append(DirectoryBreadcrumbSegment(
                    id: "unc_\(shareRoot)",
                    label: shareRoot,
                    targetPath: shareRoot
                ))
                var running = shareRoot
                for (idx, part) in parts.dropFirst(2).enumerated() {
                    running += "\(sep)\(part)"
                    segments.append(DirectoryBreadcrumbSegment(
                        id: "seg_\(idx)_\(running)",
                        label: part,
                        targetPath: running
                    ))
                }
            } else if let host = parts.first {
                let hostRoot = "\(sep)\(sep)\(host)"
                segments.append(DirectoryBreadcrumbSegment(
                    id: "unc_\(hostRoot)",
                    label: hostRoot,
                    targetPath: hostRoot
                ))
            } else {
                segments.append(DirectoryBreadcrumbSegment(id: "root_/", label: "/", targetPath: "/"))
            }
        } else if trimmed.hasPrefix("/") {
            // POSIX absolute path: split strictly on `/` (backslashes are legal filename characters on POSIX).
            let parts = trimmed
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty }
            // Auto-collapse /Users/<name> or /home/<name> into clean ~ root (H-40)
            if parts.count >= 2 && (parts[0] == "Users" || parts[0] == "home") {
                let homePath = "/\(parts[0])/\(parts[1])"
                segments.append(DirectoryBreadcrumbSegment(id: "home_\(homePath)", label: "~", targetPath: homePath))
                var running = homePath
                for (idx, part) in parts.dropFirst(2).enumerated() {
                    running += "/\(part)"
                    segments.append(DirectoryBreadcrumbSegment(id: "seg_\(idx)_\(running)", label: part, targetPath: running))
                }
            } else {
                segments.append(DirectoryBreadcrumbSegment(id: "root_/", label: "/", targetPath: "/"))
                var running = ""
                for (idx, part) in parts.enumerated() {
                    running += "/\(part)"
                    segments.append(DirectoryBreadcrumbSegment(id: "seg_\(idx)_\(running)", label: part, targetPath: running))
                }
            }
        } else {
            let isWindowsRelative = trimmed.hasPrefix("~\\")
                || (trimmed.contains("\\") && !trimmed.contains("/") && !trimmed.hasPrefix("~/"))
            let sep = isWindowsRelative ? "\\" : "/"
            let parts: [String] = isWindowsRelative
                ? trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init).filter { !$0.isEmpty }
                : trimmed.split(separator: "/").map(String.init).filter { !$0.isEmpty }
            var running = ""
            for (idx, part) in parts.enumerated() {
                running = idx == 0 ? part : "\(running)\(sep)\(part)"
                segments.append(DirectoryBreadcrumbSegment(id: "rel_\(idx)_\(running)", label: part, targetPath: running))
            }
        }

        if segments.count > 4 {
            return [
                segments[0],
                DirectoryBreadcrumbSegment(id: "ellipsis", label: "…", targetPath: "", isEllipsis: true),
                segments[segments.count - 2],
                segments[segments.count - 1],
            ]
        }
        return segments
    }

    private static func normalizePosixPath(_ raw: String) -> String {
        var s = raw
        while s.contains("//") {
            s = s.replacingOccurrences(of: "//", with: "/")
        }
        if s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    private static func isPosixHomeRoot(_ path: String) -> Bool {
        let norm = normalizePosixPath(path)
        if norm == "~" || norm == "/root" {
            return true
        }
        guard norm.hasPrefix("/") else { return false }
        let parts = norm.split(separator: "/").map(String.init)
        return parts.count == 2 && (parts[0] == "Users" || parts[0] == "home")
    }

    /// Validates whether the remote daemon's canonicalized `resolved` directory satisfies
    /// the user's `requested` path (case-insensitive for Windows paths; strictly slash-only
    /// and case-sensitive for POSIX paths).
    public static func isRequestedPathSatisfied(requested: String, resolved: String) -> Bool {
        let rawReq = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawResp = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
        let normReq = stripWindowsVerbatimPrefix(rawReq)
        let normResp = stripWindowsVerbatimPrefix(rawResp)
        guard !normResp.isEmpty else { return false }
        if normReq.isEmpty || normReq == "~" || normReq == "~/" || normReq == "~\\" {
            return true
        }

        let windowsContext = isWindowsPath(rawReq) || isWindowsPath(rawResp) || rawReq.hasPrefix("~\\")
        if windowsContext {
            let canonReq = OrbitPathLogic.normalizePath(normReq)
            let canonResp = OrbitPathLogic.normalizePath(normResp)
            if !canonReq.isEmpty && canonReq.lowercased() == canonResp.lowercased() {
                return true
            }
            if canonReq.hasPrefix("~/") {
                let suffix = String(canonReq.dropFirst(1))
                if canonResp.lowercased().hasSuffix(suffix.lowercased()) {
                    return true
                }
            }
            let respCompact = OrbitPathLogic.compactPath(canonResp)
            return respCompact != "~"
        }

        // POSIX host semantics: slash-only, case-sensitive.
        let posixReq = normalizePosixPath(normReq)
        let posixResp = normalizePosixPath(normResp)
        if posixReq == posixResp {
            return true
        }
        if posixReq.hasPrefix("~/") {
            let suffix = String(posixReq.dropFirst(1))
            if posixResp.hasSuffix(suffix) {
                return true
            }
            // Differing only by case on a POSIX host must NOT satisfy a tilde request.
            if posixResp.lowercased().hasSuffix(suffix.lowercased()) {
                return false
            }
            return !isPosixHomeRoot(posixResp)
        }
        if posixReq.hasPrefix("/") {
            let standardizedReq = (posixReq as NSString).standardizingPath
            if standardizedReq == posixResp {
                return true
            }
            if standardizedReq.lowercased() == posixResp.lowercased() {
                return false
            }
        }
        // `orbit-daemon` canonicalizes existing directories (resolving symlinks such as
        // `/tmp` -> `/private/tmp` or symlinked workspaces) and only falls back to the
        // remote home directory when the requested directory does not exist.
        return !isPosixHomeRoot(posixResp)
    }
}

// MARK: - Markdown Links & Table Guard Logic

public enum OrbitMarkdownLinkLogic {
    public enum ParsedLink: Equatable, Sendable {
        case externalWeb(URL)
        case mailto(URL)
        case filePath(OrbitPathLogic.FileTarget)
        case anchor(String)
        case unknown(String)
    }

    public static func parseLink(_ raw: String, workspaceCwd: String? = nil) -> ParsedLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unknown(raw) }

        if trimmed.hasPrefix("#") {
            return .anchor(String(trimmed.dropFirst()))
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("file://") {
            return .filePath(OrbitPathLogic.parseFileTargetAndLine(trimmed, cwd: workspaceCwd))
        }
        if let editorFilePath = extractEditorSchemeFilePath(trimmed) {
            return .filePath(OrbitPathLogic.parseFileTargetAndLine(editorFilePath, cwd: workspaceCwd))
        }
        if OrbitExternalLinkLogic.isDangerousScheme(trimmed) {
            return .unknown(trimmed)
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: trimmed) {
                return .externalWeb(url)
            }
        }
        if lower.hasPrefix("mailto:") {
            if let url = URL(string: trimmed) {
                return .mailto(url)
            }
        }
        if OrbitExternalLinkLogic.isSafeNonWebSchemeLink(trimmed), let url = URL(string: trimmed) {
            return .externalWeb(url)
        }
        if trimmed.contains("://") {
            return .unknown(trimmed)
        }
        if trimmed.hasPrefix("/")
            || trimmed.hasPrefix("./")
            || trimmed.hasPrefix("../")
            || trimmed.hasPrefix("~/")
            || looksLikeWorkspaceFilePath(trimmed) {
            return .filePath(OrbitPathLogic.parseFileTargetAndLine(trimmed, cwd: workspaceCwd))
        }
        return .unknown(trimmed)
    }

    private static func extractEditorSchemeFilePath(_ raw: String) -> String? {
        let lower = raw.lowercased()
        let prefixes = ["vscode://file", "vscode-insiders://file", "cursor://file", "zed://file"]
        for prefix in prefixes where lower.hasPrefix(prefix) {
            var rest = String(raw.dropFirst(prefix.count))
            guard rest.hasPrefix("/") else { return nil }
            if rest.hasPrefix("//") {
                rest = String(rest.dropFirst())
            }
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    private static func looksLikeWorkspaceFilePath(_ raw: String) -> Bool {
        let noFrag = raw.split(separator: "#", maxSplits: 1).first.map(String.init) ?? raw
        let noLine = OrbitPathLogic.parseFileTargetAndLine(noFrag, cwd: nil).path
        if noLine.contains("/") {
            return !noLine.contains(" ")
        }
        let ext = (noLine as NSString).pathExtension
        return !ext.isEmpty && !noLine.contains(" ")
    }

    /// Returns true if lines use Unicode box-drawing characters (like `│`, `┌`, `─`) rather than Markdown `|---|` tables.
    public static func isASCIIBoxTableFalsePositive(_ lines: [String]) -> Bool {
        let boxChars: Set<Character> = [
            "│", "┃", "┌", "┐", "└", "┘", "├", "┤", "┬", "┴", "┼",
            "─", "━", "═", "║", "╔", "╗", "╚", "╝", "╠", "╣", "╦", "╩", "╬"
        ]
        var hasBoxDrawing = false
        var hasStandardPipeSeparator = false

        for line in lines {
            if line.contains(where: { boxChars.contains($0) }) {
                hasBoxDrawing = true
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("|") && trimmed.contains("---") {
                let allowed = CharacterSet(charactersIn: "|-: \t")
                if trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
                    hasStandardPipeSeparator = true
                }
            }
        }

        return hasBoxDrawing && !hasStandardPipeSeparator
    }
}

// MARK: - Agent Status, Scope, Models, and Badges Logic

public enum OrbitBadgeTone: String, Equatable, Sendable {
    case none
    case muted
    case accent
    case critical
}

public enum OrbitAgentLogic {
    private static let genericHandles: Set<String> = [
        "codex", "claude", "claude_code", "claude code", "agy", "antigravity",
        "gemini", "opencode", "cursor", "agent", "assistant", "session",
        "peer", "worker", "default", "orbit"
    ]

    /// True if a handle is a generic provider/harness placeholder that should not hide a richer title.
    public static func isGenericHarnessHandle(_ raw: String?) -> Bool {
        guard let raw else { return true }
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
        if trimmed.isEmpty { return true }
        if genericHandles.contains(trimmed) { return true }

        let prefixes = [
            "claude-code", "claude_code", "claude code",
            "antigravity", "opencode", "assistant",
            "codex", "claude", "gemini", "cursor",
            "session", "worker", "agent", "peer", "agy"
        ]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            let suffix = trimmed.dropFirst(prefix.count)
            let stripped = suffix.drop(while: { $0 == "-" || $0 == "_" || $0 == " " })
            if stripped.isEmpty || stripped.allSatisfy({ $0.isNumber }) {
                return true
            }
        }
        return false
    }

    private static let foregroundRunningStatuses: Set<String> = [
        "running", "working", "thinking", "streaming", "starting",
        "busy", "executing", "initializing", "connecting", "resuming"
    ]

    /// True when a status label describes a background-only waiting state (matching Desktop `isAgentBackgroundWaiting`).
    public static func isBackgroundWaitingStatusLabel(_ statusRaw: String?) -> Bool {
        let lower = (statusRaw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return false }
        if lower.hasPrefix("waiting") || lower == "background task" {
            return true
        }
        guard lower.hasPrefix("running") else { return false }
        let rest = lower.dropFirst("running".count).drop(while: { $0.isWhitespace })
        guard rest.hasPrefix("(") else { return false }
        let firstLine = rest.prefix(while: { $0 != "\n" && $0 != "\r" })
        return firstLine.contains("background task")
    }

    /// True only when the agent has an active foreground turn/execution, excluding idle background-waiting states.
    public static func isAgentForegroundRunning(
        statusRaw: String?,
        hasActiveTurn: Bool
    ) -> Bool {
        let normalized = (statusRaw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if isBackgroundWaitingStatusLabel(normalized) {
            return false
        }
        if normalized == "idle" || normalized == "completed" || normalized == "failed" || normalized == "error" || normalized == "stopped" || normalized == "closed" {
            return hasActiveTurn
        }
        if hasActiveTurn { return true }
        return foregroundRunningStatuses.contains(normalized)
    }

    /// True when the agent is not actively streaming in the foreground, yet still has live background tasks.
    public static func isAgentBackgroundWaiting(
        statusRaw: String?,
        hasActiveTurn: Bool,
        hasBackgroundTasks: Bool
    ) -> Bool {
        if isBackgroundWaitingStatusLabel(statusRaw) {
            return hasBackgroundTasks || !hasActiveTurn
        }
        guard hasBackgroundTasks else { return false }
        return !isAgentForegroundRunning(statusRaw: statusRaw, hasActiveTurn: hasActiveTurn)
    }

    /// Resolves clean user-visible prompt text from Rust `displayText` / `slashDirective`,
    /// avoiding leaking raw Orbit protocol envelopes when `displayText` is intentionally empty.
    public static func resolvedUserPromptText(
        displayText: String,
        slashDirective: String?,
        rawText: String
    ) -> String {
        let cleanDisplay = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSlash = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanDisplay.isEmpty {
            return cleanSlash.isEmpty ? cleanDisplay : "\(cleanSlash) \(cleanDisplay)"
        }
        if !cleanSlash.isEmpty {
            return cleanSlash
        }
        let cleanRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerRaw = cleanRaw.lowercased()
        if lowerRaw.hasPrefix("<orbit-")
            || lowerRaw.hasPrefix("<workspace_rules")
            || lowerRaw.hasPrefix("<workflow_instruction")
            || lowerRaw.hasPrefix("<attached_context") {
            return ""
        }
        return cleanRaw
    }

    private static func hasCaseInsensitiveWordPrefix(_ text: String, prefix: String) -> Bool {
        guard let range = text.range(of: prefix, options: [.caseInsensitive, .anchored]) else {
            return false
        }
        if range.upperBound == text.endIndex {
            return true
        }
        let next = text[range.upperBound]
        return !(next.isLetter || next.isNumber || next == "_")
    }

    /// Returns true when a wakeup segment represents a transient `Waiting for ...` state.
    public static func isWaitingWakeupLabel(_ label: String?) -> Bool {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        return hasCaseInsensitiveWordPrefix(trimmed, prefix: "waiting for")
    }

    /// Returns true when a wakeup segment should be hidden from the main conversation stream
    /// (matching Desktop `isHiddenWakeupLabel`: hides `Waiting for ...` and `Resumed from background task`).
    public static func isHiddenWakeupLabel(_ label: String?) -> Bool {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return true
        }
        return isWaitingWakeupLabel(trimmed)
            || hasCaseInsensitiveWordPrefix(trimmed, prefix: "resumed from background task")
            || trimmed.hasPrefix("已从后台任务恢复")
            || trimmed.hasPrefix("バックグラウンドタスクから再開")
    }

    /// Single source of truth for whether a step group is actively executing in the foreground
    /// (matching Desktop `TurnStageSection`: once prose/notice follows, or the foreground turn settles,
    /// the group folds cleanly even if it spawned a background `Schedule` / `Shell` task).
    public static func isStepGroupLiveActive(
        isTurnActive: Bool,
        hasFollowingContent: Bool,
        hasRunningStep: Bool,
        isLastVisibleSegment: Bool,
        unrecoveredFailureCount: UInt32
    ) -> Bool {
        guard isTurnActive && !hasFollowingContent else { return false }
        let isTrailingFailedGroup = !hasRunningStep && unrecoveredFailureCount > 0
        return hasRunningStep || (isLastVisibleSegment && !isTrailingFailedGroup)
    }

    /// Single source of truth for whether a `markAgentSeen` RPC should be dispatched.
    /// When `force` is true (e.g. explicitly opening a thread or clearing `AttentionState::Finished` / `ManualUnread`),
    /// always dispatch even if `nextSeq <= lastMarkedSeq` or `nextSeq == 0`.
    public static func shouldDispatchMarkAgentSeen(
        lastMarkedSeq: UInt64?,
        nextSeq: UInt64,
        force: Bool
    ) -> Bool {
        if force { return true }
        guard let prev = lastMarkedSeq else { return true }
        return nextSeq > prev
    }

    /// Provider switching is permitted only for brand-new drafts (no bound `selectedAgentId`)
    /// or when the active agent record is present and explicitly supports provider switching.
    public static func canSwitchProvider(
        selectedAgentId: String?,
        activeAgentExists: Bool,
        supportsProviderSwitch: Bool
    ) -> Bool {
        if let aid = selectedAgentId, !aid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return activeAgentExists && supportsProviderSwitch
        }
        return true
    }

    /// Canonical deduplication key for model rows across provider aliases and punctuation variants.
    public static func modelDedupeKey(providerId: String, rawModelId: String) -> String {
        let p = normalizedProviderId(providerId)
        var m = rawModelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if m.hasPrefix("\(p)/") {
            m = String(m.dropFirst(p.count + 1))
        } else if m.hasPrefix("antigravity/") {
            m = String(m.dropFirst("antigravity/".count))
        } else if m.hasPrefix("agy/") {
            m = String(m.dropFirst("agy/".count))
        }
        // Normalize version separators (e.g. 4.6 -> 4-6) so alias entries collapse cleanly.
        m = m.replacingOccurrences(of: ".", with: "-")
        return "\(p)::\(m)"
    }

    public static func normalizedProviderId(_ providerId: String) -> String {
        let lower = providerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "agy":
            return "antigravity"
        case "claude-code", "claude":
            return "claude_code"
        default:
            return lower
        }
    }

    public static func stageScopeKey(hostId: String?, agentId: String?) -> String? {
        guard let h = hostId?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty,
              let a = agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty else {
            return nil
        }
        return "\(h)::\(a)"
    }

    public static func dismissedVersionKey(hostId: String, daemonVersion: String?) -> String {
        let v = (daemonVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(hostId)::\(v)"
    }

    public static func overviewBadgeTone(
        hasPendingApproval: Bool,
        hasSubagentApproval: Bool,
        isError: Bool,
        hasUnread: Bool,
        hasBackgroundTasks: Bool,
        isRunning: Bool
    ) -> OrbitBadgeTone {
        if hasPendingApproval || hasSubagentApproval || isError {
            return .critical
        }
        if isRunning || hasUnread {
            return .accent
        }
        if hasBackgroundTasks {
            return .muted
        }
        return .none
    }

    /// Desktop TopBar-aligned Overview / Personal Agent Briefing indicator dot semantics (`#184`).
    /// Never fires when the overview/briefing surface is already visible, and ignores plain
    /// foreground streaming or unread state (which are already visible on the Stage / tabs).
    public static func topBarOverviewBadgeTone(
        isOverviewVisible: Bool,
        isPersonalAgent: Bool,
        briefingNeedsYouCount: Int = 0,
        briefingRunningCount: Int = 0,
        hasPendingApproval: Bool = false,
        hasSubagentApproval: Bool = false,
        isError: Bool = false,
        hasRunningSubagents: Bool = false,
        hasBackgroundTasks: Bool = false,
        hasActiveGoal: Bool = false,
        hasArmedTimers: Bool = false
    ) -> OrbitBadgeTone {
        if isOverviewVisible {
            return .none
        }
        if isPersonalAgent {
            if briefingNeedsYouCount > 0 || hasPendingApproval || hasSubagentApproval {
                return .critical
            }
            if briefingRunningCount > 0 {
                return .accent
            }
            return .none
        }
        if hasPendingApproval || hasSubagentApproval || isError {
            return .critical
        }
        if hasRunningSubagents || hasBackgroundTasks {
            return .accent
        }
        if hasActiveGoal || hasArmedTimers {
            return .muted
        }
        return .none
    }

    /// Distinguishes intentional cleared fields vs unchanged `nil` fields when saving host overrides.
    public static func hostConfigFieldValue(edited: String, original: String?) -> String? {
        let trimmed = edited.trimmingCharacters(in: .whitespacesAndNewlines)
        let origTrimmed = (original ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return origTrimmed.isEmpty ? nil : ""
        }
        return trimmed
    }

    /// Reorders project keys for `targetHostId` while preserving keys belonging to all other hosts.
    public static func reorderProjectKeys(
        existingOrder: [String],
        targetHostProjectKeys: [String],
        movedFromIndex: Int,
        movedToOffset: Int
    ) -> [String] {
        guard targetHostProjectKeys.indices.contains(movedFromIndex) else { return existingOrder }
        var reorderedTarget = targetHostProjectKeys
        let item = reorderedTarget.remove(at: movedFromIndex)
        let boundedDest = max(0, min(reorderedTarget.count, movedToOffset > movedFromIndex ? movedToOffset - 1 : movedToOffset))
        reorderedTarget.insert(item, at: boundedDest)

        let targetSet = Set(targetHostProjectKeys)
        var targetIter = reorderedTarget.makeIterator()
        var merged: [String] = []
        merged.reserveCapacity(max(existingOrder.count, reorderedTarget.count))

        for key in existingOrder {
            if targetSet.contains(key) {
                if let next = targetIter.next() {
                    merged.append(next)
                }
            } else {
                merged.append(key)
            }
        }
        while let remaining = targetIter.next() {
            if !merged.contains(remaining) {
                merged.append(remaining)
            }
        }
        return merged
    }
}

// MARK: - Approval & Decision Logic

public enum OrbitDecisionKind: String, Equatable, Sendable {
    case allowOnce
    case allowSession
    case allowAlways
    case decline
    case cancel
    case custom
}

public struct OrbitInspectableDecisionPayload: Equatable, Sendable {
    public let command: String?
    public let diff: String?
    public let path: String?
    public let formattedArgsJson: String?

    public var hasInspectableContent: Bool {
        command != nil || diff != nil || path != nil || formattedArgsJson != nil
    }
}

public enum OrbitDecisionLogic {
    /// Classifies approval decision identifiers safely so deny/decline/cancel never fall through to allow styling.
    public static func classify(_ raw: String) -> OrbitDecisionKind {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")

        if lower == "cancel" || lower == "dismiss" || lower == "skip" || lower.contains("cancel") {
            return .cancel
        }
        if lower == "decline" || lower == "deny" || lower == "reject" || lower == "refuse"
            || lower == "block" || lower == "abort" || lower == "no"
            || lower.contains("decline") || lower.contains("deny") || lower.contains("reject") {
            return .decline
        }
        if lower == "allow_always" || lower == "always_allow" || lower == "always" || lower == "allow_all"
            || lower.contains("always") {
            return .allowAlways
        }
        if lower == "allow_for_session" || lower == "allow_session" || lower == "session" || lower.contains("session") {
            return .allowSession
        }
        if lower == "allow" || lower == "allow_once" || lower == "once" || lower == "approve"
            || lower == "accept" || lower == "confirm" || lower == "proceed" || lower == "continue" || lower == "yes"
            || lower.contains("allow") || lower.contains("approve") {
            return .allowOnce
        }
        return .custom
    }

    public static func decisionLabel(_ raw: String) -> String {
        switch classify(raw) {
        case .allowOnce:
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "approve" { return "Approve" }
            if lower == "accept" { return "Accept" }
            if lower == "allow" { return "Allow" }
            return "Allow Once"
        case .allowSession:
            return "Allow for Session"
        case .allowAlways:
            return "Always Allow"
        case .decline:
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.contains("deny") { return "Deny" }
            if lower.contains("reject") { return "Reject" }
            return "Decline"
        case .cancel:
            return "Cancel"
        case .custom:
            let cleaned = raw
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? "Submit" : cleaned.capitalized
        }
    }

    public static func isDestructiveOrDenial(_ raw: String) -> Bool {
        let kind = classify(raw)
        return kind == .decline || kind == .cancel
    }

    public static func clampedDecisionIndex(current: Int, count: Int, delta: Int) -> Int {
        guard count > 0 else { return 0 }
        return max(0, min(count - 1, current + delta))
    }

    public static func inspectablePayload(
        rawArgsJson: String?,
        command: String?,
        diff: String?,
        path: String?
    ) -> OrbitInspectableDecisionPayload {
        let cleanCmd = nonEmptyTrimmed(command)
        let cleanDiff = nonEmptyTrimmed(diff)
        let cleanPath = nonEmptyTrimmed(path)
        var prettyJson: String?
        if let rawJson = nonEmptyTrimmed(rawArgsJson),
           let data = rawJson.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data, options: []),
           JSONSerialization.isValidJSONObject(obj),
           let prettyData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: prettyData, encoding: .utf8) {
            if let dict = obj as? [String: Any], dict.isEmpty {
                prettyJson = nil
            } else if let arr = obj as? [Any], arr.isEmpty {
                prettyJson = nil
            } else {
                prettyJson = str
            }
        } else if let rawJson = nonEmptyTrimmed(rawArgsJson), rawJson != "{}" && rawJson != "[]" {
            prettyJson = rawJson
        }
        return OrbitInspectableDecisionPayload(
            command: cleanCmd,
            diff: cleanDiff,
            path: cleanPath,
            formattedArgsJson: prettyJson
        )
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Composer, Mentions, Queue & Draft Scoping Logic

public enum OrbitComposerTriggerKind: String, Equatable, Sendable {
    case slash
    case mention
}

public struct OrbitComposerTrigger: Equatable, Sendable {
    public let kind: OrbitComposerTriggerKind
    public let query: String
    /// UTF-16 range covering the trigger character (`/` or `@`) plus the typed query up to the cursor.
    public let rangeLocationUtf16: Int
    public let rangeLengthUtf16: Int
}

public enum OrbitComposerLogic {
    public static let maxAttachmentBytes: Int = 25 * 1024 * 1024
    public static let largePasteCharThreshold: Int = 4_000
    public static let largePasteLineThreshold: Int = 100

    /// Maps Rust composer slash command IDs (`supervised`, `auto`, `full`, `plan`, etc.) to SF Symbols.
    public static func iconName(forSlashCommandId id: String) -> String {
        switch id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "supervised", "ask":
            return "shield"
        case "auto", "edits":
            return "checkmark.shield"
        case "full", "full_access", "bypass", "yolo":
            return "flame"
        case "plan":
            return "list.bullet.clipboard"
        case "compact":
            return "arrow.down.right.and.arrow.up.left"
        case "new":
            return "plus.bubble"
        case "clear":
            return "trash"
        case "review", "diff":
            return "doc.text.magnifyingglass"
        case "files", "file":
            return "folder"
        case "board":
            return "rectangle.3.group"
        case "pty", "terminal":
            return "terminal"
        case "subagents":
            return "person.2"
        case "model":
            return "cpu"
        case "effort":
            return "dial.medium"
        default:
            return "command"
        }
    }

    /// Matches Rust `composer.rs` workspace peer candidates (`workspace_peer`, plus legacy `peer`/`all`).
    public static func isPeerMentionCandidate(kind: String, key: String) -> Bool {
        let k = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let keyLower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return k == "workspace_peer" || k == "peer" || k == "all" || keyLower.hasPrefix("peer::")
    }

    public static func isAllPeerMention(key: String, handle: String) -> Bool {
        let keyLower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let handleLower = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return keyLower == "peer::all" || handleLower == "all" || handleLower == "@all"
    }

    /// True only when `text` starts (after optional leading whitespace) with the exact slash
    /// command token `command` (case-insensitive) followed by end-of-string or whitespace.
    /// Prevents prefix collisions like `/reviewers` or escaped `\/review` from matching `/review`.
    public static func matchesLeadingSlashCommand(_ text: String, command: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let cmdLower = command.lowercased()
        guard lower.hasPrefix(cmdLower) else { return false }
        let afterIdx = trimmed.index(trimmed.startIndex, offsetBy: cmdLower.count)
        return afterIdx == trimmed.endIndex || trimmed[afterIdx].isWhitespace
    }

    /// Finds an active `@mention` or `/slash` trigger immediately before `cursorUtf16Offset`,
    /// respecting word boundaries and ignoring emails (`user@domain`) or paths (`/Users/name`).
    public static func findActiveTrigger(in text: String, cursorUtf16Offset: Int) -> OrbitComposerTrigger? {
        let nsText = text as NSString
        let clampedCursor = max(0, min(cursorUtf16Offset, nsText.length))
        guard clampedCursor > 0 else { return nil }

        var idx = clampedCursor - 1
        while idx >= 0 {
            let code = nsText.character(at: idx)
            if isWhitespaceUtf16(code) {
                return nil
            }
            if code == 0x40 /* '@' */ || code == 0x2F /* '/' */ {
                let kind: OrbitComposerTriggerKind = (code == 0x40) ? .mention : .slash
                let validBoundary: Bool
                if idx == 0 {
                    validBoundary = true
                } else if kind == .slash {
                    // Slash commands only activate at start-of-input (ignoring leading whitespace)
                    // so mid-sentence references (`/goal`) and escaped slashes (`\/goal`) never hijack typing.
                    var allLeadingWhitespace = true
                    var j = 0
                    while j < idx {
                        if !isWhitespaceUtf16(nsText.character(at: j)) {
                            allLeadingWhitespace = false
                            break
                        }
                        j += 1
                    }
                    validBoundary = allLeadingWhitespace
                } else {
                    let prev = nsText.character(at: idx - 1)
                    validBoundary = isWhitespaceUtf16(prev)
                        || prev == 0x28 /* '(' */
                        || prev == 0x5B /* '[' */
                        || prev == 0x7B /* '{' */
                }
                if !validBoundary {
                    // A path separator may belong to a mention such as @Sources/App.swift.
                    if kind == .slash {
                        idx -= 1
                        continue
                    }
                    return nil
                }

                let queryRange = NSRange(location: idx + 1, length: clampedCursor - (idx + 1))
                let query = nsText.substring(with: queryRange)
                if kind == .slash && (query.contains("/") || query.contains(":")) {
                    return nil
                }
                return OrbitComposerTrigger(
                    kind: kind,
                    query: query,
                    rangeLocationUtf16: idx,
                    rangeLengthUtf16: clampedCursor - idx
                )
            }
            if idx == 0 { break }
            idx -= 1
        }
        return nil
    }

    /// Replaces the trigger UTF-16 range and returns the updated string plus the new UTF-16 caret position.
    public static func applyAutocompleteInsertion(
        text: String,
        trigger: OrbitComposerTrigger,
        replacement: String
    ) -> (newText: String, newCursorUtf16: Int) {
        let nsText = text as NSString
        let range = NSRange(
            location: max(0, min(trigger.rangeLocationUtf16, nsText.length)),
            length: max(0, min(trigger.rangeLengthUtf16, nsText.length - max(0, min(trigger.rangeLocationUtf16, nsText.length))))
        )
        let afterEnd = range.location + range.length
        let needsTrailingSpace = !replacement.hasSuffix(" ")
            && (afterEnd >= nsText.length || !isWhitespaceUtf16(nsText.character(at: afterEnd)))
        let inserted = needsTrailingSpace ? replacement + " " : replacement
        let updated = nsText.replacingCharacters(in: range, with: inserted)
        let newCursor = range.location + (inserted as NSString).length
        return (updated, newCursor)
    }

    /// Replaces any selected UTF-16 range (safe with emoji surrogate pairs and CRLF) and returns updated text + cursor.
    public static func insertText(
        into text: String,
        selectedRangeUtf16: NSRange,
        insertion: String
    ) -> (newText: String, newCursorUtf16: Int) {
        let nsText = text as NSString
        let loc = max(0, min(selectedRangeUtf16.location, nsText.length))
        let len = max(0, min(selectedRangeUtf16.length, nsText.length - loc))
        let safeRange = NSRange(location: loc, length: len)
        let updated = nsText.replacingCharacters(in: safeRange, with: insertion)
        let newCursor = loc + (insertion as NSString).length
        return (updated, newCursor)
    }

    public static func isLargeTextPaste(_ text: String) -> Bool {
        if text.count >= largePasteCharThreshold { return true }
        var lines = 1
        for ch in text where ch == "\n" {
            lines += 1
            if lines >= largePasteLineThreshold { return true }
        }
        return false
    }

    public static func shouldSubmitOnReturnKey(
        replacementText: String,
        enterToSend: Bool,
        hasMarkedText: Bool
    ) -> Bool {
        enterToSend && !hasMarkedText && replacementText == "\n"
    }

    public static func attachmentExceedsLimit(_ byteCount: Int, maxBytes: Int = maxAttachmentBytes) -> Bool {
        byteCount > maxBytes
    }

    public static func scopedDraftKey(
        hostId: String?,
        agentId: String?,
        draftWorkspaceId: String?,
        draftCwd: String?
    ) -> String {
        let h = (hostId ?? "no-host").trimmingCharacters(in: .whitespacesAndNewlines)
        if let aid = agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !aid.isEmpty {
            return "agent::\(h)::\(aid)"
        }
        if let wid = draftWorkspaceId?.trimmingCharacters(in: .whitespacesAndNewlines), !wid.isEmpty {
            return "workspace::\(h)::\(wid)"
        }
        let normCwd = OrbitPathLogic.normalizePath(draftCwd ?? "")
        return "draft::\(h)::\(normCwd)"
    }

    public static func canCreateWorktreeSession(isWorktreeMode: Bool, isGitRepo: Bool) -> Bool {
        !isWorktreeMode || isGitRepo
    }

    public static func nextUniqueQuoteId(existingIds: [String], baseTurnKey: String) -> String {
        let existing = Set(existingIds)
        if !existing.contains(baseTurnKey) {
            return baseTurnKey
        }
        var suffix = 2
        while existing.contains("\(baseTurnKey)#\(suffix)") {
            suffix += 1
        }
        return "\(baseTurnKey)#\(suffix)"
    }

    public static func mergeQueuedPrompts(_ first: String, _ second: String) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + "\n\n" + b
    }

    public static func reorderQueueIds(_ ids: [String], fromIndex: Int, toOffset: Int) -> [String] {
        guard ids.indices.contains(fromIndex) else { return ids }
        var copy = ids
        let item = copy.remove(at: fromIndex)
        let dest = max(0, min(copy.count, toOffset > fromIndex ? toOffset - 1 : toOffset))
        copy.insert(item, at: dest)
        return copy
    }

    /// Reorders `ids` by moving `fromIndex` directly to final 0-based `toIndex`
    /// (matching HarmonyOS `List.onMove` and Desktop `useInlineSortable` semantics).
    public static func moveQueueIds(_ ids: [String], fromIndex: Int, toIndex: Int) -> [String] {
        guard ids.indices.contains(fromIndex), ids.indices.contains(toIndex), fromIndex != toIndex else {
            return ids
        }
        var copy = ids
        let item = copy.remove(at: fromIndex)
        copy.insert(item, at: toIndex)
        return copy
    }
}

/// Pure vertical inline-sortable geometry helpers for the queued prompts tray.
public enum OrbitQueueReorderLogic {
    /// Computes the destination 0-based index while dragging the row at `fromIndex`
    /// vertically by `translationY` points using midpoint-crossing across neighbor rows.
    public static func targetIndex(
        fromIndex: Int,
        translationY: Double,
        rowHeights: [Double],
        rowSpacing: Double = 2,
        fallbackRowHeight: Double = 36
    ) -> Int {
        let count = rowHeights.count
        guard count > 1, fromIndex >= 0, fromIndex < count else {
            return max(0, min(max(0, count - 1), fromIndex))
        }
        let safeSpacing = max(0, rowSpacing)
        let safeFallback = max(1, fallbackRowHeight)
        let heights = rowHeights.map { $0 > 1 ? $0 : safeFallback }

        var cursor = fromIndex
        var remaining = translationY
        if remaining > 0 {
            while cursor < count - 1 {
                let nextHeight = heights[cursor + 1]
                let step = nextHeight + safeSpacing
                let threshold = step * 0.5
                if remaining >= threshold {
                    remaining -= step
                    cursor += 1
                } else {
                    break
                }
            }
        } else if remaining < 0 {
            while cursor > 0 {
                let prevHeight = heights[cursor - 1]
                let step = prevHeight + safeSpacing
                let threshold = step * 0.5
                if -remaining >= threshold {
                    remaining += step
                    cursor -= 1
                } else {
                    break
                }
            }
        }
        return cursor
    }

    /// Computes vertical displacement applied to a non-dragged row at `index`
    /// while the dragged row moves from `fromIndex` toward `targetIndex`.
    public static func neighborOffsetY(
        forIndex index: Int,
        fromIndex: Int,
        targetIndex: Int,
        draggedRowHeight: Double,
        rowSpacing: Double = 2
    ) -> Double {
        guard fromIndex != targetIndex, index != fromIndex, draggedRowHeight > 0 else { return 0 }
        let shift = draggedRowHeight + max(0, rowSpacing)
        if fromIndex < targetIndex, index > fromIndex, index <= targetIndex {
            return -shift
        }
        if fromIndex > targetIndex, index >= targetIndex, index < fromIndex {
            return shift
        }
        return 0
    }

    /// Computes the signed vertical distance between `fromIndex` and `targetIndex` slots
    /// so the dropped row settles smoothly into its final slot without snapping backward.
    public static func slotDeltaY(
        fromIndex: Int,
        targetIndex: Int,
        rowHeights: [Double],
        rowSpacing: Double = 2,
        fallbackRowHeight: Double = 36
    ) -> Double {
        let count = rowHeights.count
        guard count > 1,
              fromIndex >= 0, fromIndex < count,
              targetIndex >= 0, targetIndex < count,
              fromIndex != targetIndex else {
            return 0
        }
        let safeSpacing = max(0, rowSpacing)
        let safeFallback = max(1, fallbackRowHeight)
        let heights = rowHeights.map { $0 > 1 ? $0 : safeFallback }
        if targetIndex > fromIndex {
            return (fromIndex + 1 ... targetIndex).reduce(0) { $0 + heights[$1] + safeSpacing }
        }
        return -(targetIndex ..< fromIndex).reduce(0) { $0 + heights[$1] + safeSpacing }
    }

    /// Clamps the dragged row's visual vertical translation inside the queue list bounds
    /// plus a small soft overscroll margin.
    public static func clampedTranslationY(
        fromIndex: Int,
        rawTranslationY: Double,
        rowHeights: [Double],
        rowSpacing: Double = 2,
        fallbackRowHeight: Double = 36,
        overscrollAllowance: Double = 4
    ) -> Double {
        let count = rowHeights.count
        guard count > 1, fromIndex >= 0, fromIndex < count else { return 0 }
        let safeSpacing = max(0, rowSpacing)
        let safeFallback = max(1, fallbackRowHeight)
        let heights = rowHeights.map { $0 > 1 ? $0 : safeFallback }
        let allowance = max(0, overscrollAllowance)

        let maxUp = fromIndex > 0
            ? (0 ..< fromIndex).reduce(0) { $0 + heights[$1] + safeSpacing }
            : 0
        let maxDown = fromIndex + 1 < count
            ? (fromIndex + 1 ..< count).reduce(0) { $0 + heights[$1] + safeSpacing }
            : 0
        return min(maxDown + allowance, max(-(maxUp + allowance), rawTranslationY))
    }
}

extension OrbitComposerLogic {

    /// True if `token` appears in `text` delimited on both sides by start/end, whitespace, or punctuation
    /// (prevents `@app` from matching inside `@apple` or `foo@app.com`).
    public static func containsWholeToken(_ text: String, token: String) -> Bool {
        guard !token.isEmpty else { return false }
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: token, range: searchStart..<text.endIndex) {
            let leadingOk: Bool
            if range.lowerBound == text.startIndex {
                leadingOk = true
            } else {
                let prev = text[text.index(before: range.lowerBound)]
                leadingOk = prev.isWhitespace || "([{\"'`,:;!?".contains(prev)
            }
            let trailingOk: Bool
            if range.upperBound == text.endIndex {
                trailingOk = true
            } else {
                let next = text[range.upperBound]
                trailingOk = next.isWhitespace || ")]}\"'`,.;:!?".contains(next)
            }
            if leadingOk && trailingOk {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isWhitespaceUtf16(_ code: unichar) -> Bool {
        code == 0x20 || code == 0x09 || code == 0x0A || code == 0x0D
    }
}

// MARK: - Sidebar, Navigation, & Board Logic

public enum OrbitSidebarLogic {
    /// Generates collision-free row IDs across Needs Attention, Pinned, Workspace Groups, Projects, and Standalone sections.
    public static func scopedRowId(
        section: String,
        hostId: String,
        agentId: String,
        containerId: String? = nil
    ) -> String {
        if let containerId, !containerId.isEmpty {
            return "\(section)::\(hostId)::\(containerId)::\(agentId)"
        }
        return "\(section)::\(hostId)::\(agentId)"
    }

    public static func matchesSearch(
        query: String,
        fields: [String?]
    ) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        return fields.compactMap { $0?.lowercased() }.contains { $0.contains(q) }
    }

    public static func shouldShowLegacyInbox(itemCount: Int) -> Bool {
        itemCount > 0
    }

    /// Matches Desktop `WorkspacePeerStrip` (`workspace-peer-strip.tsx`):
    /// hidden (0px) on standalone ungrouped single-agent threads; shown only for
    /// explicitly curated Mission Workspaces, multi-peer workspaces (`peerCount > 1`),
    /// or workspaces carrying an active conflict warning.
    public static func shouldShowWorkspacePeerStrip(
        isExplicitCluster: Bool,
        peerCount: Int,
        hasConflictWarning: Bool = false,
        groupTitle: String? = nil
    ) -> Bool {
        _ = groupTitle
        return isExplicitCluster || peerCount > 1 || hasConflictWarning
    }
}

/// Pure scroll-follow suppression logic for manual disclosure toggles in the conversation stage.
public enum OrbitStageDisclosureScrollLogic {
    /// True while a manual expand/collapse settle window is active and content-size changes
    /// should not force-scroll the viewport back to the bottom anchor.
    public static func shouldSuppressBottomFollow(
        nowUptime: Double,
        suppressUntilUptime: Double
    ) -> Bool {
        suppressUntilUptime > 0 && nowUptime < suppressUntilUptime
    }

    /// True when a manual disclosure expansion pushed content past the near-bottom zone,
    /// meaning auto-follow should unpin so the reader stays anchored on the top of what they opened.
    public static func shouldReleaseBottomPin(
        isSuppressedForExpansion: Bool,
        isNearBottom: Bool
    ) -> Bool {
        isSuppressedForExpansion && !isNearBottom
    }

    /// True when `offsetY` rests flush at the bottom extent (`max(minY, rawMaxY)`), clamping short
    /// conversations (`contentHeight < boundsHeight`) so they are not treated as perpetually un-flushed,
    /// and rejecting unmaterialized blank viewports (`!hasVisibleMountedRow`).
    public static func isFlushAtBottom(
        contentHeight: Double,
        boundsHeight: Double,
        topInset: Double,
        bottomInset: Double,
        offsetY: Double,
        hasVisibleMountedRow: Bool,
        tolerance: Double = 2.0
    ) -> Bool {
        guard boundsHeight > 0, contentHeight > 1, hasVisibleMountedRow else { return false }
        let minY = -topInset
        let rawMaxY = contentHeight + bottomInset - boundsHeight
        let targetMaxY = max(minY, rawMaxY)
        return abs(offsetY - targetMaxY) <= max(0, tolerance)
    }

    /// True when a captured rewind request still matches the active `(hostId, agentId)` scope.
    public static func rewindScopeMatches(
        requestHostId: String?,
        requestAgentId: String?,
        activeHostId: String?,
        activeAgentId: String?
    ) -> Bool {
        guard let reqHost = requestHostId, !reqHost.isEmpty,
              let reqAgent = requestAgentId, !reqAgent.isEmpty else {
            return false
        }
        return reqHost == activeHostId && reqAgent == activeAgentId
    }

    /// Smooth cosine-wave opacity curve for `TimelineView`-driven status shimmer (`maxOpacity ↔ minOpacity`).
    /// Drives opacity directly without a SwiftUI `.repeatForever` animation transaction, preventing
    /// `LazyVStack` layout/position updates from being captured into an infinite bounce.
    public static func pulseOpacity(
        at timeInterval: Double,
        halfPeriod: Double,
        minOpacity: Double,
        maxOpacity: Double
    ) -> Double {
        guard halfPeriod > 0, timeInterval.isFinite else { return maxOpacity }
        let t = 0.5 - 0.5 * cos(timeInterval * Double.pi / halfPeriod)
        return maxOpacity - (maxOpacity - minOpacity) * t
    }

    /// Resolves authoritative user-scroll interaction without latching `interactionActive` on pre-iOS 18,
    /// where no SwiftUI `onScrollPhaseChange` callback exists to clear a previously OR'd flag.
    public static func resolveInteractionState(
        isIOS18OrNewer: Bool,
        uikitDragging: Bool,
        uikitTracking: Bool,
        uikitDecelerating: Bool,
        swiftUIPhaseInteracting: Bool
    ) -> Bool {
        let uikitInteracting = uikitDragging || uikitTracking || uikitDecelerating
        if isIOS18OrNewer {
            return uikitInteracting || swiftUIPhaseInteracting
        }
        return uikitInteracting
    }

    /// True only when a scheduled bottom-follow retry still owns the active generation and will not
    /// fight an in-flight animated seek, user interaction, or already-flush viewport.
    public static func isValidFollowRetry(
        scheduledGeneration: UInt64,
        currentGeneration: UInt64,
        isBottomSeekActive: Bool,
        isUserInteracting: Bool,
        hasVisibleTailContent: Bool,
        isFlushAtBottom: Bool
    ) -> Bool {
        guard scheduledGeneration == currentGeneration,
              !isBottomSeekActive,
              !isUserInteracting else {
            return false
        }
        return !hasVisibleTailContent || !isFlushAtBottom
    }

    /// Preserves `nearBottom = true` across programmatic streaming growth while any bottom seek or
    /// pending bottom-follow (including its retry task) is in flight, preventing Jump-to-Bottom flicker.
    public static func effectiveNearBottom(
        rawNearBottom: Bool,
        wasNearBottom: Bool,
        isBottomSeekActive: Bool,
        hasPendingBottomFollow: Bool,
        isInteracting: Bool,
        movedUp: Bool
    ) -> Bool {
        if !rawNearBottom
            && (isBottomSeekActive || (wasNearBottom && hasPendingBottomFollow))
            && !isInteracting
            && !movedUp {
            return true
        }
        return rawNearBottom
    }

    /// Deterministic card precedence shared by `activeAgent` and stage delta projection:
    /// strictly newer `stageSeq` wins; on equal `latestSeq`, `detailCard` wins so `HostChanged`
    /// transitions (`Running -> Idle / waiting`) reflect identically in rows and `StageActivityWave`.
    public static func shouldPreferStageCard(stageLatestSeq: UInt64, detailLatestSeq: UInt64) -> Bool {
        stageLatestSeq > detailLatestSeq
    }

    /// Resolves composer autocomplete panel max height while honoring explicit zero budgets
    /// (preventing an unavailable budget from falling back to an 88–116pt panel).
    public static func resolveAutocompleteMaxHeight(
        budgetLimit: Double?,
        isCompact: Bool,
        isMultilineOrLong: Bool,
        topPadding: Double
    ) -> Double {
        if let limit = budgetLimit {
            guard limit > 0 else { return 0 }
            let panelCap = max(0, limit - topPadding)
            if isCompact { return min(88, panelCap) }
            if isMultilineOrLong { return min(116, panelCap) }
            return min(176, panelCap)
        }
        let defaultCap: Double = isCompact ? 88 : 116
        let panelCap = max(0, defaultCap - topPadding)
        if isCompact { return min(88, panelCap) }
        if isMultilineOrLong { return min(116, panelCap) }
        return min(176, panelCap)
    }
}

/// Pure ownership & deferred bottom-seek state transitions for `StageScrollAnchorController`.
/// Prevents SwiftUI `.id(sessionKey)` view replacement races where an outgoing session's `.onDisappear`
/// runs after the incoming session's `.onAppear` and wipes shared scroll callbacks or detaches the
/// newly mounted `UIScrollView`, and ensures initial bottom-seeks queued before `StageScrollViewBridge`
/// attaches resume automatically the instant the session's `UIScrollView` mounts.
public enum OrbitStageScrollOwnershipLogic {
    /// Advances a monotonic owner token (`0` is reserved for unowned state).
    public static func nextOwnerToken(current: UInt64) -> UInt64 {
        let next = current &+ 1
        return next == 0 ? 1 : next
    }

    /// True only when the disappearing view instance still owns the shared scroll controller.
    public static func shouldReleaseOwnership(
        disappearingToken: UInt64,
        activeToken: UInt64
    ) -> Bool {
        disappearingToken != 0 && disappearingToken == activeToken
    }

    /// True when the currently attached `UIScrollView` belongs to a different session than the
    /// incoming owner and must be detached before starting the incoming session's bottom seek.
    public static func shouldDetachMismatchedScrollView(
        hasAttachedScrollView: Bool,
        attachedSessionId: String?,
        incomingSessionId: String
    ) -> Bool {
        hasAttachedScrollView && attachedSessionId != incomingSessionId
    }

    /// True when `startJumpToBottom` can drive an attached `UIScrollView` immediately rather than
    /// deferring into `pendingBottomSeek` until `StageScrollViewBridge` attaches the session's scroll view.
    public static func canDriveBottomSeekImmediately(
        hasAttachedScrollView: Bool,
        attachedSessionId: String?,
        activeOwnerSessionId: String?
    ) -> Bool {
        guard hasAttachedScrollView,
              let attached = attachedSessionId,
              let active = activeOwnerSessionId else {
            return false
        }
        return attached == active
    }

    /// True when attaching a `UIScrollView` for `attachingSessionId` should preserve and immediately
    /// launch a queued `pendingBottomSeek` for `activeOwnerSessionId`.
    public static func shouldResumePendingBottomSeekOnAttach(
        hasPendingBottomSeek: Bool,
        attachingSessionId: String,
        activeOwnerSessionId: String?
    ) -> Bool {
        guard hasPendingBottomSeek, let active = activeOwnerSessionId else {
            return false
        }
        return attachingSessionId == active
    }
}

public enum OrbitBoardLogic {
    /// Converts any legacy localized Shared Blackboard headings into standard English headings matching Desktop.
    public static func englishSectionTitle(_ rawTitle: String) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "目标", "任务目标":
            return "Goal"
        case "决策与契约", "约定与契约":
            return "Decisions & Contracts"
        case "任务列表", "任务分工", "待办":
            return "Tasks"
        case "发现与问题", "审查发现":
            return "Findings"
        case "笔记", "备注":
            return "Notes"
        default:
            return trimmed
        }
    }
}

// MARK: - Time, Duration & Hex Color Logic

// MARK: - Store Shared Value Types

public enum OrbitGitReviewScope: String, CaseIterable, Identifiable, Equatable, Sendable {
    case workingTree = "working_tree"
    case staged = "staged"
    case all = "all"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .workingTree: return "Unstaged"
        case .staged: return "Staged"
        case .all: return "All Changes"
        }
    }
}

public enum OrbitComposerUploadState: Equatable, Hashable, Sendable {
    case idle
    case uploading
    case uploaded
    case failed(String)
}

public struct OrbitPendingArchiveUndo: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let agentId: String
    public let title: String
    public let archivedAt: Date

    public init(hostId: String, agentId: String, title: String, archivedAt: Date = Date()) {
        self.id = "\(hostId)::\(agentId)::\(archivedAt.timeIntervalSince1970)"
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.archivedAt = archivedAt
    }
}

public struct OrbitSubagentInspectorTarget: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let parentHostId: String?
    public let parentAgentId: String
    public let childAgentId: String?
    public let providerSubagentId: String?
    public let title: String
    public let fallbackPrompt: String?

    public var resolvedParentHostId: String {
        if let parentHostId {
            let trimmed = parentHostId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return hostId
    }

    public init(
        hostId: String,
        parentHostId: String? = nil,
        parentAgentId: String,
        childAgentId: String? = nil,
        providerSubagentId: String? = nil,
        title: String,
        fallbackPrompt: String? = nil
    ) {
        let subKey = childAgentId ?? providerSubagentId ?? UUID().uuidString
        self.id = "\(hostId)::\(parentAgentId)::\(subKey)"
        self.hostId = hostId
        self.parentHostId = parentHostId
        self.parentAgentId = parentAgentId
        self.childAgentId = childAgentId
        self.providerSubagentId = providerSubagentId
        self.title = title
        self.fallbackPrompt = fallbackPrompt
    }
}

public enum OrbitSubagentDisplayLogic {
    /// Mirrors Desktop `SubagentTab`'s `projectedPromptOnly` guard:
    /// returns true when `providerSubagentTurns` only contains a single synthetic fallback prompt
    /// (`seq == 0`, `messageId == "sub_prompt_<providerSubagentId>"`) and no actual work or reply rows.
    public static func isProjectedProviderPromptOnly(
        turnCount: Int,
        hasContent: Bool,
        promptSeq: UInt64?,
        promptMessageId: String?,
        providerSubagentId: String
    ) -> Bool {
        guard turnCount == 1, !hasContent, let promptSeq, let promptMessageId else {
            return false
        }
        return promptSeq == 0 && promptMessageId == "sub_prompt_\(providerSubagentId)"
    }

    /// Matches `orbit-client-core` placeholder provider-name filter so passing an explicit
    /// `fallbackPrompt` never bypasses Rust Core's subtitle filtering.
    public static func sanitizedProviderFallbackPrompt(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        switch trimmed.lowercased() {
        case "antigravity", "codex", "claude", "claude code", "opencode", "gemini", "gemini cli", "pi":
            return nil
        default:
            return trimmed
        }
    }

    public static let delegatedDirectiveCollapseCharThreshold: Int = 240
    public static let delegatedDirectiveCollapseLineThreshold: Int = 4

    /// Canonical 4-client threshold: collapse delegated directives over 240 chars or 4 lines.
    public static func isDelegatedDirectiveLong(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count > delegatedDirectiveCollapseCharThreshold {
            return true
        }
        let normalized = trimmed.replacingOccurrences(of: "\r\n", with: "\n")
        let lineCount = normalized.split(separator: "\n", omittingEmptySubsequences: false).count
        return lineCount > delegatedDirectiveCollapseLineThreshold
    }

    /// Scheme B cross-client rule routing delegated prompts to the shared right-aligned elevated
    /// prompt bubble with a quiet outside top-right provenance label (`From {source}`, no rewind):
    /// - All prompts inside provider-native subagents are parent-delegated directives.
    /// - Legacy managed child opening prompts (`turnIndex == 0`, no attachment badges, non-empty `parentAgentId`)
    ///   also render with delegated parent provenance.
    /// - Subsequent (`turnIndex > 0` or badge-bearing) prompts in managed subagents remain plain human bubbles.
    public static func shouldRenderUserPromptAsDelegatedDirective(
        isProviderSubagent: Bool,
        turnIndex: Int,
        parentAgentId: String?,
        badgeCount: Int
    ) -> Bool {
        if isProviderSubagent {
            return true
        }
        let hasParent = !(parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return turnIndex == 0 && hasParent && badgeCount == 0
    }

    /// "Silent when normal" delivery status filter: hide routine `dispatched` / `settled` states
    /// and surface only non-normal `queued` ("Queued") or `dropped` ("Canceled") indicators.
    public static func visibleDeliveryStatus(
        _ status: OrbitAgentMessageDeliveryStatusKind?
    ) -> OrbitVisibleDeliveryStatus? {
        guard let status else { return nil }
        switch status {
        case .queued:
            return .queued
        case .dropped:
            return .dropped
        case .dispatched, .settled:
            return nil
        }
    }

    /// Returns the localization key for non-normal delivery status text, or `nil` when normal.
    public static func visibleDeliveryStatusLabel(
        _ status: OrbitAgentMessageDeliveryStatusKind?
    ) -> String? {
        visibleDeliveryStatus(status)?.localizationKey
    }

    /// True when a raw source title refers to the Personal Agent (including legacy `"Personal Router"`).
    public static func isPersonalAgentSourceTitle(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        switch trimmed.lowercased() {
        case "personal router", "personal agent", "router", "@router", "个人代理", "个人助手", "パーソナルエージェント":
            return true
        default:
            return false
        }
    }

    /// True when text starts with an internal Orbit XML/context wrapper tag that should never leak via precomputed blocks.
    public static func isInternalDirectiveWrapperPrefix(_ text: String) -> Bool {
        let lower = text.drop { $0.isWhitespace || $0.isNewline }.lowercased()
        return lower.hasPrefix("<orbit-")
            || lower.hasPrefix("<workspace_rules")
            || lower.hasPrefix("<workflow_instruction")
            || lower.hasPrefix("<attached_context")
    }

    /// Strips leading Orbit protocol noise blocks (`<orbit-fleet-state>`, `<orbit-fleet-delta>`,
    /// `<orbit-control>`) and unwraps enclosing `<orbit-system ...>...</orbit-system>` /
    /// `<USER_REQUEST>...</USER_REQUEST>` envelopes so delegated bubbles never leak raw XML scaffolding.
    public static func sanitizeDelegatedDirectiveText(_ raw: String) -> String {
        func stripLeadingProtocolBlocks(_ input: String) -> String {
            let tags = ["orbit-fleet-state", "orbit-fleet-delta", "orbit-control"]
            var rest = input.trimmingCharacters(in: .whitespacesAndNewlines)
            while !rest.isEmpty {
                let lower = rest.lowercased()
                var matched = false
                for tag in tags {
                    let prefix = "<\(tag)"
                    guard lower.hasPrefix(prefix) else { continue }
                    let afterIdx = rest.index(rest.startIndex, offsetBy: prefix.count)
                    if afterIdx < rest.endIndex {
                        let nextChar = rest[afterIdx]
                        if !nextChar.isWhitespace && nextChar != ">" && nextChar != "/" {
                            continue
                        }
                    }
                    let closeTag = "</\(tag)>"
                    if let closeRange = rest.range(of: closeTag, options: .caseInsensitive) {
                        rest = String(rest[closeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if let selfClose = rest.range(of: "/>"),
                              let openEnd = rest.range(of: ">"),
                              selfClose.upperBound == openEnd.upperBound {
                        rest = String(rest[selfClose.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        return ""
                    }
                    matched = true
                    break
                }
                if !matched { break }
            }
            return rest
        }

        var working = stripLeadingProtocolBlocks(raw)
        guard !working.isEmpty else { return "" }

        let lowerWorking = working.lowercased()
        let hasOrbitSystemTag: Bool = {
            let prefix = "<orbit-system"
            guard lowerWorking.hasPrefix(prefix) else { return false }
            let afterIdx = working.index(working.startIndex, offsetBy: prefix.count)
            guard afterIdx < working.endIndex else { return false }
            let nextChar = working[afterIdx]
            return nextChar.isWhitespace || nextChar == ">"
        }()
        if hasOrbitSystemTag,
           let openEnd = working.range(of: ">") {
            let afterOpen = working[openEnd.upperBound...]
            if let closeRange = afterOpen.range(of: "</orbit-system>", options: [.caseInsensitive, .backwards]) {
                let trailing = afterOpen[closeRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if trailing.isEmpty {
                    working = String(afterOpen[..<closeRange.lowerBound])
                }
            } else {
                working = String(afterOpen)
            }
            working = working
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&apos;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
            working = stripLeadingProtocolBlocks(working)
        }

        if working.lowercased().hasPrefix("<user_request>"),
           let closeRange = working.range(of: "</user_request>", options: [.caseInsensitive, .backwards]),
           working[closeRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let openEnd = working.index(working.startIndex, offsetBy: "<user_request>".count)
            if openEnd <= closeRange.lowerBound {
                working = String(working[openEnd..<closeRange.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return working.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum OrbitAgentMessageDeliveryStatusKind: String, Equatable, Hashable, Sendable {
    case queued
    case dispatched
    case settled
    case dropped
}

public enum OrbitVisibleDeliveryStatus: String, Equatable, Hashable, Sendable {
    case queued
    case dropped

    /// Canonical localization key matching `Localizable.xcstrings`.
    public var localizationKey: String {
        switch self {
        case .queued: return "Queued"
        case .dropped: return "Canceled"
        }
    }

    public var isFailure: Bool {
        self == .dropped
    }
}

public enum OrbitStepDisplayMode: String, CaseIterable, Identifiable, Equatable, Hashable, Codable, Sendable {
    case alwaysCollapsed = "always_collapsed"
    case expandActive = "expand_active"
    case alwaysExpanded = "always_expanded"

    public static let defaultMode: OrbitStepDisplayMode = .expandActive

    public var id: String { rawValue }

    /// Whether settled outer step groups collapse by default (`false` only for `.alwaysExpanded`).
    public var coalescesExploration: Bool {
        self != .alwaysExpanded
    }

    public static func fromLegacyCoalesceExploration(_ coalesceExploration: Bool) -> OrbitStepDisplayMode {
        coalesceExploration ? .expandActive : .alwaysExpanded
    }

    /// Resolves persisted `stepDisplayMode`, falling back to legacy `coalesceExploration`
    /// when `stepDisplayMode` is unset or unrecognized (`false -> .alwaysExpanded`,
    /// `true -> .expandActive`, both unset -> `.expandActive`).
    public static func fromStorage(
        rawMode: String?,
        legacyCoalesceExploration: Bool? = nil
    ) -> OrbitStepDisplayMode {
        if let raw = rawMode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let parsed = OrbitStepDisplayMode(rawValue: raw) {
            return parsed
        }
        if let legacy = legacyCoalesceExploration {
            return fromLegacyCoalesceExploration(legacy)
        }
        return .defaultMode
    }

    /// Produces initial UI-preferences seed values without overwriting synced remote
    /// preferences with local defaults.
    public static func initialSeedPreference(
        rawMode: String?,
        legacyCoalesceExploration: Bool?
    ) -> (stepDisplayMode: OrbitStepDisplayMode?, legacyCoalesceExploration: Bool?) {
        if let raw = rawMode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let parsed = OrbitStepDisplayMode(rawValue: raw) {
            return (parsed, nil)
        }
        if let legacy = legacyCoalesceExploration {
            return (nil, legacy)
        }
        return (nil, nil)
    }
}

public struct OrbitStepAutoCollapseHoldState: Equatable, Hashable, Sendable {
    public let scopeKey: String
    public let mode: OrbitStepDisplayMode
    public let wasCandidate: Bool
    public let holding: Bool

    public init(
        scopeKey: String,
        mode: OrbitStepDisplayMode,
        wasCandidate: Bool,
        holding: Bool
    ) {
        self.scopeKey = scopeKey
        self.mode = mode
        self.wasCandidate = wasCandidate
        self.holding = holding
    }
}

public enum OrbitStepGroupExpansionLogic {
    public static let autoCollapseDelayMs: Int = 300
    public static let autoCollapseDelayNanoseconds: UInt64 = 300_000_000

    /// Only the latest actively running trailing outer step group in the latest turn
    /// qualifies for automatic expansion under `.expandActive`.
    public static func isAutoExpandCandidate(
        stepDisplayMode: OrbitStepDisplayMode,
        isLiveActive: Bool,
        hasFollowingContent: Bool,
        isLastVisibleSegment: Bool,
        isLastTurn: Bool,
        itemCount: Int
    ) -> Bool {
        stepDisplayMode == .expandActive
            && isLiveActive
            && !hasFollowingContent
            && isLastVisibleSegment
            && isLastTurn
            && itemCount > 0
    }

    /// Resolves outer step-group disclosure state (never inner earlier-step folding or item details).
    /// Explicit user toggles (`userExpanded != nil`) always take precedence over automatic mode
    /// and trailing failure keep-open.
    public static func resolveTargetExpanded(
        stepDisplayMode: OrbitStepDisplayMode,
        userExpanded: Bool?,
        keepOpenForTrailingFailure: Bool,
        isAutoExpandCandidate: Bool,
        holdingAutoCollapse: Bool,
        forceExpanded: Bool = false
    ) -> Bool {
        if forceExpanded {
            return true
        }
        if let userExpanded {
            return userExpanded
        }
        if stepDisplayMode == .alwaysExpanded {
            return true
        }
        if keepOpenForTrailingFailure {
            return true
        }
        if stepDisplayMode == .expandActive {
            return isAutoExpandCandidate || holdingAutoCollapse
        }
        return false
    }

    /// Advances the outer step-group 300ms auto-collapse hold state machine.
    /// - Enters `holding = true` only when `isAutoExpandCandidate` transitions `true -> false`
    ///   for the same `scopeKey` while remaining in `.expandActive`, with no manual user override
    ///   and `!keepOpenForTrailingFailure`.
    /// - Historical/settled groups start with `holding = false` (`0ms` collapse).
    /// - Returning to `isAutoExpandCandidate == true`, changing `scopeKey`, switching
    ///   `stepDisplayMode`, setting a manual `userExpanded`, or entering `keepOpenForTrailingFailure`
    ///   clears `holding` immediately (`0ms`).
    public static func advanceHoldState(
        _ prev: OrbitStepAutoCollapseHoldState,
        scopeKey: String,
        mode: OrbitStepDisplayMode,
        isAutoExpandCandidate: Bool,
        userExpanded: Bool?,
        keepOpenForTrailingFailure: Bool
    ) -> OrbitStepAutoCollapseHoldState {
        let canHold = mode == .expandActive
            && !isAutoExpandCandidate
            && userExpanded == nil
            && !keepOpenForTrailingFailure
        if prev.scopeKey == scopeKey,
           prev.mode == mode,
           prev.wasCandidate == isAutoExpandCandidate {
            if prev.holding && !canHold {
                return OrbitStepAutoCollapseHoldState(
                    scopeKey: scopeKey,
                    mode: mode,
                    wasCandidate: isAutoExpandCandidate,
                    holding: false
                )
            }
            return prev
        }
        let enteredCooldown = prev.scopeKey == scopeKey
            && prev.mode == .expandActive
            && mode == .expandActive
            && prev.wasCandidate
            && !isAutoExpandCandidate
            && userExpanded == nil
            && !keepOpenForTrailingFailure
        return OrbitStepAutoCollapseHoldState(
            scopeKey: scopeKey,
            mode: mode,
            wasCandidate: isAutoExpandCandidate,
            holding: enteredCooldown
        )
    }
}

public struct OrbitCloudSyncUiPreferences: Codable, Equatable, Sendable {
    public var sidebarProjectSort: String?
    public var sidebarThreadFilter: String?
    public var drawerFilter: String?
    public var stepDisplayMode: String?
    public var coalesceExploration: Bool?
    public var defaultPermissionMode: String?
    public var appearanceMode: String?

    public init(
        sidebarProjectSort: String? = nil,
        sidebarThreadFilter: String? = nil,
        drawerFilter: String? = nil,
        stepDisplayMode: String? = nil,
        coalesceExploration: Bool? = nil,
        defaultPermissionMode: String? = nil,
        appearanceMode: String? = nil
    ) {
        self.sidebarProjectSort = sidebarProjectSort
        self.sidebarThreadFilter = sidebarThreadFilter
        self.drawerFilter = drawerFilter
        self.stepDisplayMode = stepDisplayMode
        self.coalesceExploration = coalesceExploration
        self.defaultPermissionMode = defaultPermissionMode
        self.appearanceMode = appearanceMode
    }
}

public enum OrbitTimeLogic {
    public static func formatDurationCompact(_ milliseconds: UInt64) -> String {
        if milliseconds == 0 {
            return "0s"
        }
        if milliseconds < 1_000 {
            return "\(milliseconds)ms"
        }
        let totalSeconds = milliseconds / 1_000
        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return seconds > 0 ? "\(minutes)m \(seconds)s" : "\(minutes)m"
    }

    public static func parseHexColor(_ hex: String) -> (red: Double, green: Double, blue: Double, alpha: Double)? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard let intVal = UInt64(cleaned, radix: 16) else { return nil }
        switch cleaned.count {
        case 3:
            let r = Double((intVal >> 8) & 0xF) / 15.0
            let g = Double((intVal >> 4) & 0xF) / 15.0
            let b = Double(intVal & 0xF) / 15.0
            return (r, g, b, 1.0)
        case 6:
            let r = Double((intVal >> 16) & 0xFF) / 255.0
            let g = Double((intVal >> 8) & 0xFF) / 255.0
            let b = Double(intVal & 0xFF) / 255.0
            return (r, g, b, 1.0)
        case 8:
            let a = Double((intVal >> 24) & 0xFF) / 255.0
            let r = Double((intVal >> 16) & 0xFF) / 255.0
            let g = Double((intVal >> 8) & 0xFF) / 255.0
            let b = Double(intVal & 0xFF) / 255.0
            return (r, g, b, a)
        default:
            return nil
        }
    }
}

// MARK: - Local Database Backup Exclusion & Data Protection

public enum OrbitStorageError: LocalizedError {
    case applicationSupportUnavailable

    public var errorDescription: String? {
        switch self {
        case .applicationSupportUnavailable:
            return "Application Support directory is unavailable."
        }
    }
}

public enum OrbitStorageProtection {
    /// Creates a dedicated directory under `baseDirectory` (e.g. `Application Support/Orbit`),
    /// excludes it from iCloud/iTunes backup, and sets hardware-backed file protection on iOS.
    /// SQLite database and `-wal`/`-shm` sidecars created inside inherit these protections automatically.
    public static func prepareProtectedDatabaseURL(
        in baseDirectory: URL,
        subdirectory: String = "Orbit",
        fileName: String = "orbit_ios_v3.sqlite"
    ) throws -> URL {
        let fm = FileManager.default
        var storageDir = baseDirectory.appendingPathComponent(subdirectory, isDirectory: true)
        try fm.createDirectory(at: storageDir, withIntermediateDirectories: true)
        #if os(iOS)
        try fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: storageDir.path
        )
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try storageDir.setResourceValues(values)
        let targetURL = storageDir.appendingPathComponent(fileName, isDirectory: false)
        #if os(iOS)
        for path in [targetURL.path, "\(targetURL.path)-wal", "\(targetURL.path)-shm"] where fm.fileExists(atPath: path) {
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
        }
        #endif
        return targetURL
    }
}

// MARK: - Plan Approval Extraction & Safety Logic (Desktop Parity)

public struct OrbitParsedPlanApproval: Equatable, Sendable {
    public let requestId: String
    public let title: String
    public let planMarkdown: String
    public let planFilePath: String?
    public let allowedPrompts: [String]

    public init(
        requestId: String,
        title: String,
        planMarkdown: String,
        planFilePath: String?,
        allowedPrompts: [String]
    ) {
        self.requestId = requestId
        self.title = title
        self.planMarkdown = planMarkdown
        self.planFilePath = planFilePath
        self.allowedPrompts = allowedPrompts
    }
}

public enum OrbitPlanApprovalLogic {
    private static let planApprovalToolLeaves: Set<String> = [
        "exitplanmode",
        "approveplan",
        "planapproval",
        "submitplan",
        "proposeplan",
        "reviewplan",
        "requestplanapproval"
    ]

    public static func normalizeToolLeaf(_ rawToolName: String) -> String {
        let leaf = rawToolName
            .split(whereSeparator: { $0 == ":" || $0 == "." || $0 == "/" })
            .last
            .map(String.init) ?? rawToolName
        return leaf
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Mirrors Rust `orbit_protocol::is_plan_approval_tool_name`.
    public static func isPlanApprovalToolName(_ toolName: String?) -> Bool {
        guard let toolName, !toolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return planApprovalToolLeaves.contains(normalizeToolLeaf(toolName))
    }

    public static func isPlanApprovalPermission(
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String?
    ) -> Bool {
        if isPlanApprovalToolName(toolName) {
            return true
        }
        let combinedTitle = "\(title) \(commandOrPath)".lowercased()
        if combinedTitle.contains("exitplanmode")
            || combinedTitle.contains("plan approval")
            || combinedTitle.contains("approve plan")
            || combinedTitle.contains("review plan") {
            return true
        }
        if let json = argumentsJson, extractPlanMarkdown(fromArgumentsJson: json) != nil {
            if combinedTitle.contains("plan") {
                return true
            }
        }
        return false
    }

    public static func extractPlanMarkdown(fromArgumentsJson rawJson: String?) -> String? {
        guard let rawJson,
              let data = rawJson.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let keys = ["plan", "plan_markdown", "planMarkdown", "markdown", "proposal", "content"]
        for key in keys {
            if let str = dict[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return extractCodexProposedPlan(from: trimmed) ?? trimmed
                }
            }
        }
        return nil
    }

    public static func extractCodexProposedPlan(from text: String) -> String? {
        guard let openRange = text.range(of: "<proposed_plan", options: .caseInsensitive),
              let openEnd = text[openRange.upperBound..<text.endIndex].firstIndex(of: ">") else {
            return nil
        }
        let bodyStart = text.index(after: openEnd)
        guard bodyStart <= text.endIndex,
              let closeTagStart = text.range(
                  of: "</proposed_plan>",
                  options: .caseInsensitive,
                  range: bodyStart..<text.endIndex
              ) else {
            return nil
        }
        let body = String(text[bodyStart..<closeTagStart.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    public static func extractPlanTitle(fromMarkdown markdown: String) -> String? {
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false).prefix(24) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("#") {
                var slice = trimmed.drop(while: { $0 == "#" })
                while let first = slice.first, first.isWhitespace {
                    slice = slice.dropFirst()
                }
                while let last = slice.last, last.isWhitespace {
                    slice = slice.dropLast()
                }
                while let last = slice.last, last == "#" {
                    slice = slice.dropLast()
                }
                while let last = slice.last, last.isWhitespace {
                    slice = slice.dropLast()
                }
                let heading = String(slice)
                if !heading.isEmpty {
                    return heading.count > 96 ? String(heading.prefix(95)) + "…" : heading
                }
            }
        }
        return nil
    }

    public static func parsePlanApproval(
        requestId: String,
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String?
    ) -> OrbitParsedPlanApproval? {
        guard isPlanApprovalPermission(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        ) else {
            return nil
        }
        var planFilePath: String? = nil
        var allowedPrompts: [String] = []
        if let rawJson = argumentsJson,
           let data = rawJson.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["plan_file_path", "planFilePath", "file_path", "path"] {
                if let path = dict[key] as? String, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    planFilePath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
            if let arr = (dict["allowedPrompts"] ?? dict["allowed_prompts"]) as? [Any] {
                for entry in arr {
                    if let s = entry as? String {
                        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { allowedPrompts.append(t) }
                    } else if let obj = entry as? [String: Any] {
                        let tool = (obj["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let prompt = (obj["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !tool.isEmpty && !prompt.isEmpty {
                            allowedPrompts.append("\(tool): \(prompt)")
                        } else if !prompt.isEmpty {
                            allowedPrompts.append(prompt)
                        } else if !tool.isEmpty {
                            allowedPrompts.append(tool)
                        }
                    }
                }
            }
        }

        let extractedMarkdown = extractPlanMarkdown(fromArgumentsJson: argumentsJson)
            ?? extractCodexProposedPlan(from: commandOrPath)
            ?? (commandOrPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? title : commandOrPath)
        let resolvedTitle = extractPlanTitle(fromMarkdown: extractedMarkdown)
            ?? (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Implementation Plan" : title)
        return OrbitParsedPlanApproval(
            requestId: requestId,
            title: resolvedTitle,
            planMarkdown: extractedMarkdown,
            planFilePath: planFilePath,
            allowedPrompts: allowedPrompts
        )
    }
}

// MARK: - Batch Approval Safety Filter (Desktop `selectSafeBatchPermissions` Parity)

public enum OrbitPermissionRiskLevel: String, Equatable, Sendable {
    case low
    case medium
    case high
    case critical
}

public struct OrbitBatchApprovalCandidate: Equatable, Sendable {
    public let hostId: String
    public let agentId: String
    public let requestId: String
    public let title: String
    public let commandOrPath: String
    public let toolName: String?
    public let argumentsJson: String?
    public let allowedDecisions: [String]
    public let isQuestion: Bool

    public init(
        hostId: String,
        agentId: String,
        requestId: String,
        title: String,
        commandOrPath: String,
        toolName: String? = nil,
        argumentsJson: String? = nil,
        allowedDecisions: [String],
        isQuestion: Bool = false
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.requestId = requestId
        self.title = title
        self.commandOrPath = commandOrPath
        self.toolName = toolName
        self.argumentsJson = argumentsJson
        self.allowedDecisions = allowedDecisions
        self.isQuestion = isQuestion
    }
}

public enum OrbitBatchApprovalLogic {
    private static let highRiskSubstrings: [String] = [
        "rm -rf", "rm -fr", "sudo ", "su ", "mkfs", "dd if=", "chmod 777", "chmod -r 777",
        "git push --force", "git push -f", "git reset --hard", "git clean -fd",
        "drop table", "drop database", "truncate table", "delete from",
        "curl | sh", "curl | bash", "wget | sh", "kubectl delete", "terraform destroy",
        "docker system prune", "shutdown", "reboot", "launchctl unload", "> /dev/"
    ]

    public static func permitsSingleAllowDecision(_ allowedDecisions: [String]) -> Bool {
        guard !allowedDecisions.isEmpty else { return false }
        return allowedDecisions.contains { raw in
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return norm == "allow" || norm == "allow_once" || norm == "accept"
        }
    }

    public static func assessRisk(title: String, commandOrPath: String, toolName: String?) -> OrbitPermissionRiskLevel {
        if OrbitPlanApprovalLogic.isPlanApprovalPermission(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: nil
        ) {
            return .high
        }
        let combined = "\(title) \(commandOrPath) \(toolName ?? "")".lowercased()
        for danger in highRiskSubstrings {
            if combined.contains(danger) {
                return .critical
            }
        }
        if combined.contains("git push")
            || combined.contains("npm publish")
            || combined.contains("cargo publish")
            || combined.contains("ssh ")
            || combined.contains("scp ")
            || combined.contains("rm ") {
            return .high
        }
        if combined.contains("write") || combined.contains("edit") || combined.contains("bash") || combined.contains("shell") {
            return .medium
        }
        return .low
    }

    /// Returns strictly non-plan, non-question, non-High/Critical permissions that explicitly allow single-shot approval.
    public static func selectSafeBatchPermissions(_ queue: [OrbitBatchApprovalCandidate]) -> [OrbitBatchApprovalCandidate] {
        queue.filter { item in
            guard !item.isQuestion else { return false }
            guard !OrbitPlanApprovalLogic.isPlanApprovalPermission(
                title: item.title,
                commandOrPath: item.commandOrPath,
                toolName: item.toolName,
                argumentsJson: item.argumentsJson
            ) else {
                return false
            }
            let risk = assessRisk(title: item.title, commandOrPath: item.commandOrPath, toolName: item.toolName)
            guard risk == .low || risk == .medium else { return false }
            return permitsSingleAllowDecision(item.allowedDecisions)
        }
    }
}

// MARK: - Raw VT100 / PTY Key Encoder Logic

public enum OrbitPtySpecialKey: Equatable, Sendable {
    case escape
    case tab
    case backTab
    case enter
    case backspace
    case deleteForward
    case arrowUp
    case arrowDown
    case arrowLeft
    case arrowRight
    case home
    case end
    case pageUp
    case pageDown
}

public enum OrbitPtyInputLogic {
    /// Encodes a special terminal key into standard VT100 / xterm UTF-8 byte sequence.
    public static func encodeSpecialKey(_ key: OrbitPtySpecialKey) -> Data {
        switch key {
        case .escape:        return Data([0x1B])
        case .tab:           return Data([0x09])
        case .backTab:       return Data("\u{001B}[Z".utf8)
        case .enter:         return Data([0x0D])
        case .backspace:     return Data([0x7F])
        case .deleteForward: return Data("\u{001B}[3~".utf8)
        case .arrowUp:       return Data("\u{001B}[A".utf8)
        case .arrowDown:     return Data("\u{001B}[B".utf8)
        case .arrowRight:    return Data("\u{001B}[C".utf8)
        case .arrowLeft:     return Data("\u{001B}[D".utf8)
        case .home:          return Data("\u{001B}[H".utf8)
        case .end:           return Data("\u{001B}[F".utf8)
        case .pageUp:        return Data("\u{001B}[5~".utf8)
        case .pageDown:      return Data("\u{001B}[6~".utf8)
        }
    }

    /// Encodes printable text or a modified keystroke (Ctrl / Alt) directly into raw PTY bytes.
    public static func encodeText(_ text: String, ctrl: Bool = false, alt: Bool = false) -> Data {
        guard !text.isEmpty else { return Data() }
        if ctrl, let first = text.first {
            if let ctrlByte = controlByte(for: first) {
                var out = Data()
                if alt { out.append(0x1B) }
                out.append(ctrlByte)
                return out
            }
        }
        // Normalize soft-keyboard newline to carriage return for raw PTY lines.
        let normalized = text == "\n" ? "\r" : text
        if alt {
            var out = Data([0x1B])
            out.append(contentsOf: normalized.utf8)
            return out
        }
        return Data(normalized.utf8)
    }

    /// Converts ASCII characters (`a`-`z`, `A`-`Z`, `@`, `[`, `\`, `]`, `^`, `_`, `?`) into their Ctrl byte.
    public static func controlByte(for character: Character) -> UInt8? {
        guard let ascii = character.asciiValue else { return nil }
        switch ascii {
        case 0x40...0x5F: // '@' .. '_'
            return ascii & 0x1F
        case 0x61...0x7A: // 'a' .. 'z'
            return (ascii - 0x20) & 0x1F
        case 0x3F: // '?'
            return 0x7F
        case 0x20: // Ctrl+Space -> NUL
            return 0x00
        default:
            return nil
        }
    }
}

// MARK: - APNs Notification & Deep Link Routing Logic

public enum OrbitDeepLinkAction: Equatable, Sendable {
    case openSession(hostId: String, agentId: String?)
    case pairHost(uri: String)
    case syncLogin(uri: String)
}

public enum OrbitPushDeepLinkLogic {
    /// Parses `orbit://open?host=<id>&agent=<id>`, `orbit://pair/...`, or `orbit://sync-login?...`.
    public static func parseDeepLink(_ rawUrl: String) -> OrbitDeepLinkAction? {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("orbit://pair/") {
            return .pairHost(uri: trimmed)
        }
        if lower.hasPrefix("orbit://sync-login") {
            return .syncLogin(uri: trimmed)
        }
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "orbit",
              comps.host?.lowercased() == "open" else {
            return nil
        }
        let items = comps.queryItems ?? []
        let hostId = items.first(where: { $0.name == "host" || $0.name == "host_id" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let agentId = items.first(where: { $0.name == "agent" || $0.name == "agent_id" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hostId, !hostId.isEmpty else { return nil }
        return .openSession(hostId: hostId, agentId: (agentId?.isEmpty == false) ? agentId : nil)
    }

    /// Parses an APNs `userInfo` dictionary (`deep_link`, `host_id`, `agent_id`, `event_kind`).
    public static func parseNotificationUserInfo(_ userInfo: [AnyHashable: Any]) -> OrbitDeepLinkAction? {
        if let deepLink = userInfo["deep_link"] as? String,
           let parsed = parseDeepLink(deepLink) {
            return parsed
        }
        if let hostId = (userInfo["host_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hostId.isEmpty {
            let agentId = (userInfo["agent_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .openSession(hostId: hostId, agentId: (agentId?.isEmpty == false) ? agentId : nil)
        }
        return nil
    }
}

// MARK: - Codex-Style Voice Dictation Intent Logic

public enum OrbitVoiceTranscriptAction: Equatable, Sendable {
    case appendText(String)
    case clearDraft
    case focusOverview
}

public enum OrbitVoiceCommandLogic {
    /// Merges newly dictated text into an existing draft without duplicating leading whitespace or trailing periods.
    public static func mergeDictatedText(existingDraft: String, spokenSegment: String) -> String {
        let spoken = spokenSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return existingDraft }
        let base = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            return spoken
        }
        let separator = existingDraft.hasSuffix("\n") || existingDraft.hasSuffix(" ") ? "" : " "
        return existingDraft + separator + spoken
    }

    /// Classifies safe non-destructive voice transcript intents.
    /// Never auto-approves high-risk actions or auto-sends without explicit user action.
    public static func classifyTranscript(_ raw: String) -> OrbitVoiceTranscriptAction {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "clear draft" || lower == "清空草稿" || lower == "下書きをクリア" {
            return .clearDraft
        }
        return .appendText(trimmed)
    }
}

// MARK: - Humanized Error Formatting

public enum OrbitErrorFormattingLogic {
    public static func humanize(_ error: Error) -> String {
        let reflected = String(reflecting: error)
        if let extracted = extractCoreDetail(from: reflected) {
            return humanize(extracted)
        }
        let localized = error.localizedDescription
        if let extracted = extractCoreDetail(from: localized) {
            return humanize(extracted)
        }
        return humanize(localized)
    }

    public static func humanize(_ raw: String) -> String {
        let stripped = extractCoreDetail(from: raw) ?? raw
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "An unexpected error occurred."
        }
        let lower = trimmed.lowercased()
        if lower.contains("invalid pairing") || lower.contains("base64 decode") || lower.contains("qr") && lower.contains("uri") {
            return "Invalid pairing URI. Check the link and try again."
        }
        if lower.contains("connection refused") || lower.contains("unreachable") {
            return "Host unreachable. Check that the Orbit daemon is running and reachable."
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return "Request timed out. Please check your connection and try again."
        }
        if lower.contains("always allow") || lower.contains("compound") || lower.contains("destructive") {
            return trimmed
        }
        let prefixes = [
            "core error: ",
            "crypto error: ",
            "handshake failed: ",
            "handshake error: ",
            "rpc error: "
        ]
        var result = trimmed
        for prefix in prefixes where result.lowercased().hasPrefix(prefix) {
            result = String(result.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        if let first = result.first, first.isLowercase {
            result = first.uppercased() + result.dropFirst()
        }
        return result
    }

    private static func extractCoreDetail(from text: String) -> String? {
        guard let marker = text.range(of: "FfiOrbitError.Core(detail: ") else {
            return nil
        }
        let after = text[marker.upperBound...]
        if after.hasPrefix("\""), let endQuote = after.dropFirst().lastIndex(of: "\"") {
            let inner = String(after[after.index(after: after.startIndex)..<endQuote])
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n", with: "\n")
        }
        if let close = after.lastIndex(of: ")") {
            return String(after[..<close])
        }
        return String(after)
    }
}

// MARK: - Permission Safety & Endpoint / Highlight / Cron Logic

public enum OrbitPermissionSafetyLogic {
    private static let compoundOperators = ["&&", "||", ";", "|", "`", "$(", "\n"]
    private static let dangerousTokens = [
        "rm ", "sudo ", "mkfs", "dd ", "chmod ", "chown ",
        "git reset --hard", "git push --force", "git push -f",
        "shutdown", "reboot", ":(){", ">/dev/"
    ]

    /// Matches Desktop `StickyDecisionDock` safety rules: never allow "Always Allow" for
    /// compound/piped shell commands, destructive binaries, or explicit plan approvals.
    public static func shouldAllowAlwaysPermission(
        title: String,
        commandOrPath: String,
        toolName: String?,
        argumentsJson: String?,
        allowedDecisions: [String]
    ) -> Bool {
        guard allowedDecisions.contains("allow_always") else { return false }
        if OrbitPlanApprovalLogic.isPlanApprovalPermission(
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName,
            argumentsJson: argumentsJson
        ) {
            return false
        }
        let combined = [commandOrPath, title, argumentsJson ?? ""]
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = " " + combined.lowercased()
        for op in compoundOperators where combined.contains(op) {
            return false
        }
        for tok in dangerousTokens where lower.contains(" " + tok) || lower.contains("/" + tok) {
            return false
        }
        return true
    }
}

public enum OrbitCronLogic {
    private static let standardMacros: Set<String> = [
        "@yearly", "@annually", "@monthly", "@weekly", "@daily", "@midnight", "@hourly"
    ]

    /// Validates standard 5-field cron expressions (`min hour dom month dow`) or macros.
    /// Returns a human-readable validation error when invalid, or `nil` when valid.
    public static func validate(_ rawExpr: String) -> String? {
        let trimmed = rawExpr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Cron expression is required."
        }
        let lower = trimmed.lowercased()
        if standardMacros.contains(lower) {
            return nil
        }
        // Accept Orbit schedule preset shorthands: "<N>[smhd]" / "daily HH:MM" / "weekdays HH:MM"
        if isIntervalShorthand(lower) || isDailyClockShorthand(lower) {
            return nil
        }
        let fields = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5 else {
            return "Use 5 cron fields (e.g. */30 * * * *) or shorthand (e.g. 15m, daily 09:00)."
        }
        let ranges: [(ClosedRange<Int>, String)] = [
            (0...59, "minute (0–59)"),
            (0...23, "hour (0–23)"),
            (1...31, "day of month (1–31)"),
            (1...12, "month (1–12)"),
            (0...7, "day of week (0–7)")
        ]
        for (idx, field) in fields.enumerated() {
            if !isValidCronField(field, bounds: ranges[idx].0) {
                return "Invalid \(ranges[idx].1) value: \(field)."
            }
        }
        return nil
    }

    private static func isIntervalShorthand(_ lower: String) -> Bool {
        guard lower.count >= 2, let unit = lower.last, "smhd".contains(unit) else {
            return false
        }
        guard let amount = Int(lower.dropLast()), amount >= 1 else {
            return false
        }
        return true
    }

    private static func isDailyClockShorthand(_ lower: String) -> Bool {
        let parts = lower.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 2, parts[0] == "daily" || parts[0] == "weekdays" else {
            return false
        }
        let hm = parts[1].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard hm.count == 2,
              let hour = Int(hm[0]), (0...23).contains(hour),
              let minute = Int(hm[1]), (0...59).contains(minute) else {
            return false
        }
        return true
    }

    private static func isValidCronField(_ field: String, bounds: ClosedRange<Int>) -> Bool {
        guard !field.isEmpty else { return false }
        let parts = field.split(separator: ",", omittingEmptySubsequences: false)
        for partSub in parts {
            let part = String(partSub)
            guard !part.isEmpty else { return false }
            let stepSplit = part.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard stepSplit.count <= 2 else { return false }
            if stepSplit.count == 2 {
                guard let step = Int(stepSplit[1]), step >= 1 else { return false }
            }
            let base = stepSplit[0]
            if base == "*" { continue }
            let rangeSplit = base.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if rangeSplit.count == 1 {
                guard let val = Int(rangeSplit[0]), bounds.contains(val) else { return false }
            } else if rangeSplit.count == 2 {
                guard let lo = Int(rangeSplit[0]), let hi = Int(rangeSplit[1]),
                      bounds.contains(lo), bounds.contains(hi), lo <= hi else {
                    return false
                }
            } else {
                return false
            }
        }
        return true
    }
}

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
        var next = history
        if next.isEmpty {
            next = visibleLines
        } else {
            let maxOverlap = min(next.count, visibleLines.count)
            var matchedOverlap = 0
            if maxOverlap > 0 {
                for overlap in stride(from: maxOverlap, through: 1, by: -1) {
                    if next.suffix(overlap).elementsEqual(visibleLines.prefix(overlap)) {
                        matchedOverlap = overlap
                        break
                    }
                }
            }
            if matchedOverlap > 0 {
                next.append(contentsOf: visibleLines.dropFirst(matchedOverlap))
            } else if next.count > windowRows {
                let prefixCount = next.count - windowRows
                let prefix = Array(next.prefix(prefixCount))
                let prevScreen = Array(next.suffix(windowRows))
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
        "content", "android.resource", "android-app"
    ]

    private static let internalOrEditorSchemes: Set<String> = [
        "orbit-link", "orbit-math", "vscode", "vscode-insiders", "cursor", "zed"
    ]

    private static let opaqueSafeNonWebSchemes: Set<String> = [
        "mailto", "tel", "sms", "smsto", "facetime", "facetime-audio", "geo"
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

    /// Returns true for safe non-web external schemes (`mailto:`, `tel:`, `sms:`, custom `app://...`)
    /// while excluding dangerous schemes, Orbit/editor file schemes, and `file:line` suffixes like `README:12`.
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
            return afterColon.count > 2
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
            || normalizedHost == "0:0:0:0:0:0:0:1" {
            return true
        }

        if !normalizedHost.contains(".") && !normalizedHost.contains(":") {
            // Single-label intranet hostname (e.g. `devbox`, `gitlab`, `jira`)
            return !normalizedHost.isEmpty
        }

        if let octets = parseIpv4Octets(normalizedHost) {
            let b0 = octets[0]
            let b1 = octets[1]
            return b0 == 127
                || b0 == 10
                || b0 == 0
                || (b0 == 172 && (16...31).contains(b1))
                || (b0 == 192 && b1 == 168)
                || (b0 == 169 && b1 == 254)
                || (b0 == 100 && (64...127).contains(b1))
        }

        if normalizedHost.contains(":") {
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
        var bytes = raw.utf8.makeIterator()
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
              let day = digits(2), let separator = bytes.next(), separator == 84 || separator == 116,
              let hour = digits(2), hour < 24, bytes.next() == 58,
              let minute = digits(2), minute < 60, bytes.next() == 58,
              let second = digits(2), second < 60 else { return nil }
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
        return TimeInterval(days * 86_400 + hour * 3600 + minute * 60 + second - offset) + fraction
    }
}

public struct OrbitDockBudgetAllocation: Equatable, Sendable {
    public let decisionBudget: CGFloat
    public let planShelfBudget: CGFloat
    public let autocompleteBudget: CGFloat

    public init(decisionBudget: CGFloat, planShelfBudget: CGFloat, autocompleteBudget: CGFloat) {
        self.decisionBudget = decisionBudget
        self.planShelfBudget = planShelfBudget
        self.autocompleteBudget = autocompleteBudget
    }
}

public enum OrbitDockLayoutLogic {
    public static func allocateDockBudgets(
        viewportHeight: CGFloat, composerHeight: CGFloat, veilHeight: CGFloat,
        hasDecisions: Bool, hasPlanShelf: Bool, isAutocompleteActive: Bool = false
    ) -> OrbitDockBudgetAllocation {
        let height = max(0, viewportHeight)
        let reservedStage = min(80, height * 0.25)
        let rawAvailable = max(0, height - max(0, composerHeight) - max(0, veilHeight))
        let availableWithStage = max(0, rawAvailable - reservedStage)
        let decision: CGFloat
        let shelf: CGFloat
        let autocomplete: CGFloat
        if isAutocompleteActive {
            let decisionFloor = hasDecisions ? min(rawAvailable * 0.5, 72) : 0
            let maxForAutocomplete = max(0, rawAvailable - decisionFloor)
            autocomplete = min(maxForAutocomplete, min(176, max(min(96, maxForAutocomplete), height * 0.28)))
            let remainingRaw = max(0, rawAvailable - autocomplete)
            let remainingWithStage = max(0, availableWithStage - autocomplete)
            if hasDecisions {
                decision = min(remainingRaw, max(decisionFloor, min(height * 0.36, remainingWithStage)))
                shelf = hasPlanShelf ? max(0, min(height * 0.18, remainingWithStage - decision)) : 0
            } else {
                decision = 0
                shelf = hasPlanShelf ? max(0, min(height * 0.20, remainingWithStage)) : 0
            }
        } else {
            autocomplete = 0
            switch (hasDecisions, hasPlanShelf) {
            case (true, true):
                let decisionFloor = min(rawAvailable, 72)
                let shelfThreshold: CGFloat = 44
                let minComfortableDecision: CGFloat = 200
                if availableWithStage >= minComfortableDecision + shelfThreshold {
                    let preferredDecision = max(minComfortableDecision, availableWithStage * 0.72)
                    let maxDecisionForShelf = availableWithStage - shelfThreshold
                    decision = min(rawAvailable, min(maxDecisionForShelf, max(decisionFloor, preferredDecision)))
                } else {
                    let preferredDecision = max(min(224, rawAvailable), availableWithStage * 0.72)
                    let decisionCap = max(availableWithStage, min(224, rawAvailable))
                    decision = min(rawAvailable, max(decisionFloor, min(decisionCap, preferredDecision)))
                }
                shelf = max(0, min(height * 0.20, availableWithStage - decision))
            case (true, false):
                let decisionFloor = min(rawAvailable, 72)
                let preferredDecision = max(min(224, rawAvailable), min(height * 0.46, availableWithStage))
                let decisionCap = max(availableWithStage, min(224, rawAvailable))
                decision = min(rawAvailable, max(decisionFloor, min(decisionCap, preferredDecision)))
                shelf = 0
            case (false, true):
                decision = 0
                shelf = min(height * 0.22, availableWithStage)
            case (false, false):
                decision = 0
                shelf = 0
            }
        }
        return .init(decisionBudget: decision, planShelfBudget: shelf, autocompleteBudget: autocomplete)
    }

    public static func computeTrailingDockClearance(dockHeight: CGFloat, veilHeight: CGFloat) -> CGFloat {
        max(0, dockHeight) + max(0, veilHeight)
    }

    public static func shouldRestoreBottomAnchorAfterDockGrowth(
        wasPinnedToBottom: Bool, oldDockHeight: CGFloat, newDockHeight: CGFloat
    ) -> Bool {
        wasPinnedToBottom && newDockHeight > oldDockHeight
    }

    public static func computeUnobscuredStageViewportHeight(totalHeight: CGFloat, dockHeight: CGFloat) -> CGFloat {
        max(0, totalHeight - max(0, dockHeight))
    }

    public static func computeScrollToBottomPillVisibility(
        hasRows: Bool, isBottomAnchorMounted: Bool,
        unobscuredViewportHeight: CGFloat, minimumViewportHeight: CGFloat
    ) -> Bool {
        hasRows && !isBottomAnchorMounted && unobscuredViewportHeight >= minimumViewportHeight
    }

    public static func computeAutocompleteListHeight(
        rowCount: Int, rowHeight: CGFloat, padding: CGFloat, maxHeight: CGFloat
    ) -> (height: CGFloat, scrollEnabled: Bool) {
        guard rowCount > 0 else { return (0, false) }
        let contentHeight = CGFloat(rowCount) * max(0, rowHeight) + max(0, padding)
        let cap = max(0, maxHeight)
        return (min(contentHeight, cap), contentHeight > cap)
    }
}

public enum OrbitAttachmentReadinessLogic {
    public enum Attachment: Equatable {
        case uploading, failed, ready
    }

    public struct Readiness: Equatable {
        public let hasUploading: Bool
        public let hasFailed: Bool
        public var canSubmit: Bool { !hasUploading && !hasFailed }
    }

    public static func evaluateReadiness(attachments: [Attachment]) -> Readiness {
        Readiness(hasUploading: attachments.contains(.uploading), hasFailed: attachments.contains(.failed))
    }
}

public enum OrbitDraftMutationOrderLogic {
    public static func isCurrent(generation: UInt64, latestGeneration: UInt64?) -> Bool {
        generation == latestGeneration
    }
}

public enum OrbitTokenReplacementLogic {
    /// A UIKit-compatible UTF-16 range covering the complete mention around the caret.
    public static func mentionRange(in text: String, caretUTF16Offset: Int) -> NSRange? {
        guard caretUTF16Offset >= 0, caretUTF16Offset <= text.utf16.count,
              let trigger = OrbitComposerLogic.findActiveTrigger(in: text, cursorUtf16Offset: caretUTF16Offset),
              trigger.kind == .mention else { return nil }
        let utf16 = text.utf16
        let offset = utf16.index(utf16.startIndex, offsetBy: caretUTF16Offset)
        guard let caret = String.Index(offset, within: text) else { return nil }
        let delimiters = "[]{}()<>\"'`,;!?"
        guard !trigger.query.contains(where: { delimiters.contains($0) }) else { return nil }

        var end = caret
        while end < text.endIndex, !text[end].isWhitespace, !delimiters.contains(text[end]) {
            end = text.index(after: end)
        }
        let endOffset = end.utf16Offset(in: text)
        return NSRange(location: trigger.rangeLocationUtf16, length: endOffset - trigger.rangeLocationUtf16)
    }
}

// MARK: - Unified Mobile Header Display Model (Silent-When-Healthy Parity Across iOS / Android / HarmonyOS)

public enum OrbitHeaderMode: Equatable, Sendable {
    case unpaired
    case overview
    case paSetup
    case draft
    case subagent
    case personalAgent
    case activeSession
}

public enum OrbitHeaderTitleKind: Equatable, Sendable {
    case orbit
    case overview
    case personalAgent
    case newConversation
    case text
}

public enum OrbitHeaderSubtitleKind: Equatable, Sendable {
    case none
    case hostsCount
    case networkOffline
    case connecting
    case offline
    case subagentParent
    case worktreeBranch
    case hostWorktree
    case hostRepo
    case repoBranch
    case repo
    case hostSelectProject
    case selectProject
}

public enum OrbitHeaderDegradedTone: Equatable, Sendable {
    case none
    case warning
    case connecting
    case danger
}

public enum OrbitHeaderTitleAction: Equatable, Sendable {
    case none
    case pairHost
    case reconnect
    case workspaceMenu
}

public struct OrbitHeaderDisplayInput: Equatable, Sendable {
    public let hasPairedHosts: Bool
    public let isShowingGlobalOverview: Bool
    public let isShowingPaSetup: Bool
    public let isPersonalAgentSession: Bool
    public let isDraft: Bool
    public let isNetworkOffline: Bool
    public let agentTitle: String
    public let parentAgentTitle: String?
    public let activeCwd: String
    public let hostName: String
    public let hostCount: Int
    public let isConnectionHealthy: Bool
    public let isConnecting: Bool
    public let gitBranch: String
    public let isWorktree: Bool

    public init(
        hasPairedHosts: Bool,
        isShowingGlobalOverview: Bool = false,
        isShowingPaSetup: Bool = false,
        isPersonalAgentSession: Bool = false,
        isDraft: Bool = false,
        isNetworkOffline: Bool = false,
        agentTitle: String = "",
        parentAgentTitle: String? = nil,
        activeCwd: String = "",
        hostName: String = "",
        hostCount: Int = 0,
        isConnectionHealthy: Bool = true,
        isConnecting: Bool = false,
        gitBranch: String = "",
        isWorktree: Bool = false
    ) {
        self.hasPairedHosts = hasPairedHosts
        self.isShowingGlobalOverview = isShowingGlobalOverview
        self.isShowingPaSetup = isShowingPaSetup
        self.isPersonalAgentSession = isPersonalAgentSession
        self.isDraft = isDraft
        self.isNetworkOffline = isNetworkOffline
        self.agentTitle = agentTitle
        self.parentAgentTitle = parentAgentTitle
        self.activeCwd = activeCwd
        self.hostName = hostName
        self.hostCount = hostCount
        self.isConnectionHealthy = isConnectionHealthy
        self.isConnecting = isConnecting
        self.gitBranch = gitBranch
        self.isWorktree = isWorktree
    }
}

public struct OrbitHeaderDisplayModel: Equatable, Sendable {
    public let mode: OrbitHeaderMode
    public let titleKind: OrbitHeaderTitleKind
    public let titleText: String
    public let subtitleKind: OrbitHeaderSubtitleKind
    public let subtitlePrimary: String
    public let subtitleSecondary: String
    public let degradedTone: OrbitHeaderDegradedTone
    public let showsLeadingBack: Bool
    public let showsTitleChevron: Bool
    public let titleAction: OrbitHeaderTitleAction
    public let allowsScrollDivider: Bool
    public let showsOverviewButton: Bool
    public let isCwdUnset: Bool
}

public enum OrbitHeaderDisplayLogic {
    public static func isWorkspaceCwdUnset(_ activeCwd: String) -> Bool {
        let clean = activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || clean == "~"
    }

    public static func basenameOfCwd(_ activeCwd: String) -> String {
        let trimmed = activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "~" else { return "" }
        let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
        let stripped = normalized.reversed().drop(while: { $0 == "/" }).reversed()
        let str = String(stripped)
        if str.isEmpty { return "/" }
        if let idx = str.lastIndex(of: "/") {
            let tail = String(str[str.index(after: idx)...])
            return tail.isEmpty ? str : tail
        }
        return str
    }

    public static func resolve(_ input: OrbitHeaderDisplayInput) -> OrbitHeaderDisplayModel {
        let hostName = input.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwdUnset = isWorkspaceCwdUnset(input.activeCwd)
        let repo = basenameOfCwd(input.activeCwd)
        let branch = input.gitBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = input.agentTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        if !input.hasPairedHosts {
            return OrbitHeaderDisplayModel(
                mode: .unpaired,
                titleKind: .orbit,
                titleText: "Orbit",
                subtitleKind: .none,
                subtitlePrimary: "",
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .pairHost,
                allowsScrollDivider: false,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if input.isShowingGlobalOverview {
            return OrbitHeaderDisplayModel(
                mode: .overview,
                titleKind: .overview,
                titleText: "",
                subtitleKind: .none,
                subtitlePrimary: "",
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: true,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if input.isShowingPaSetup {
            return OrbitHeaderDisplayModel(
                mode: .paSetup,
                titleKind: .personalAgent,
                titleText: "",
                subtitleKind: input.hostCount > 1 ? .hostsCount : .none,
                subtitlePrimary: hostName,
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: false,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if input.isDraft {
            return OrbitHeaderDisplayModel(
                mode: .draft,
                titleKind: .newConversation,
                titleText: "",
                subtitleKind: .none,
                subtitlePrimary: "",
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: false,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if let rawParent = input.parentAgentTitle {
            let cleanParent = rawParent.trimmingCharacters(in: .whitespacesAndNewlines)
            let titleKind: OrbitHeaderTitleKind = cleanTitle.isEmpty ? .newConversation : .text
            if input.isNetworkOffline {
                return OrbitHeaderDisplayModel(
                    mode: .subagent,
                    titleKind: titleKind,
                    titleText: cleanTitle,
                    subtitleKind: .networkOffline,
                    subtitlePrimary: "",
                    subtitleSecondary: "",
                    degradedTone: .warning,
                    showsLeadingBack: true,
                    showsTitleChevron: false,
                    titleAction: .none,
                    allowsScrollDivider: true,
                    showsOverviewButton: false,
                    isCwdUnset: cwdUnset
                )
            }
            if !input.isConnectionHealthy {
                return OrbitHeaderDisplayModel(
                    mode: .subagent,
                    titleKind: titleKind,
                    titleText: cleanTitle,
                    subtitleKind: input.isConnecting ? .connecting : .offline,
                    subtitlePrimary: hostName,
                    subtitleSecondary: "",
                    degradedTone: input.isConnecting ? .connecting : .danger,
                    showsLeadingBack: true,
                    showsTitleChevron: false,
                    titleAction: input.isConnecting ? .none : .reconnect,
                    allowsScrollDivider: true,
                    showsOverviewButton: false,
                    isCwdUnset: cwdUnset
                )
            }
            return OrbitHeaderDisplayModel(
                mode: .subagent,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: .subagentParent,
                subtitlePrimary: cleanParent,
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: true,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: true,
                showsOverviewButton: false,
                isCwdUnset: cwdUnset
            )
        }

        if input.isPersonalAgentSession {
            if input.isNetworkOffline {
                return OrbitHeaderDisplayModel(
                    mode: .personalAgent,
                    titleKind: .personalAgent,
                    titleText: "",
                    subtitleKind: .networkOffline,
                    subtitlePrimary: "",
                    subtitleSecondary: "",
                    degradedTone: .warning,
                    showsLeadingBack: false,
                    showsTitleChevron: false,
                    titleAction: .none,
                    allowsScrollDivider: true,
                    showsOverviewButton: true,
                    isCwdUnset: cwdUnset
                )
            }
            if !input.isConnectionHealthy {
                return OrbitHeaderDisplayModel(
                    mode: .personalAgent,
                    titleKind: .personalAgent,
                    titleText: "",
                    subtitleKind: input.isConnecting ? .connecting : .offline,
                    subtitlePrimary: hostName,
                    subtitleSecondary: "",
                    degradedTone: input.isConnecting ? .connecting : .danger,
                    showsLeadingBack: false,
                    showsTitleChevron: false,
                    titleAction: input.isConnecting ? .none : .reconnect,
                    allowsScrollDivider: true,
                    showsOverviewButton: true,
                    isCwdUnset: cwdUnset
                )
            }
            return OrbitHeaderDisplayModel(
                mode: .personalAgent,
                titleKind: .personalAgent,
                titleText: "",
                subtitleKind: input.hostCount > 1 ? .hostsCount : .none,
                subtitlePrimary: hostName,
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: cwdUnset
            )
        }

        let titleKind: OrbitHeaderTitleKind = cleanTitle.isEmpty ? .newConversation : .text
        if input.isNetworkOffline {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: .networkOffline,
                subtitlePrimary: "",
                subtitleSecondary: "",
                degradedTone: .warning,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: .none,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: cwdUnset
            )
        }
        if !input.isConnectionHealthy {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: input.isConnecting ? .connecting : .offline,
                subtitlePrimary: hostName,
                subtitleSecondary: "",
                degradedTone: input.isConnecting ? .connecting : .danger,
                showsLeadingBack: false,
                showsTitleChevron: false,
                titleAction: input.isConnecting ? .none : .reconnect,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: cwdUnset
            )
        }

        let isMultiHost = input.hostCount > 1
        if cwdUnset {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: (!hostName.isEmpty) ? .hostSelectProject : .selectProject,
                subtitlePrimary: hostName,
                subtitleSecondary: "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: true,
                titleAction: .workspaceMenu,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: true
            )
        }

        if input.isWorktree && !branch.isEmpty {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: (isMultiHost && !hostName.isEmpty) ? .hostWorktree : .worktreeBranch,
                subtitlePrimary: (isMultiHost && !hostName.isEmpty) ? hostName : branch,
                subtitleSecondary: (isMultiHost && !hostName.isEmpty) ? branch : "",
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: true,
                titleAction: .workspaceMenu,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: false
            )
        }

        if isMultiHost && !hostName.isEmpty {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: .hostRepo,
                subtitlePrimary: hostName,
                subtitleSecondary: repo,
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: true,
                titleAction: .workspaceMenu,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: false
            )
        }

        if !branch.isEmpty {
            return OrbitHeaderDisplayModel(
                mode: .activeSession,
                titleKind: titleKind,
                titleText: cleanTitle,
                subtitleKind: .repoBranch,
                subtitlePrimary: repo,
                subtitleSecondary: branch,
                degradedTone: .none,
                showsLeadingBack: false,
                showsTitleChevron: true,
                titleAction: .workspaceMenu,
                allowsScrollDivider: true,
                showsOverviewButton: true,
                isCwdUnset: false
            )
        }

        return OrbitHeaderDisplayModel(
            mode: .activeSession,
            titleKind: titleKind,
            titleText: cleanTitle,
            subtitleKind: .repo,
            subtitlePrimary: repo,
            subtitleSecondary: "",
            degradedTone: .none,
            showsLeadingBack: false,
            showsTitleChevron: true,
            titleAction: .workspaceMenu,
            allowsScrollDivider: true,
            showsOverviewButton: true,
            isCwdUnset: false
        )
    }
}

// MARK: - Compact Host Label & Collision-Safe Disambiguation (Parity-4/5)

public struct OrbitHostLabelInput: Equatable, Hashable, Sendable {
    public let hostId: String
    public let displayName: String
    public let hostname: String
    public let fallbackEndpoint: String?

    public init(
        hostId: String,
        displayName: String,
        hostname: String = "",
        fallbackEndpoint: String? = nil
    ) {
        self.hostId = hostId
        self.displayName = displayName
        self.hostname = hostname
        self.fallbackEndpoint = fallbackEndpoint
    }
}

public enum OrbitHostLabelLogic {
    private static let maxFullFqdnLength = 24
    private static let minFqdnLabelCount = 3
    private static let minKeptPrefixLength = 2
    private static let localSuffix = ".local"

    /// Compacts a single host label by preferring trimmed `displayName` over `hostname`,
    /// stripping trailing case-insensitive `.local` when the prefix has at least 2 characters,
    /// and conservatively shortening multi-label FQDNs longer than 24 characters with >= 3 dot labels.
    /// Raw IPv4/IPv6 addresses and names containing `:` or whitespace are returned verbatim (trimmed).
    public static func compactLabel(displayName: String, hostname: String = "") -> String {
        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = !trimmedDisplay.isEmpty
            ? trimmedDisplay
            : hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return compactSingle(raw)
    }

    /// Computes collision-safe compact labels keyed by `hostId` across a fleet of paired hosts.
    /// When distinct hosts collapse to the same compacted label (case-insensitively), keeps the
    /// minimal distinguishing DNS labels (stripping shared trailing domain labels) or falls back
    /// to a unique endpoint suffix (`OrbitEndpointLogic.disambiguationSuffix`) / short `#hostId` tag.
    public static func disambiguatedLabels(for hosts: [OrbitHostLabelInput]) -> [String: String] {
        guard !hosts.isEmpty else { return [:] }

        var uniqueHosts: [OrbitHostLabelInput] = []
        uniqueHosts.reserveCapacity(hosts.count)
        var seenHostIds: Set<String> = []
        seenHostIds.reserveCapacity(hosts.count)
        for host in hosts {
            if seenHostIds.insert(host.hostId).inserted {
                uniqueHosts.append(host)
            }
        }

        let rawNames = uniqueHosts.map(rawPrimaryName(for:))
        let baseLabels = rawNames.map(compactSingle(_:))

        if uniqueHosts.count == 1 {
            return [uniqueHosts[0].hostId: baseLabels[0]]
        }

        var labels = baseLabels

        // Pass 1: Resolve collisions introduced by `.local` stripping or FQDN compaction via DNS labels.
        var baseBuckets: [String: [Int]] = [:]
        baseBuckets.reserveCapacity(uniqueHosts.count)
        for index in uniqueHosts.indices {
            baseBuckets[baseLabels[index].lowercased(), default: []].append(index)
        }

        for key in baseBuckets.keys.sorted() {
            guard let indices = baseBuckets[key], indices.count > 1 else { continue }
            let bucketSet = Set(indices)
            var outsideLower: Set<String> = []
            for idx in uniqueHosts.indices where !bucketSet.contains(idx) {
                outsideLower.insert(labels[idx].lowercased())
                outsideLower.insert(rawNames[idx].lowercased())
            }

            var proposed: [Int: String] = [:]
            proposed.reserveCapacity(indices.count)
            for idx in indices {
                let raw = rawNames[idx]
                let base = baseLabels[idx]
                guard raw != base, isCompactableHostname(raw) else {
                    proposed[idx] = base
                    continue
                }
                let rawLower = raw.lowercased()
                let distinctPeers = indices.compactMap { peerIdx -> String? in
                    guard peerIdx != idx else { return nil }
                    let peerRaw = rawNames[peerIdx]
                    guard !peerRaw.isEmpty, peerRaw.lowercased() != rawLower else { return nil }
                    return peerRaw
                }
                guard !distinctPeers.isEmpty else {
                    proposed[idx] = base
                    continue
                }
                proposed[idx] = stripSharedTrailingDomainLabels(raw, peers: distinctPeers)
            }

            for idx in indices {
                let candidate = proposed[idx] ?? baseLabels[idx]
                let lower = candidate.lowercased()
                let hasDistinctRawCollision = indices.contains { peerIdx in
                    peerIdx != idx
                        && rawNames[peerIdx].lowercased() != rawNames[idx].lowercased()
                        && (proposed[peerIdx] ?? baseLabels[peerIdx]).lowercased() == lower
                }
                if outsideLower.contains(lower) || hasDistinctRawCollision {
                    labels[idx] = rawNames[idx]
                } else {
                    labels[idx] = candidate
                }
            }
        }

        // Pass 2: Resolve any remaining collisions (identical display names or raw names) via endpoint or `#hostId`.
        var finalBuckets: [String: [Int]] = [:]
        finalBuckets.reserveCapacity(uniqueHosts.count)
        for index in uniqueHosts.indices {
            let key = labels[index].lowercased()
            if !key.isEmpty {
                finalBuckets[key, default: []].append(index)
            }
        }

        for key in finalBuckets.keys.sorted() {
            guard let indices = finalBuckets[key], indices.count > 1 else { continue }
            let bucketSet = Set(indices)
            var outsideLower: Set<String> = []
            for idx in uniqueHosts.indices where !bucketSet.contains(idx) {
                outsideLower.insert(labels[idx].lowercased())
            }

            let endpointCandidates = indices.compactMap { idx -> (Int, String)? in
                guard let suffix = endpointDisambiguationLabel(for: uniqueHosts[idx]) else {
                    return nil
                }
                return (idx, "\(labels[idx]) · \(suffix)")
            }

            if endpointCandidates.count == indices.count {
                let lowered = endpointCandidates.map { $0.1.lowercased() }
                let uniqueInBucket = Set(lowered).count == lowered.count
                let clashesOutside = lowered.contains(where: { outsideLower.contains($0) })
                if uniqueInBucket && !clashesOutside {
                    for (idx, value) in endpointCandidates {
                        labels[idx] = value
                    }
                    continue
                }
            }

            let tags = uniqueShortHostIdTags(
                for: indices.map { uniqueHosts[$0].hostId },
                baseLabels: indices.map { labels[$0] },
                forbiddenLower: outsideLower
            )
            for (offset, idx) in indices.enumerated() {
                let tag = tags[offset]
                if !tag.isEmpty {
                    labels[idx] = "\(labels[idx]) #\(tag)"
                }
            }
        }

        var result: [String: String] = [:]
        result.reserveCapacity(uniqueHosts.count)
        for idx in uniqueHosts.indices {
            result[uniqueHosts[idx].hostId] = labels[idx]
        }
        return result
    }

    /// Returns the compact, collision-safe display label for `host` within `allHosts`.
    public static func label(for host: OrbitHostLabelInput, among allHosts: [OrbitHostLabelInput]) -> String {
        if allHosts.isEmpty {
            return compactSingle(rawPrimaryName(for: host))
        }
        if allHosts.count == 1 && allHosts[0].hostId == host.hostId {
            return compactSingle(rawPrimaryName(for: host))
        }
        if let existingIndex = allHosts.firstIndex(where: { $0.hostId == host.hostId }) {
            if allHosts[existingIndex] == host {
                return disambiguatedLabels(for: allHosts)[host.hostId] ?? compactSingle(rawPrimaryName(for: host))
            }
            var adjusted = allHosts
            adjusted[existingIndex] = host
            return disambiguatedLabels(for: adjusted)[host.hostId] ?? compactSingle(rawPrimaryName(for: host))
        }
        var combined = allHosts
        combined.append(host)
        return disambiguatedLabels(for: combined)[host.hostId] ?? compactSingle(rawPrimaryName(for: host))
    }

    private static func rawPrimaryName(for host: OrbitHostLabelInput) -> String {
        let display = host.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !display.isEmpty { return display }
        let name = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return host.hostId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCompactableHostname(_ clean: String) -> Bool {
        guard !clean.isEmpty else { return false }
        if clean.contains(":") || clean.contains(where: { $0.isWhitespace }) {
            return false
        }
        return !isIPv4Address(clean)
    }

    private static func compactSingle(_ clean: String) -> String {
        guard isCompactableHostname(clean) else { return clean }

        var working = clean
        if let localRange = working.range(of: localSuffix, options: [.caseInsensitive, .anchored, .backwards]) {
            let prefix = working[..<localRange.lowerBound]
            if prefix.count >= minKeptPrefixLength && !prefix.hasSuffix(".") {
                working = String(prefix)
            }
        }

        if working.count > maxFullFqdnLength {
            let parts = working.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= minFqdnLabelCount,
               parts.allSatisfy({ !$0.isEmpty }),
               let first = parts.first,
               first.count >= minKeptPrefixLength {
                return String(first)
            }
        }
        return working
    }

    private static func stripSharedTrailingDomainLabels(_ target: String, peers: [String]) -> String {
        let targetParts = target.split(separator: ".", omittingEmptySubsequences: false)
        guard targetParts.count > 1, targetParts.allSatisfy({ !$0.isEmpty }) else {
            return target
        }
        var sharedSuffixCount = targetParts.count - 1
        for peer in peers {
            let peerParts = peer.split(separator: ".", omittingEmptySubsequences: false)
            guard peerParts.count > 1, peerParts.allSatisfy({ !$0.isEmpty }) else {
                return target
            }
            let maxComparable = min(sharedSuffixCount, peerParts.count - 1)
            var matched = 0
            while matched < maxComparable,
                  targetParts[targetParts.count - 1 - matched].lowercased()
                    == peerParts[peerParts.count - 1 - matched].lowercased() {
                matched += 1
            }
            sharedSuffixCount = matched
            if sharedSuffixCount == 0 {
                return target
            }
        }
        let kept = targetParts.prefix(targetParts.count - sharedSuffixCount).joined(separator: ".")
        return kept.count >= minKeptPrefixLength ? kept : target
    }

    private static func endpointDisambiguationLabel(for host: OrbitHostLabelInput) -> String? {
        guard let raw = host.fallbackEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let normalized = raw.contains("://") ? raw : "http://\(raw)"
        guard let url = URL(string: normalized),
              let parsedHost = url.host,
              !parsedHost.isEmpty else {
            return nil
        }
        if let port = url.port, (1...Int(UInt16.max)).contains(port) {
            return OrbitEndpointLogic.disambiguationSuffix(
                hostId: host.hostId,
                remotePort: UInt16(port),
                directEndpoints: [normalized]
            )
        }
        return parsedHost
    }

    private static func uniqueShortHostIdTags(
        for hostIds: [String],
        baseLabels: [String],
        forbiddenLower: Set<String>
    ) -> [String] {
        let cleaned = hostIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func isValid(_ tags: [String]) -> Bool {
            guard tags.allSatisfy({ !$0.isEmpty }) else { return false }
            var seen: Set<String> = []
            seen.reserveCapacity(tags.count)
            for (index, tag) in tags.enumerated() {
                let fullLower = "\(baseLabels[index]) #\(tag)".lowercased()
                if forbiddenLower.contains(fullLower) || !seen.insert(fullLower).inserted {
                    return false
                }
            }
            return true
        }

        let prefix4 = cleaned.map { String($0.prefix(4)) }
        if isValid(prefix4) { return prefix4 }

        if cleaned.allSatisfy({ $0.count >= 4 }) {
            let suffix4 = cleaned.map { String($0.suffix(4)) }
            if isValid(suffix4) { return suffix4 }
        }

        let maxLen = cleaned.map(\.count).max() ?? 0
        for length in [6, 8, 12, 16, maxLen] where length > 4 {
            let candidate = cleaned.map { String($0.prefix(length)) }
            if isValid(candidate) { return candidate }
        }

        return cleaned
    }

    private static func isIPv4Address(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty,
                  part.count <= 3,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let val = Int(part),
                  (0...255).contains(val) else {
                return false
            }
        }
        return true
    }
}

// MARK: - Drawer Swipe vs Horizontal Scroll Gesture Arbitration (Parity-2)

public enum OrbitDrawerPanLock: Equatable, Sendable {
    case undecided
    case allowDrawer
    case lockToHorizontalScroll
}

public enum OrbitDrawerGestureArbitration {
    public static let leftEdgeEpsilon: Double = 0.5
    private static let horizontalDominanceRatio: Double = 1.15

    /// Evaluates the opening pan gesture at touch-start / first movement:
    /// - When a competing horizontal scroller is scrolled past `leftEdgeEpsilon` (`> 0.5pt`), locks the
    ///   entire gesture to horizontal scroll so mid-stroke reversals past `0` never yank the drawer open.
    /// - When the user first swipes deeper into the horizontal scroller (`forwardDx < -0.5`), locks the
    ///   entire gesture to horizontal scroll even if the finger later reverses without lifting.
    /// - When resting at the leading edge (`<= 0.5pt`) with a fresh forward horizontal swipe
    ///   (`forwardDx > 0 && |dx| > |dy| * 1.15`), allows the sidebar drawer to open.
    public static func evaluateOpenStart(
        hasHorizontalScroller: Bool,
        scrollerLeadingOffset: Double,
        dx: Double,
        dy: Double,
        isRTL: Bool = false
    ) -> OrbitDrawerPanLock {
        guard dx.isFinite, dy.isFinite else { return .undecided }
        let forwardDx = isRTL ? -dx : dx
        let isHorizontalDominant = abs(dx) > abs(dy) * horizontalDominanceRatio

        guard hasHorizontalScroller else {
            return (forwardDx > 0 && isHorizontalDominant) ? .allowDrawer : .undecided
        }
        if !scrollerLeadingOffset.isFinite || scrollerLeadingOffset > leftEdgeEpsilon {
            return .lockToHorizontalScroll
        }
        if forwardDx < -leftEdgeEpsilon {
            return .lockToHorizontalScroll
        }
        if forwardDx > 0 && isHorizontalDominant && scrollerLeadingOffset <= leftEdgeEpsilon {
            return .allowDrawer
        }
        return .undecided
    }

    /// Symmetric arbitration rule for closing an already-open sidebar drawer over a horizontal scroller.
    public static func evaluateCloseStart(
        hasHorizontalScroller: Bool,
        scrollerTrailingOffset: Double,
        dx: Double,
        dy: Double,
        isRTL: Bool = false
    ) -> OrbitDrawerPanLock {
        guard dx.isFinite, dy.isFinite else { return .undecided }
        let forwardDx = isRTL ? -dx : dx
        let backwardDx = -forwardDx
        let isHorizontalDominant = abs(dx) > abs(dy) * horizontalDominanceRatio

        guard hasHorizontalScroller else {
            return (backwardDx > 0 && isHorizontalDominant) ? .allowDrawer : .undecided
        }
        if !scrollerTrailingOffset.isFinite || scrollerTrailingOffset > leftEdgeEpsilon {
            return .lockToHorizontalScroll
        }
        if backwardDx < -leftEdgeEpsilon {
            return .lockToHorizontalScroll
        }
        if backwardDx > 0 && isHorizontalDominant && scrollerTrailingOffset <= leftEdgeEpsilon {
            return .allowDrawer
        }
        return .undecided
    }

    /// Returns `true` when `locationX` lies within the interactive drawer edge band
    /// expanded by the corresponding physical safe-area inset (notch / Dynamic Island in landscape).
    /// In LTR (`isRTL == false`), checks `[0, safeAreaLeading + edgeWidth]`.
    /// In RTL (`isRTL == true`), checks `[containerWidth - (safeAreaTrailing + edgeWidth), containerWidth]`.
    public static func isWithinSafeEdge(
        locationX: Double,
        containerWidth: Double,
        safeAreaLeading: Double,
        safeAreaTrailing: Double,
        edgeWidth: Double,
        isRTL: Bool = false
    ) -> Bool {
        guard locationX.isFinite,
              containerWidth.isFinite,
              safeAreaLeading.isFinite,
              safeAreaTrailing.isFinite,
              edgeWidth.isFinite,
              containerWidth > 0,
              edgeWidth > 0,
              locationX >= 0,
              locationX <= containerWidth else {
            return false
        }
        if isRTL {
            let inset = max(0, safeAreaTrailing)
            return locationX >= max(0, containerWidth - (inset + edgeWidth))
        }
        let inset = max(0, safeAreaLeading)
        return locationX <= min(containerWidth, inset + edgeWidth)
    }
}

// MARK: - Context Window Occupancy Logic (Parity-6)

public enum OrbitOccupancyTier: Equatable, Sendable {
    case normal
    case warning
    case critical
}

public enum OrbitContextOccupancyLogic {
    public static let warningThreshold: Double = 70.0
    public static let criticalThreshold: Double = 90.0
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Classifies raw occupancy percentage: `>= 90` critical, `>= 70` warning, else normal.
    public static func tier(forPercent percent: Double) -> OrbitOccupancyTier {
        guard percent.isFinite else { return .normal }
        if percent >= criticalThreshold { return .critical }
        if percent >= warningThreshold { return .warning }
        return .normal
    }

    /// Rounds and clamps `percent` safely into `0...100`. Non-finite `NaN` yields `0`.
    public static func clampedPercent(_ percent: Double) -> Int {
        guard !percent.isNaN else { return 0 }
        if percent <= 0 { return 0 }
        if percent >= 100 { return 100 }
        return Int(percent.rounded())
    }

    /// Returns an SF Symbol name available since iOS 16.0 matching the occupancy tier.
    public static func symbolName(forPercent percent: Double) -> String {
        switch tier(forPercent: percent) {
        case .critical:
            return "gauge.high"
        case .warning:
            return "gauge.medium"
        case .normal:
            return "gauge.low"
        }
    }

    /// Formats a token count compactly using POSIX decimal punctuation (e.g. `850`, `12.4k`, `1.2M`).
    public static func formatTokenCount(_ tokens: UInt64) -> String {
        if tokens >= 999_950 {
            return String(format: "%.1fM", locale: posixLocale, Double(tokens) / 1_000_000.0)
        }
        if tokens >= 1_000 {
            return String(format: "%.1fk", locale: posixLocale, Double(tokens) / 1_000.0)
        }
        return "\(tokens)"
    }
}

// MARK: - Window Appearance Targeting (Prevents Opaque Paint on UIKit Overlay Windows)

public enum OrbitWindowAppearanceLogic {
    /// Only exact app-owned `UIWindow` instances at `.normal` window level should receive
    /// opaque canvas `backgroundColor` and appearance styling. Private UIKit overlay windows
    /// such as `UITextEffectsWindow` (level 10) and `UIRemoteKeyboardWindow` stay transparent
    /// full-screen layers above the app window; painting them opaque causes a permanent black
    /// screen after returning from background or switching themes.
    public static func shouldStyleWindow(
        isExactUIWindow: Bool,
        windowLevelRaw: Double,
        normalLevelRaw: Double = 0.0
    ) -> Bool {
        isExactUIWindow && windowLevelRaw == normalLevelRaw
    }
}

// MARK: - Goal Slash Command Parsing (Desktop Parity)

public enum OrbitGoalSlashAction: Equatable, Sendable {
    case none
    case inspect
    case edit
    case clear
    case start(objective: String)
}

public enum OrbitGoalSlashCommandLogic {
    private static let clearAliases: Set<String> = [
        "clear", "stop", "off", "cancel", "reset", "none"
    ]

    /// Classifies a composer draft + optional explicit slash directive into a `/goal` action,
    /// matching Desktop `apps/desktop/src/lib/slash-commands.ts` verbatim.
    public static func classify(
        rawText: String,
        explicitDirectiveRaw: String?
    ) -> OrbitGoalSlashAction {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitIsGoal = explicitDirectiveRaw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "goal"

        let goalArg: String?
        if explicitIsGoal {
            goalArg = trimmed
        } else {
            let lower = trimmed.lowercased()
            if lower == "/goal" {
                goalArg = ""
            } else if lower.hasPrefix("/goal"),
                      let afterIndex = trimmed.index(trimmed.startIndex, offsetBy: 5, limitedBy: trimmed.endIndex),
                      afterIndex < trimmed.endIndex,
                      trimmed[afterIndex].isWhitespace {
                goalArg = trimmed[afterIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                goalArg = nil
            }
        }

        guard let arg = goalArg else { return .none }
        let argLower = arg.lowercased()
        if argLower.isEmpty {
            return .inspect
        }
        if argLower == "edit" {
            return .edit
        }
        if clearAliases.contains(argLower) {
            return .clear
        }
        return .start(objective: arg)
    }
}

// MARK: - Personal Agent Candidate Ranking (Core & Desktop Parity)

public struct OrbitPersonalAgentCandidate: Equatable, Sendable {
    public let hostId: String
    public let agentId: String
    public let isPrimaryRouterHost: Bool
    public let isHostOnline: Bool
    public let updatedAtRfc3339: String

    public init(
        hostId: String,
        agentId: String,
        isPrimaryRouterHost: Bool,
        isHostOnline: Bool,
        updatedAtRfc3339: String
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.isPrimaryRouterHost = isPrimaryRouterHost
        self.isHostOnline = isHostOnline
        self.updatedAtRfc3339 = updatedAtRfc3339
    }
}

public enum OrbitPersonalAgentResolutionLogic {
    /// Picks the single canonical Personal Agent across all connected hosts using the exact
    /// tie-breaking order used by `orbit-client-core` and Desktop:
    /// primary router host -> online host -> newest `updatedAtRfc3339` -> deterministic `(hostId, agentId)`.
    public static func selectPrimary(
        from candidates: [OrbitPersonalAgentCandidate]
    ) -> OrbitPersonalAgentCandidate? {
        candidates.min { lhs, rhs in
            if lhs.isPrimaryRouterHost != rhs.isPrimaryRouterHost {
                return lhs.isPrimaryRouterHost
            }
            if lhs.isHostOnline != rhs.isHostOnline {
                return lhs.isHostOnline
            }
            if lhs.updatedAtRfc3339 != rhs.updatedAtRfc3339 {
                return lhs.updatedAtRfc3339 > rhs.updatedAtRfc3339
            }
            if lhs.hostId != rhs.hostId {
                return lhs.hostId < rhs.hostId
            }
            return lhs.agentId < rhs.agentId
        }
    }
}

// MARK: - Stage Copy, Activity & Semantic Icon Parity Logic (Desktop Mirror)

public enum OrbitStageParityLogic {
    public static let thinkingSymbol = "brain"
    public static let failureSymbol = "exclamationmark.triangle"
    public static let earlierStepsSymbol = "chevron.up.chevron.down"
    public static let compactionSymbol = "arrow.down.and.line.horizontal.and.arrow.up"
    public static let wakeupSymbol = "arrow.clockwise"

    public enum LastLiveSegmentKind: Equatable, Sendable {
        case none
        case assistantMessage(isStreaming: Bool)
        case agentMessage
        case notice
        case wakeup(label: String)
        case liveCompaction
        case compaction
        case stepGroup
    }

    public static func isLiveCompactionSegment(key: String, label: String) -> Bool {
        if key.hasPrefix("compact-live-") {
            return true
        }
        let lower = label.lowercased()
        return lower.contains("compacting") || lower.contains("compaction requested")
    }

    public enum TrailingActivityResolution: Equatable, Sendable {
        case working
        case thinking
        case customStatus(String)
    }

    public enum SearchSubkind: Equatable, Sendable {
        case web
        case glob
        case grep
    }

    public enum GenericSubagentToolKind: Equatable, Sendable {
        case dispatch
        case message
    }

    public struct ParsedGenericToolName: Equatable, Sendable {
        public let serverName: String?
        public let actionLabel: String
        public let displayLabel: String

        public init(serverName: String?, actionLabel: String, displayLabel: String) {
            self.serverName = serverName
            self.actionLabel = actionLabel
            self.displayLabel = displayLabel
        }
    }

    public struct ParsedTimerToolCall: Equatable, Sendable {
        public enum Action: Equatable, Sendable {
            case create
            case cancel
            case list
        }

        public let action: Action
        public let durationSeconds: Double?
        public let cronExpression: String?

        public init(action: Action, durationSeconds: Double?, cronExpression: String?) {
            self.action = action
            self.durationSeconds = durationSeconds
            self.cronExpression = cronExpression
        }
    }

    public enum StageToolIconSemantic: String, Equatable, Sendable {
        case shell
        case fileRead
        case fileCreate
        case fileEdit
        case searchText
        case searchFiles
        case web
        case subagent
        case timer
        case message
        case plan
        case mcp
        case generic
    }

    private static let wakingBackgroundTaskRegex = try? NSRegularExpression(
        pattern: #"background[_\s]task"#,
        options: [.caseInsensitive]
    )
    private static let webSearchTitleRegex = try? NSRegularExpression(
        pattern: #"\b(?:web|internet|google|bing|url)\b"#,
        options: [.caseInsensitive]
    )
    private static let globSearchTitleRegex = try? NSRegularExpression(
        pattern: #"\b(?:glob|find files|file pattern|list files)\b"#,
        options: [.caseInsensitive]
    )
    private static let fileCreateTitleRegex = try? NSRegularExpression(
        pattern: #"^(?:create|created|write|wrote)\b"#,
        options: [.caseInsensitive]
    )
    private static let diffDevNullRegex = try? NSRegularExpression(
        pattern: #"---\s+/dev/null"#
    )
    private static let camelBoundaryRegex = try? NSRegularExpression(
        pattern: #"([a-z0-9])([A-Z])"#
    )
    private static let serverPluginPrefixRegex = try? NSRegularExpression(
        pattern: #"^plugin_[^_]+_"#,
        options: [.caseInsensitive]
    )
    private static let managedDispatchRegex = try? NSRegularExpression(
        pattern: #"^(?:(?:mcp )?orbit )?(?:create agent|spawn workspace peer)$"#,
        options: [.caseInsensitive]
    )
    private static let invokeSubagentPhraseRegex = try? NSRegularExpression(
        pattern: #"^(?:invoke|spawn)\s+subagent$"#,
        options: [.caseInsensitive]
    )

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex, !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func ensureTrailingEllipsis(_ text: String) -> String {
        text.hasSuffix("…") ? text : "\(text)…"
    }

    /// Single source of truth mirroring Desktop `stage-turn-card.tsx`:
    /// - Empty `lastSegment` (brand new turn before first event) -> `.working` (`Working…` / `处理中…`)
    /// - Non-hidden trailing `wakeup` label -> `.customStatus("<label>…")`
    /// - `agentStatusLabel` matching `/waking/i` (excluding `background_task` / `background task`) -> `.customStatus("<status>…")`
    /// - Any other non-streaming post-segment gap (after assistant prose, agent message, notice, compaction) -> `.thinking` (`Thinking…` / `思考中…`)
    public static func resolveTrailingActivity(
        isTurnActive: Bool,
        hasLiveBackgroundTasks: Bool,
        agentStatusLabel: String?,
        lastSegment: LastLiveSegmentKind
    ) -> TrailingActivityResolution? {
        guard isTurnActive else { return nil }
        if hasLiveBackgroundTasks || OrbitAgentLogic.isBackgroundWaitingStatusLabel(agentStatusLabel) {
            return nil
        }
        if case let .wakeup(label) = lastSegment,
           OrbitAgentLogic.isWaitingWakeupLabel(label) {
            return nil
        }
        switch lastSegment {
        case .stepGroup, .liveCompaction:
            return nil
        case let .assistantMessage(isStreaming):
            if isStreaming { return nil }
        case .none, .agentMessage, .notice, .wakeup, .compaction:
            break
        }

        if case .none = lastSegment {
            return .working
        }
        if case let .wakeup(label) = lastSegment {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !OrbitAgentLogic.isHiddenWakeupLabel(trimmed) {
                return .customStatus(ensureTrailingEllipsis(trimmed))
            }
        }
        if let status = agentStatusLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !status.isEmpty,
           status.range(of: "waking", options: .caseInsensitive) != nil,
           !matches(wakingBackgroundTaskRegex, in: status) {
            return .customStatus(ensureTrailingEllipsis(status))
        }
        return .thinking
    }

    /// Maps semantic tool kinds to restrained iOS 16+ SF Symbols aligned with Desktop Lucide icons.
    public static func sfSymbolName(for semantic: StageToolIconSemantic) -> String {
        switch semantic {
        case .shell:
            return "terminal"
        case .fileRead:
            return "doc.text"
        case .fileCreate:
            return "doc.badge.plus"
        case .fileEdit:
            return "pencil.line"
        case .searchText:
            return "magnifyingglass"
        case .searchFiles:
            return "doc.text.magnifyingglass"
        case .web:
            return "globe"
        case .subagent:
            return "arrow.triangle.branch"
        case .timer:
            return "timer"
        case .message:
            return "text.bubble"
        case .plan:
            return "list.bullet.clipboard"
        case .mcp, .generic:
            return "wrench"
        }
    }

    public static func classifySearchTool(query: String, summaryTitle: String) -> SearchSubkind {
        let titleTrimmed = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryTrimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerQuery = queryTrimmed.lowercased()
        if matches(webSearchTitleRegex, in: titleTrimmed)
            || lowerQuery.hasPrefix("http://")
            || lowerQuery.hasPrefix("https://") {
            return .web
        }
        let hasWhitespace = queryTrimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        if matches(globSearchTitleRegex, in: titleTrimmed)
            || (!hasWhitespace && (queryTrimmed.hasPrefix("*/") || queryTrimmed.hasPrefix("**/"))) {
            return .glob
        }
        return .grep
    }

    public static func isFileCreate(summaryTitle: String, unifiedDiff: String?) -> Bool {
        let trimmed = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if matches(fileCreateTitleRegex, in: trimmed) {
            return true
        }
        if let unifiedDiff, matches(diffDevNullRegex, in: unifiedDiff) {
            return true
        }
        return false
    }

    public static func basenameOfPath(_ filePath: String) -> String {
        var trimmed = filePath
        while trimmed.hasSuffix("/") || trimmed.hasSuffix("\\") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        return parts.last.map(String.init) ?? trimmed
    }

    private static func stripRunPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("run") else { return trimmed }
        let afterRun = trimmed.dropFirst(3)
        guard let first = afterRun.unicodeScalars.first,
              CharacterSet.whitespacesAndNewlines.contains(first) else {
            return trimmed
        }
        return afterRun.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedToolLeaf(_ toolName: String) -> String {
        let stripped = stripRunPrefix(toolName).lowercased()
        guard !stripped.isEmpty else { return "" }
        let replacedDunder = stripped.replacingOccurrences(of: "__", with: "/")
        let last = replacedDunder.split(whereSeparator: { $0 == ":" || $0 == "/" || $0 == "." }).last.map(String.init) ?? stripped
        return last
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "_")
    }

    public static func isTimerToolName(_ toolName: String) -> Bool {
        let leaf = normalizedToolLeaf(toolName)
        return leaf == "schedule"
            || leaf == "orbit_timer"
            || leaf == "mcp_orbit_orbit_timer"
            || leaf == "schedule_wakeup"
    }

    public static func classifyGenericSubagentTool(_ toolName: String) -> GenericSubagentToolKind? {
        let stripped = stripRunPrefix(toolName)
        guard !stripped.isEmpty else { return nil }
        let cleanForManaged = stripped
            .lowercased()
            .map { ch -> Character in
                if ch == "_" || ch == "/" || ch == ":" || ch == "." || ch.isWhitespace {
                    return " "
                }
                return ch
            }
        let collapsedManaged = String(cleanForManaged)
            .split(separator: " ")
            .joined(separator: " ")
        if matches(managedDispatchRegex, in: collapsedManaged)
            || matches(invokeSubagentPhraseRegex, in: stripped) {
            return .dispatch
        }
        guard let firstToken = stripped.split(whereSeparator: { $0.isWhitespace }).first else {
            return nil
        }
        let lowerFirst = String(firstToken).lowercased()
        let replacedDunder = lowerFirst.replacingOccurrences(of: "__", with: "/")
        let leaf = replacedDunder.split(whereSeparator: { $0 == ":" || $0 == "/" || $0 == "." }).last.map(String.init) ?? lowerFirst
        if leaf == "invoke_subagent" || leaf == "spawn_subagent" {
            return .dispatch
        }
        let cleanLeaf = leaf.replacingOccurrences(of: "_", with: " ")
        if matches(managedDispatchRegex, in: cleanLeaf) {
            return .dispatch
        }
        switch leaf {
        case "send_message", "sendmessage", "send_agent_prompt", "message_peer",
             "mcp_orbit_send_agent_prompt", "mcp_orbit_message_peer":
            return .message
        default:
            return nil
        }
    }

    private static func parseJsonObject(_ raw: String) -> [String: Any]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parsed
    }

    public static func parseTimerToolCall(toolName: String, argumentsJson: String = "") -> ParsedTimerToolCall? {
        guard isTimerToolName(toolName) else { return nil }
        let args = parseJsonObject(argumentsJson)
        let rawAction = (args?["action"] ?? args?["Action"]) as? String
        let normAction = rawAction?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let action: ParsedTimerToolCall.Action
        if normAction == "cancel" || normAction == "delete" {
            action = .cancel
        } else if normAction == "list" {
            action = .list
        } else {
            action = .create
        }

        let rawSeconds = args?["duration_seconds"] ?? args?["DurationSeconds"]
        let durationSeconds: Double? = {
            if let num = rawSeconds as? NSNumber, !(rawSeconds is Bool) {
                let val = num.doubleValue
                return val.isFinite && val > 0 ? val : nil
            }
            return nil
        }()

        let rawCron = (args?["cron_expression"] ?? args?["CronExpression"]) as? String
        let cronExpression = rawCron?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCron = (cronExpression?.isEmpty == false) ? cronExpression : nil

        return ParsedTimerToolCall(
            action: action,
            durationSeconds: durationSeconds,
            cronExpression: cleanCron
        )
    }

    public static func parseWaitAgentsToolCall(toolName: String, argumentsJson: String = "") -> Int? {
        let lower = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isWaitTool = lower == "wait_agents"
            || lower == "wait_subagents"
            || lower.hasSuffix("__wait_agents")
            || lower.hasSuffix("__wait_subagents")
            || lower.hasSuffix("_wait_agents")
            || lower.hasSuffix("_wait_subagents")
            || lower.hasSuffix("/wait_agents")
            || lower.hasSuffix("/wait_subagents")
        let isOrbitAgent = lower == "orbit_agent"
            || lower.hasSuffix("__orbit_agent")
            || lower.hasSuffix("_orbit_agent")
            || lower.hasSuffix("/orbit_agent")

        guard isWaitTool || isOrbitAgent else { return nil }
        let args = parseJsonObject(argumentsJson)
        if !isWaitTool {
            let action = (args?["action"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            guard action == "wait" || action == "await" else { return nil }
        }
        let ids = (args?["agent_ids"] as? [Any])?.compactMap { element -> String? in
            guard let str = element as? String else { return nil }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } ?? []
        return max(1, ids.count)
    }

    private static func humanizeIdentifier(_ raw: String) -> String {
        let spaced = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .map { ch -> Character in
                (ch == "." || ch == "_" || ch == "-") ? " " : ch
            }
        var text = String(spaced)
        if let regex = camelBoundaryRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1 $2")
        }
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard let first = collapsed.first else { return raw }
        return String(first).uppercased() + collapsed.dropFirst().lowercased()
    }

    private static let shortUpperAcronyms: Set<String> = ["gh", "pr", "ci", "db", "ui", "ai", "os", "ip"]

    private static func formatServerTitle(_ rawServer: String) -> String {
        var text = rawServer
        if let regex = serverPluginPrefixRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }
        let parts = text
            .map { ($0 == "." || $0 == "_" || $0 == "-") ? Character(" ") : $0 }
        let tokens = String(parts).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return rawServer }
        return tokens.map { part in
            if part.count <= 3 && shortUpperAcronyms.contains(part.lowercased()) {
                return part.uppercased()
            }
            guard let first = part.first else { return part }
            return String(first).uppercased() + part.dropFirst()
        }.joined(separator: " ")
    }

    public static func parseGenericToolName(_ rawName: String) -> ParsedGenericToolName {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ParsedGenericToolName(serverName: nil, actionLabel: "tool", displayLabel: "Tool")
        }
        if trimmed.hasPrefix("mcp__") {
            let rest = String(trimmed.dropFirst(5))
            let parts = rest.components(separatedBy: "__").filter { !$0.isEmpty }
            if parts.count >= 2 {
                let serverName = formatServerTitle(parts[0])
                let actionRaw = parts.dropFirst().joined(separator: " ")
                let actionLabel = humanizeIdentifier(actionRaw).lowercased()
                return ParsedGenericToolName(
                    serverName: serverName,
                    actionLabel: actionLabel,
                    displayLabel: "\(serverName): \(actionLabel)"
                )
            }
        }
        if let colonIdx = trimmed.firstIndex(of: ":"),
           colonIdx > trimmed.startIndex,
           trimmed.index(after: colonIdx) < trimmed.endIndex {
            let serverName = formatServerTitle(String(trimmed[..<colonIdx]))
            let actionLabel = humanizeIdentifier(String(trimmed[trimmed.index(after: colonIdx)...])).lowercased()
            return ParsedGenericToolName(
                serverName: serverName,
                actionLabel: actionLabel,
                displayLabel: "\(serverName): \(actionLabel)"
            )
        }
        let humanized = humanizeIdentifier(trimmed)
        return ParsedGenericToolName(
            serverName: nil,
            actionLabel: humanized.lowercased(),
            displayLabel: humanized
        )
    }

    public static func resolvedStageDurationParts(_ milliseconds: Int64) -> (hours: Int, minutes: Int, seconds: Int) {
        let totalSeconds = max(1, Int((Double(max(0, milliseconds)) / 1000.0).rounded()))
        if totalSeconds < 60 {
            return (0, 0, totalSeconds)
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes >= 60 {
            return (minutes / 60, minutes % 60, 0)
        }
        return (0, minutes, seconds)
    }
}

// MARK: - Composer Draft Sync & Clear Convergence Logic

public enum OrbitComposerDraftSyncLogic {
    /// Normalizes line endings and trims outer whitespace/newlines for comparing
    /// a composer draft against a confirmed remote `UserPrompt` or queued prompt.
    public static func normalizedComparableText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns `true` when `draftText` matches a submitted or server-queued prompt and
    /// should be cleared without ever dropping newly typed local user input.
    public static func shouldClearDraftMatchingSubmittedPrompt(
        draftText: String,
        submittedCandidates: [String],
        isNewlyObservedPrompt: Bool,
        isFromRemote: Bool,
        wasLocallyEditedInSession: Bool,
        isRemoteDraftAbsentOnOnlineHost: Bool
    ) -> Bool {
        let normDraft = normalizedComparableText(draftText)
        guard !normDraft.isEmpty else { return false }
        let matches = submittedCandidates.contains { candidate in
            let norm = normalizedComparableText(candidate)
            return !norm.isEmpty && norm == normDraft
        }
        guard matches else { return false }
        if isNewlyObservedPrompt {
            return isFromRemote || !wasLocallyEditedInSession || isRemoteDraftAbsentOnOnlineHost
        }
        // On cold start / revisiting a session with an already-seen prompt, never wipe text
        // actively edited by the user in this app run.
        guard !wasLocallyEditedInSession else { return false }
        return isFromRemote || isRemoteDraftAbsentOnOnlineHost
    }

    /// Returns `true` when a draft absent from an online sync-capable daemon snapshot
    /// should be cleared locally (clears remote-origin or previously-synced drafts while
    /// preserving genuinely local offline drafts).
    public static func shouldClearMissingRemoteDraft(
        isHostOnlineWithDraftSync: Bool,
        isDraftFromRemote: Bool,
        wasPreviouslyInRemoteSnapshot: Bool,
        wasLocallyEditedInSession: Bool
    ) -> Bool {
        guard isHostOnlineWithDraftSync else { return false }
        if wasLocallyEditedInSession && !isDraftFromRemote {
            return false
        }
        return isDraftFromRemote || wasPreviouslyInRemoteSnapshot
    }
}

// MARK: - Inline Code / Math Pill Display & Copy Normalization

public enum OrbitInlineCodeTextLogic {
    public static let attributeKey = NSAttributedString.Key("dev.orbit.inlinePill")
    public static let maxUnbrokenSpanUTF16Length: Int = 24
    private static let nbsp = "\u{00A0}"

    /// Converts ASCII spaces inside short single-line inline code / math spans into non-breaking
    /// spaces so compact tokens like `` `< -2pt` `` or `` `<30 s` `` stay together on one line
    /// instead of stranding an operator at the end of a wrapped line.
    public static func displayText(forInlinePill raw: String) -> String {
        guard raw.contains(" "),
              raw.utf16.count <= maxUnbrokenSpanUTF16Length,
              !raw.contains("\n"),
              !raw.contains("\r"),
              !raw.contains("\t"),
              !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            return raw
        }
        return raw.replacingOccurrences(of: " ", with: nbsp)
    }

    /// Restores non-breaking spaces injected into `.orbitInlinePill` runs back to standard ASCII
    /// spaces (`0x20`) when copying or quoting selected text, leaving regular prose untouched.
    public static func plainTextNormalizingInlinePills(in attributed: NSAttributedString, range: NSRange) -> String {
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: attributed.length))
        guard clamped.length > 0 else { return "" }
        let nsString = attributed.string as NSString
        var hasPillNBSP = false
        attributed.enumerateAttribute(attributeKey, in: clamped, options: []) { value, subRange, stop in
            if value != nil, nsString.substring(with: subRange).contains(nbsp) {
                hasPillNBSP = true
                stop.pointee = true
            }
        }
        guard hasPillNBSP else {
            return nsString.substring(with: clamped)
        }
        var out = ""
        out.reserveCapacity(clamped.length)
        attributed.enumerateAttribute(attributeKey, in: clamped, options: []) { value, subRange, _ in
            let chunk = nsString.substring(with: subRange)
            if value != nil {
                out.append(chunk.replacingOccurrences(of: nbsp, with: " "))
            } else {
                out.append(chunk)
            }
        }
        return out
    }
}

// MARK: - Fast Scroll & Scrollbar Indicator Scrubbing Policy

public enum OrbitScrollScrubLogic {
    /// Defer automatic top history prefetch while vertical speed exceeds this threshold (pt/s).
    public static let highVelocityDeferThresholdPtsPerSec: Double = 1800
    /// Resume/flush a deferred top prefetch once vertical speed slows to or below this threshold (pt/s).
    public static let settleResumeThresholdPtsPerSec: Double = 1000
    /// Trailing settle wait after indicator release or rapid scroll deceleration before prefetching.
    public static let prefetchSettleDelaySeconds: TimeInterval = 0.12
    /// Dwell debounce on RAM-cache-missed row `.task` work (diagrams, thumbnails, async markdown)
    /// so rows skipped during rapid scrollbar scrubbing trigger zero disk/RPC/WebView work.
    public static let rowAsyncMissDebounceNanoseconds: UInt64 = 90_000_000

    /// Returns `true` when the user is dragging UIKit's native scroll indicator thumb rather than
    /// panning scroll content directly (`panGestureRecognizer` stays inactive during indicator scrubs).
    public static func isIndicatorScrubbing(
        isDragging: Bool,
        isTracking: Bool,
        isPhaseInteracting: Bool,
        isPanGestureActive: Bool
    ) -> Bool {
        (isDragging || isTracking || isPhaseInteracting) && !isPanGestureActive
    }

    /// Computes exponentially smoothed vertical scroll speed in `pt/s`, rejecting degenerate frame intervals.
    public static func smoothedSpeedPtsPerSec(
        deltaY: Double,
        deltaTime: TimeInterval,
        previousSpeed: Double
    ) -> Double {
        guard deltaY.isFinite, deltaTime.isFinite, deltaTime > 0 else {
            return max(0, previousSpeed.isFinite ? previousSpeed : 0)
        }
        // Reset momentum after a brief pause (> 180ms between offset samples).
        if deltaTime > 0.18 {
            return min(40_000, abs(deltaY) / deltaTime)
        }
        let clampedDt = max(0.004, deltaTime)
        let instant = min(40_000, abs(deltaY) / clampedDt)
        let prev = max(0, previousSpeed.isFinite ? previousSpeed : 0)
        return prev * 0.4 + instant * 0.6
    }

    /// Defers automatic top history pagination while holding the scrollbar thumb or scrolling fast
    /// so prepends do not fight UIKit's proportional thumb drag mapping.
    public static func shouldDeferTopPrefetch(
        speedPtsPerSec: Double,
        isIndicatorScrubbing: Bool
    ) -> Bool {
        if isIndicatorScrubbing { return true }
        return speedPtsPerSec.isFinite && speedPtsPerSec > highVelocityDeferThresholdPtsPerSec
    }

    /// Returns `true` when a previously deferred top prefetch is safe to execute.
    public static func shouldFlushDeferredTopPrefetch(
        offsetFromTop: Double,
        viewportHeight: Double,
        isPullToRefreshActive: Bool,
        isIndicatorScrubbing: Bool,
        speedPtsPerSec: Double
    ) -> Bool {
        guard !isPullToRefreshActive,
              !isIndicatorScrubbing,
              viewportHeight > 0,
              offsetFromTop.isFinite,
              offsetFromTop >= -2,
              offsetFromTop <= viewportHeight else {
            return false
        }
        return !speedPtsPerSec.isFinite || speedPtsPerSec <= settleResumeThresholdPtsPerSec
    }

    /// Prevents an in-flight prepend anchor restore from writing `contentOffset` against an active
    /// scrollbar indicator thumb drag.
    public static func shouldSkipPrependOffsetWrite(isIndicatorScrubbing: Bool) -> Bool {
        isIndicatorScrubbing
    }
}

// MARK: - Stage Live Activity Wave (Desktop `stage-activity-wave-model.ts` Parity)

public enum OrbitStageActivityBackgroundTaskKind: String, Equatable, Hashable, Sendable {
    case shell
    case wakeup
    case queued
    case timer
}

public struct OrbitStageActivityBackgroundTask: Equatable, Hashable, Sendable {
    public let id: String
    public let kind: OrbitStageActivityBackgroundTaskKind
    public let title: String?
    public let command: String?

    public init(
        id: String,
        kind: OrbitStageActivityBackgroundTaskKind = .shell,
        title: String? = nil,
        command: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.command = command
    }
}

public enum OrbitStageActivityPartKind: String, Equatable, Hashable, Sendable {
    case awaitingSubagents
    case runningSubagents
    case backgroundTasks
    case timers
    case goal
}

public enum OrbitStageActivityTone: String, Equatable, Hashable, Sendable {
    case warning
    case normal
}

public enum OrbitStageActivityPrimarySection: String, Equatable, Hashable, Sendable {
    case subagents
    case tasks
    case goals
}

public struct OrbitStageActivityPart: Equatable, Hashable, Sendable {
    public let kind: OrbitStageActivityPartKind
    public let count: Int
    public let tone: OrbitStageActivityTone

    public init(kind: OrbitStageActivityPartKind, count: Int, tone: OrbitStageActivityTone) {
        self.kind = kind
        self.count = count
        self.tone = tone
    }
}

public struct OrbitStageActivityInput: Equatable, Hashable, Sendable {
    public let runningSubagentsCount: Int
    public let awaitingSubagentsCount: Int
    public let runningBackgroundTasks: [OrbitStageActivityBackgroundTask]
    public let armedTimersCount: Int
    public let hasActiveGoal: Bool
    public let isForegroundRunning: Bool

    public init(
        runningSubagentsCount: Int,
        awaitingSubagentsCount: Int,
        runningBackgroundTasks: [OrbitStageActivityBackgroundTask],
        armedTimersCount: Int,
        hasActiveGoal: Bool,
        isForegroundRunning: Bool = false
    ) {
        self.runningSubagentsCount = runningSubagentsCount
        self.awaitingSubagentsCount = awaitingSubagentsCount
        self.runningBackgroundTasks = runningBackgroundTasks
        self.armedTimersCount = armedTimersCount
        self.hasActiveGoal = hasActiveGoal
        self.isForegroundRunning = isForegroundRunning
    }
}

public struct OrbitStageActivitySummary: Equatable, Hashable, Sendable {
    public let parts: [OrbitStageActivityPart]
    public let secondaryHint: String?
    public let tone: OrbitStageActivityTone
    public let primarySection: OrbitStageActivityPrimarySection

    public init(
        parts: [OrbitStageActivityPart],
        secondaryHint: String?,
        tone: OrbitStageActivityTone,
        primarySection: OrbitStageActivityPrimarySection
    ) {
        self.parts = parts
        self.secondaryHint = secondaryHint
        self.tone = tone
        self.primarySection = primarySection
    }
}

public struct OrbitStageManagedSubagentRecord: Equatable, Hashable, Sendable {
    public let hostId: String
    public let agentId: String
    public let title: String
    public let depth: Int
    public let isArchived: Bool
    public let isAwaitingPermission: Bool
    public let isRunning: Bool
    public let fallbackPrompt: String?

    public init(
        hostId: String,
        agentId: String,
        title: String,
        depth: Int = 1,
        isArchived: Bool = false,
        isAwaitingPermission: Bool = false,
        isRunning: Bool = false,
        fallbackPrompt: String? = nil
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.depth = depth
        self.isArchived = isArchived
        self.isAwaitingPermission = isAwaitingPermission
        self.isRunning = isRunning
        self.fallbackPrompt = fallbackPrompt
    }
}

public struct OrbitStageProviderSubagentRecord: Equatable, Hashable, Sendable {
    public let subagentId: String
    public let title: String
    public let subtitle: String?
    public let isArchived: Bool
    public let isRunning: Bool

    public init(
        subagentId: String,
        title: String,
        subtitle: String? = nil,
        isArchived: Bool = false,
        isRunning: Bool = false
    ) {
        self.subagentId = subagentId
        self.title = title
        self.subtitle = subtitle
        self.isArchived = isArchived
        self.isRunning = isRunning
    }
}

public struct OrbitStageInsightSubagentRecord: Equatable, Hashable, Sendable {
    public let id: String
    public let role: String
    public let childAgentId: String?
    public let providerSubagentId: String?
    public let isRunning: Bool
    public let isCompleted: Bool
    public let isFailed: Bool

    public init(
        id: String,
        role: String,
        childAgentId: String? = nil,
        providerSubagentId: String? = nil,
        isRunning: Bool = false,
        isCompleted: Bool = false,
        isFailed: Bool = false
    ) {
        self.id = id
        self.role = role
        self.childAgentId = childAgentId
        self.providerSubagentId = providerSubagentId
        self.isRunning = isRunning
        self.isCompleted = isCompleted
        self.isFailed = isFailed
    }
}

public enum OrbitStageActiveSubagentTarget: Equatable, Hashable, Sendable {
    case managed(hostId: String, agentId: String, title: String, fallbackPrompt: String?)
    case provider(subagentId: String, title: String, fallbackPrompt: String?)
}

public struct OrbitStageActiveSubagentSummary: Equatable, Hashable, Sendable {
    public let runningCount: Int
    public let awaitingCount: Int
    public let firstActive: OrbitStageActiveSubagentTarget?

    public init(
        runningCount: Int,
        awaitingCount: Int,
        firstActive: OrbitStageActiveSubagentTarget?
    ) {
        self.runningCount = runningCount
        self.awaitingCount = awaitingCount
        self.firstActive = firstActive
    }
}

public struct OrbitStageTimerRecord: Equatable, Hashable, Sendable {
    public let id: String
    public let agentId: String
    public let isArmed: Bool

    public init(id: String, agentId: String, isArmed: Bool) {
        self.id = id
        self.agentId = agentId
        self.isArmed = isArmed
    }
}

public enum OrbitStageActivityWaveLogic {
    public static let maxSecondaryHintChars = 60
    public static let maxSubagentLineageDepth = 8

    private static let genericSubagentTitles: Set<String> = [
        "subagent", "agent", "self", "research", "worker", "peer", "assistant", "helper", "task",
    ]

    private static let englishTimerWordRegex = try? NSRegularExpression(
        pattern: #"\btimers?\b"#,
        options: [.caseInsensitive]
    )
    private static let englishTimerCountRegex = try? NSRegularExpression(
        pattern: #"\b(\d+)\s+timers?\b"#,
        options: [.caseInsensitive]
    )
    private static let chineseTimerCountRegex = try? NSRegularExpression(
        pattern: #"(\d+)\s*个?定时器"#,
        options: []
    )
    private static let japaneseTimerCountRegex = try? NSRegularExpression(
        pattern: #"タイマー\s*(\d+)"#,
        options: []
    )

    /// UniFFI maps both `SessionBackgroundTaskKind::Wakeup` (always prefixed `wakeup:`)
    /// and concrete `SessionBackgroundTaskKind::Timer` entries to `FfiSessionBackgroundTaskKind.wakeup`.
    public static func mapFfiWakeupTaskKind(id: String) -> OrbitStageActivityBackgroundTaskKind {
        id.hasPrefix("wakeup:") ? .wakeup : .timer
    }

    public static func formatConciseTaskHint(_ task: OrbitStageActivityBackgroundTask?) -> String? {
        guard let task else { return nil }
        let titleTrimmed = task.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cmdTrimmed = task.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source = titleTrimmed.isEmpty ? cmdTrimmed : titleTrimmed
        guard !source.isEmpty else { return nil }
        let collapsed = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxSecondaryHintChars {
            return collapsed
        }
        var prefix = String(collapsed.prefix(maxSecondaryHintChars - 1))
        while let last = prefix.last, last.isWhitespace {
            prefix.removeLast()
        }
        return "\(prefix)…"
    }

    public static func isSyntheticTimerWakeupTask(_ task: OrbitStageActivityBackgroundTask) -> Bool {
        guard task.kind == .wakeup else { return false }
        let title = task.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return false }
        if title.contains("定时器") || title.contains("タイマー") {
            return true
        }
        guard let regex = englishTimerWordRegex else { return false }
        let range = NSRange(title.startIndex..<title.endIndex, in: title)
        return regex.firstMatch(in: title, options: [], range: range) != nil
    }

    public static func parseSyntheticTimerWakeupCount(_ task: OrbitStageActivityBackgroundTask) -> Int {
        let title = task.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return 1 }
        let nsRange = NSRange(title.startIndex..<title.endIndex, in: title)
        for regex in [englishTimerCountRegex, chineseTimerCountRegex, japaneseTimerCountRegex] {
            guard let regex,
                  let match = regex.firstMatch(in: title, options: [], range: nsRange),
                  match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: title),
                  let parsed = Int(title[captureRange]),
                  parsed > 0 else {
                continue
            }
            return parsed
        }
        return 1
    }

    /// Exact mirror of Desktop `summarizeStageLiveActivity` (`stage-activity-wave-model.ts`).
    public static func summarize(_ input: OrbitStageActivityInput) -> OrbitStageActivitySummary? {
        let isForegroundRunning = input.isForegroundRunning
        let awaitingSubagents = max(0, input.awaitingSubagentsCount)
        let runningSubagents = isForegroundRunning ? 0 : max(0, input.runningSubagentsCount)
        let bgTasks = isForegroundRunning ? [] : input.runningBackgroundTasks

        var seenConcreteTimerIds = Set<String>()
        var concreteTimerTasks: [OrbitStageActivityBackgroundTask] = []
        var wakeupTimerTasks: [OrbitStageActivityBackgroundTask] = []
        var nonTimerBgTasks: [OrbitStageActivityBackgroundTask] = []

        for task in bgTasks {
            if task.kind == .timer {
                if seenConcreteTimerIds.insert(task.id).inserted {
                    concreteTimerTasks.append(task)
                }
            } else if isSyntheticTimerWakeupTask(task) {
                wakeupTimerTasks.append(task)
            } else {
                nonTimerBgTasks.append(task)
            }
        }

        let bgCount = nonTimerBgTasks.count
        let conditionalTimers = isForegroundRunning ? 0 : max(0, input.armedTimersCount)
        let providerTimerCount = !concreteTimerTasks.isEmpty
            ? concreteTimerTasks.count
            : wakeupTimerTasks.reduce(0) { $0 + parseSyntheticTimerWakeupCount($1) }
        let armedTimers = conditionalTimers + providerTimerCount
        let showGoal = !isForegroundRunning
            && input.hasActiveGoal
            && runningSubagents == 0
            && awaitingSubagents == 0
            && bgCount == 0
            && armedTimers == 0

        var parts: [OrbitStageActivityPart] = []
        if awaitingSubagents > 0 {
            parts.append(OrbitStageActivityPart(kind: .awaitingSubagents, count: awaitingSubagents, tone: .warning))
        }
        if runningSubagents > 0 {
            parts.append(OrbitStageActivityPart(kind: .runningSubagents, count: runningSubagents, tone: .normal))
        }
        if bgCount > 0 {
            parts.append(OrbitStageActivityPart(kind: .backgroundTasks, count: bgCount, tone: .normal))
        }
        if armedTimers > 0 {
            parts.append(OrbitStageActivityPart(kind: .timers, count: armedTimers, tone: .normal))
        }
        if showGoal {
            parts.append(OrbitStageActivityPart(kind: .goal, count: 1, tone: .normal))
        }

        guard !parts.isEmpty else { return nil }

        let soleConcreteTimer: OrbitStageActivityBackgroundTask? =
            (bgCount == 0
                && runningSubagents == 0
                && awaitingSubagents == 0
                && armedTimers == 1
                && concreteTimerTasks.count == 1)
            ? concreteTimerTasks[0]
            : nil
        let secondaryHint: String? =
            (bgCount == 1 && runningSubagents == 0 && awaitingSubagents == 0 && armedTimers == 0)
            ? formatConciseTaskHint(nonTimerBgTasks[0])
            : (soleConcreteTimer != nil ? formatConciseTaskHint(soleConcreteTimer) : nil)

        let primarySection: OrbitStageActivityPrimarySection = {
            if awaitingSubagents > 0 || runningSubagents > 0 {
                return .subagents
            }
            if bgCount > 0 {
                return .tasks
            }
            if conditionalTimers > 0 {
                return .goals
            }
            if !concreteTimerTasks.isEmpty || !wakeupTimerTasks.isEmpty {
                return .tasks
            }
            return .goals
        }()

        return OrbitStageActivitySummary(
            parts: parts,
            secondaryHint: secondaryHint,
            tone: awaitingSubagents > 0 ? .warning : .normal,
            primarySection: primarySection
        )
    }

    private static func normalizeSubagentName(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("@") {
            trimmed.removeFirst()
        }
        let replaced = trimmed.map { ch -> Character in
            if ch == "-" || ch == "_" || ch.isWhitespace { return " " }
            return ch
        }
        return String(replaced).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Deduplicates managed descendants, provider-native subagents, and stage insight entries
    /// following Desktop `resolveSessionSubagents` + `summarizeActiveSubagents`.
    public static func summarizeActiveSubagents(
        managed: [OrbitStageManagedSubagentRecord],
        archivedManagedIds extraArchivedManagedIds: Set<String> = [],
        provider: [OrbitStageProviderSubagentRecord],
        insights: [OrbitStageInsightSubagentRecord],
        parentSettled: Bool
    ) -> OrbitStageActiveSubagentSummary {
        var managedById: [String: OrbitStageManagedSubagentRecord] = [:]
        var managedOrder: [String] = []
        var archivedManagedIds = extraArchivedManagedIds
        for entry in managed {
            if entry.isArchived {
                archivedManagedIds.insert(entry.agentId)
                continue
            }
            if managedById[entry.agentId] == nil {
                managedById[entry.agentId] = entry
                managedOrder.append(entry.agentId)
            }
        }

        var providerById: [String: OrbitStageProviderSubagentRecord] = [:]
        var providerOrder: [String] = []
        for entry in provider {
            if providerById[entry.subagentId] == nil {
                providerById[entry.subagentId] = entry
                providerOrder.append(entry.subagentId)
            }
        }

        // Reserve real ID-bearing calls first and reconcile single unambiguous title-matched launches.
        var managedInsightIdByChildId: [String: String] = [:]
        var claimedCallIds = Set<String>()
        var launchesByTitle: [String: Int?] = [:]
        for (idx, sa) in insights.enumerated() {
            if let childId = sa.childAgentId, !childId.isEmpty {
                if !sa.id.isEmpty { claimedCallIds.insert(sa.id) }
                if managedInsightIdByChildId[childId] == nil || sa.id != childId {
                    managedInsightIdByChildId[childId] = sa.id
                }
            } else if sa.providerSubagentId == nil && (sa.isRunning || sa.isCompleted) {
                let title = normalizeSubagentName(sa.role)
                if !title.isEmpty && !genericSubagentTitles.contains(title) {
                    launchesByTitle[title] = launchesByTitle[title] == nil ? idx : .some(nil)
                }
            }
        }

        var cardsByTitle: [String: String?] = [:]
        for childId in managedOrder {
            guard let entry = managedById[childId], entry.depth <= 1 else { continue }
            if let existingCallId = managedInsightIdByChildId[childId], existingCallId != childId {
                continue
            }
            let title = normalizeSubagentName(entry.title)
            if let maybeIdx = launchesByTitle[title], maybeIdx != nil {
                cardsByTitle[title] = cardsByTitle[title] == nil ? childId : .some(nil)
            }
        }

        var reconciledInsightIndices = Set<Int>()
        for (title, maybeChildId) in cardsByTitle {
            guard let childId = maybeChildId,
                  let maybeIdx = launchesByTitle[title],
                  let launchIdx = maybeIdx else {
                continue
            }
            reconciledInsightIndices.insert(launchIdx)
            let launchId = insights[launchIdx].id
            managedInsightIdByChildId[childId] = launchId
            if !launchId.isEmpty {
                claimedCallIds.insert(launchId)
            }
        }

        var runningCount = 0
        var awaitingCount = 0
        var firstAwaiting: OrbitStageActiveSubagentTarget? = nil
        var firstRunning: OrbitStageActiveSubagentTarget? = nil
        var consumedProviderIds = Set<String>()

        // 1. Managed descendants (priority for direct navigation)
        for childId in managedOrder {
            guard let entry = managedById[childId] else { continue }
            if entry.isAwaitingPermission {
                awaitingCount += 1
                if firstAwaiting == nil {
                    firstAwaiting = .managed(
                        hostId: entry.hostId,
                        agentId: entry.agentId,
                        title: entry.title,
                        fallbackPrompt: entry.fallbackPrompt
                    )
                }
            } else if entry.isRunning {
                runningCount += 1
                if firstRunning == nil {
                    firstRunning = .managed(
                        hostId: entry.hostId,
                        agentId: entry.agentId,
                        title: entry.title,
                        fallbackPrompt: entry.fallbackPrompt
                    )
                }
            }
        }

        // 2. Insights linked to provider subagents or unconsumed standalone insight entries
        for (idx, sa) in insights.enumerated() {
            if reconciledInsightIndices.contains(idx) { continue }
            if let childId = sa.childAgentId, !childId.isEmpty,
               archivedManagedIds.contains(childId) || managedById[childId] != nil {
                continue
            }
            if (sa.childAgentId ?? "").isEmpty,
               (sa.providerSubagentId ?? "").isEmpty,
               !sa.id.isEmpty,
               claimedCallIds.contains(sa.id) {
                continue
            }

            if let providerId = sa.providerSubagentId, !providerId.isEmpty,
               let providerSub = providerById[providerId] {
                consumedProviderIds.insert(providerId)
                guard !providerSub.isArchived else { continue }
                // Failed spawn tool call must not resurrect a stale `running` provider descriptor.
                if sa.isFailed && providerSub.isRunning {
                    continue
                }
                if providerSub.isRunning {
                    runningCount += 1
                    if firstRunning == nil {
                        let resolvedTitle = providerSub.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        firstRunning = .provider(
                            subagentId: providerSub.subagentId,
                            title: resolvedTitle.isEmpty ? sa.role : resolvedTitle,
                            fallbackPrompt: providerSub.subtitle
                        )
                    }
                }
                continue
            }

            let isActiveInsight: Bool = {
                if parentSettled && (sa.providerSubagentId ?? "").isEmpty && sa.isRunning {
                    return false
                }
                return sa.isRunning
            }()
            if isActiveInsight {
                runningCount += 1
            }
        }

        // 3. Unconsumed live provider-native subagents (freshly arrived before stage delta)
        for providerId in providerOrder where !consumedProviderIds.contains(providerId) {
            guard let providerSub = providerById[providerId],
                  !providerSub.isArchived,
                  providerSub.isRunning else {
                continue
            }
            runningCount += 1
            if firstRunning == nil {
                firstRunning = .provider(
                    subagentId: providerSub.subagentId,
                    title: providerSub.title,
                    fallbackPrompt: providerSub.subtitle
                )
            }
        }

        return OrbitStageActiveSubagentSummary(
            runningCount: runningCount,
            awaitingCount: awaitingCount,
            firstActive: firstAwaiting ?? firstRunning
        )
    }

    /// Reconciles authoritative live `hostDetail.conditionalTimers` with optimistic local
    /// cancellations stored on `OrbitIosStore.conditionalTimers` (same-host only).
    public static func reconcileArmedConditionalTimerCount(
        hostDetailTimers: [OrbitStageTimerRecord],
        localStoreTimers: [OrbitStageTimerRecord],
        hasHostDetail: Bool,
        agentId: String
    ) -> Int {
        guard !agentId.isEmpty else { return 0 }
        var seen = Set<String>()
        if hasHostDetail {
            let locallyResolved = Set(localStoreTimers.filter { !$0.isArmed }.map(\.id))
            for timer in hostDetailTimers where timer.agentId == agentId && timer.isArmed {
                if !locallyResolved.contains(timer.id) {
                    seen.insert(timer.id)
                }
            }
            return seen.count
        }
        for timer in localStoreTimers where timer.agentId == agentId && timer.isArmed {
            seen.insert(timer.id)
        }
        return seen.count
    }
}

// MARK: - Crash-Safe Numeric Conversions (No SIGTRAP on NaN / Inf / Overflow)

public enum OrbitNumericSafety {
    private static let maxClampedMsDouble = Double(Int64.max / 2)
    private static let maxClampedUInt64MsDouble = Double(UInt64.max / 2)
    private static let maxInt64SecondsForMs: UInt64 = UInt64(Int64.max / 1000)

    /// Safely converts floating-point seconds (e.g. LLM tool JSON or `Date.timeIntervalSince`)
    /// into clamped `Int64` milliseconds without trapping on `NaN`, `±Inf`, or out-of-range doubles.
    public static func clampedInt64Milliseconds(fromSeconds seconds: Double) -> Int64 {
        guard !seconds.isNaN else { return 0 }
        if seconds.isInfinite {
            return seconds > 0 ? (Int64.max / 2) : -(Int64.max / 2)
        }
        let scaled = (seconds * 1000.0).rounded()
        guard !scaled.isNaN else { return 0 }
        if scaled.isInfinite {
            return scaled > 0 ? (Int64.max / 2) : -(Int64.max / 2)
        }
        if scaled >= maxClampedMsDouble { return Int64.max / 2 }
        if scaled <= -maxClampedMsDouble { return -(Int64.max / 2) }
        return Int64(scaled)
    }

    /// Safely converts non-negative `UInt64` seconds into `Int64` milliseconds without integer multiplication overflow.
    public static func clampedInt64Milliseconds(fromUInt64Seconds seconds: UInt64) -> Int64 {
        let clamped = min(seconds, maxInt64SecondsForMs)
        return Int64(clamped) * 1000
    }

    /// Safely converts a `TimeInterval` (e.g. `Date().timeIntervalSince1970`) into non-negative `UInt64` milliseconds.
    public static func clampedUInt64Milliseconds(fromTimeInterval interval: TimeInterval) -> UInt64 {
        guard !interval.isNaN, interval > 0 else { return 0 }
        if interval.isInfinite { return UInt64.max / 2 }
        let scaled = interval * 1000.0
        guard !scaled.isNaN, scaled > 0 else { return 0 }
        if scaled.isInfinite || scaled >= maxClampedUInt64MsDouble { return UInt64.max / 2 }
        return UInt64(scaled)
    }

    /// Safely converts a delay in seconds into `UInt64` nanoseconds for `Task.sleep(nanoseconds:)`.
    public static func clampedNanoseconds(fromSeconds seconds: TimeInterval, maxSeconds: TimeInterval = 3600) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let bounded = min(seconds, maxSeconds)
        return UInt64((bounded * 1_000_000_000.0).rounded())
    }

    /// Saturating `UInt32` addition that never traps on overflow.
    public static func saturatingAdd(_ lhs: UInt32, _ rhs: UInt32) -> UInt32 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt32.max : sum
    }

    /// Returns a finite, non-negative `CGFloat` width/height, collapsing `NaN`, `±Inf`, or negatives to `0`.
    public static func finiteNonNegative(_ value: Double) -> Double {
        value.isFinite && value > 0 ? value : 0
    }
}

// MARK: - Workspace Conflict Radar Resolution Logic

/// Order-agnostic Single Source of Truth mirroring Rust `compute_active_workspace_conflicts`
/// (`crates/orbit-protocol/src/orchestration.rs`).
public enum OrbitWorkspaceConflictLogic {
    /// Idle decay window (30 minutes) when every peer in the workspace is idle.
    public static let idleDecayMs: Int64 = 30 * 60 * 1000

    public enum EventKind: Equatable, Sendable {
        case conflictWarning
        case conflictResolved
        case boardUpdated
        case other
    }

    public struct EventInput: Equatable, Sendable {
        public let index: Int
        public let seq: UInt64
        public let kind: EventKind
        public let summary: String
        public let filePath: String?
        public let createdAtRfc3339: String

        public init(
            index: Int,
            seq: UInt64,
            kind: EventKind,
            summary: String,
            filePath: String?,
            createdAtRfc3339: String
        ) {
            self.index = index
            self.seq = seq
            self.kind = kind
            self.summary = summary
            self.filePath = filePath
            self.createdAtRfc3339 = createdAtRfc3339
        }
    }

    public static func normalizeConflictFilePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var norm = OrbitPathLogic.normalizePath(trimmed)
        while norm.hasPrefix("./") {
            norm = String(norm.dropFirst(2))
        }
        return norm
    }

    public static func conflictFilePathKey(_ raw: String, caseInsensitive: Bool = false) -> String {
        let norm = normalizeConflictFilePath(raw)
        guard !norm.isEmpty else { return "" }
        let chars = Array(norm)
        let isWindowsAbs = norm.hasPrefix("//") || (chars.count >= 2 && chars[0].isLetter && chars[1] == ":")
        return (caseInsensitive || isWindowsAbs) ? norm.lowercased() : norm
    }

    /// Returns original input indices of active, unresolved conflicts sorted newest-first (`seq` descending).
    public static func activeConflictIndices(
        from inputs: [EventInput],
        boardResetSeq: UInt64 = 0,
        nowMs: Int64? = nil,
        allPeersIdle: Bool = false
    ) -> [Int] {
        guard !inputs.isEmpty else { return [] }

        var effectiveResetSeq = boardResetSeq
        var globalResolvedSeq: UInt64 = 0
        var resolvedByPath: [String: UInt64] = [:]

        for ev in inputs {
            if ev.kind == .boardUpdated,
               ev.summary.hasPrefix("Reset Shared Board"),
               ev.seq > effectiveResetSeq {
                effectiveResetSeq = ev.seq
            }
        }

        for ev in inputs {
            guard ev.seq > effectiveResetSeq, ev.kind == .conflictResolved else { continue }
            let pathKey = ev.filePath
                .map { conflictFilePathKey($0) }
                .flatMap { $0.isEmpty ? nil : $0 }
            if let key = pathKey {
                if ev.seq > (resolvedByPath[key] ?? 0) {
                    resolvedByPath[key] = ev.seq
                }
            } else if ev.seq > globalResolvedSeq {
                globalResolvedSeq = ev.seq
            }
        }

        let cutoffSeq = max(effectiveResetSeq, globalResolvedSeq)
        let idleCutoffMs: Int64? = allPeersIdle ? nowMs.map { max(0, $0 - idleDecayMs) } : nil

        var latestByKey: [String: EventInput] = [:]
        for ev in inputs {
            guard ev.kind == .conflictWarning, ev.seq > cutoffSeq else { continue }
            if let minMs = idleCutoffMs,
               let secs = OrbitDateLogic.parseRfc3339EpochSeconds(ev.createdAtRfc3339) {
                let evMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: secs)
                if evMs < minMs { continue }
            }
            let pathKey = ev.filePath
                .map { conflictFilePathKey($0) }
                .flatMap { $0.isEmpty ? nil : $0 }
            if let key = pathKey, let resolvedSeq = resolvedByPath[key], resolvedSeq > ev.seq {
                continue
            }
            let dedupKey = pathKey ?? "__seq_\(ev.seq)"
            if let existing = latestByKey[dedupKey], existing.seq >= ev.seq {
                continue
            }
            latestByKey[dedupKey] = ev
        }

        return latestByKey.values
            .sorted { $0.seq > $1.seq }
            .map(\.index)
    }
}

// MARK: - Live Activity Anti-Flap Stability Logic

public struct OrbitLiveActivityCandidate: Equatable, Sendable {
    public let hostId: String
    public let agentId: String
    public let isSelected: Bool
    public let isForegroundRunning: Bool
    public let isAwaitingPermission: Bool
    public let hasPendingAsyncWork: Bool
    public let pendingDecisionCount: Int

    public init(
        hostId: String,
        agentId: String,
        isSelected: Bool,
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        hasPendingAsyncWork: Bool,
        pendingDecisionCount: Int
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.isSelected = isSelected
        self.isForegroundRunning = isForegroundRunning
        self.isAwaitingPermission = isAwaitingPermission
        self.hasPendingAsyncWork = hasPendingAsyncWork
        self.pendingDecisionCount = pendingDecisionCount
    }

    public var needsApproval: Bool {
        isAwaitingPermission || pendingDecisionCount > 0
    }

    public var isUrgentlyActive: Bool {
        isForegroundRunning || needsApproval
    }
}

public enum OrbitLiveActivityStabilityLogic {
    /// Hold brief `isRunning: true -> false` inter-turn / subagent-callback gaps before ending a Live Activity
    /// so iOS updates the existing Activity in-place instead of popping a fresh `"Working"` Dynamic Island banner.
    public static let graceEndSeconds: TimeInterval = 3.5

    /// Only bypass the 1s throttle for truly urgent transitions:
    /// disabling Live Activities, starting one from idle, or increasing pending approval count.
    /// Avoid bypassing on rapid `isRunning: true -> false` flickers or sibling swaps.
    public static func shouldBypassThrottle(
        prevWasActive: Bool,
        prevPendingCount: Int,
        nextIsDisabled: Bool,
        nextIsActive: Bool,
        nextPendingCount: Int
    ) -> Bool {
        if nextIsDisabled {
            return true
        }
        if !prevWasActive && nextIsActive {
            return true
        }
        if nextPendingCount > prevPendingCount {
            return true
        }
        return false
    }

    /// Picks a stable priority target for ActivityKit so concurrent subagent/peer runs do not thrash
    /// between sessions on `updatedAt` ties. Keeps tracking the currently displayed session while it
    /// remains foreground-running, awaiting approval, or holding pending async/subagent work unless
    /// another session newly requires human approval.
    public static func selectPriorityCandidate(
        selected: OrbitLiveActivityCandidate?,
        currentlyTracked: OrbitLiveActivityCandidate?,
        otherActiveCandidates: [OrbitLiveActivityCandidate]
    ) -> OrbitLiveActivityCandidate? {
        // 1. Selected session always wins if it needs approval or is actively foreground-running.
        if let selected, selected.isUrgentlyActive {
            return selected
        }
        // 2. Any session awaiting human approval takes priority if the currently tracked session does not need approval.
        if let tracked = currentlyTracked, tracked.needsApproval {
            return tracked
        }
        if let awaitingOther = otherActiveCandidates.first(where: { $0.needsApproval }) {
            return awaitingOther
        }
        // 3. Keep the currently tracked session sticky while it is still running or awaiting async/subagent work.
        if let tracked = currentlyTracked,
           tracked.isForegroundRunning || tracked.hasPendingAsyncWork {
            return tracked
        }
        // 4. Otherwise pick the first other foreground-running session.
        if let runningOther = otherActiveCandidates.first(where: { $0.isForegroundRunning }) {
            return runningOther
        }
        // 5. Fallback to settled tracked session or selected session for graceful teardown.
        return currentlyTracked ?? selected
    }
}

// MARK: - Workspace Navigation, Session Signal & Sidebar Parity Logic

/// Single-source-of-truth workspace navigation, signal priority, effective title,
/// Chrome-style adjacent-tab archive focus, and default-collapsed workspace rules
/// mirroring Desktop `apps/desktop/src/lib/workspace-navigation.ts` (`#182`, `#184`, `#186`, `#194`).
public enum OrbitWorkspaceNavigationLogic {
    /// Priority: awaitingPermission (7) > error (6) > manualUnread (5) > running (4)
    /// > timer (3) > unread (2) > worktree (1) > idle (0).
    public enum SessionSignalKind: Int, Comparable, Equatable, Sendable {
        case idle = 0
        case worktree = 1
        case unread = 2
        case timer = 3
        case running = 4
        case manualUnread = 5
        case error = 6
        case awaitingPermission = 7

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public enum SecondaryLineTone: Equatable, Sendable {
        case `default`
        case warning
        case danger
    }

    public struct SecondaryLineResult: Equatable, Sendable {
        public let text: String?
        public let tone: SecondaryLineTone

        public init(text: String?, tone: SecondaryLineTone) {
            self.text = text
            self.tone = tone
        }
    }

    private static let genericTitles: Set<String> = [
        "new conversation",
        "new session",
        "新会话",
        "新对话",
        "新しい会話",
        "新しいセッション",
    ]

    private static let genericStatusLabels: Set<String> = [
        "",
        "idle",
        "running",
        "working",
        "working…",
        "thinking",
        "thinking…",
        "ready",
        "waiting",
        "stopped",
        "closed",
        "error",
    ]

    public static func normalizeCompactText(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// True when a card represents any child subagent (local, cross-host, or label-tagged).
    public static func isSubagentCard(parentAgentId: String?, sessionTierLabel: String?) -> Bool {
        if let parent = parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !parent.isEmpty {
            return true
        }
        return sessionTierLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "subagent"
    }

    public static func resolveSessionSignal(
        isAwaitingPermission: Bool,
        statusLabel: String,
        attentionLabel: String?,
        isForegroundRunning: Bool,
        isAsyncWorkRunning: Bool,
        isTimerWaiting: Bool,
        isUnread: Bool,
        isWorktree: Bool
    ) -> SessionSignalKind {
        if isAwaitingPermission { return .awaitingPermission }
        if statusLabel == "Error" || attentionLabel == "error" { return .error }
        if isUnread && attentionLabel == "manual_unread" { return .manualUnread }
        if isForegroundRunning || isAsyncWorkRunning { return .running }
        if isTimerWaiting { return .timer }
        if isUnread { return .unread }
        if isWorktree { return .worktree }
        return .idle
    }

    /// Matches Desktop `resolveEffectiveSessionTitle`: semantic title first, then non-generic `@handle`,
    /// never exposing generic harness handles (`@claude`, `@codex`, `@agy`, `@peer_1`) as primary titles.
    public static func resolveEffectiveSessionTitle(
        title: String?,
        handle: String?,
        fallback: String = "New Conversation"
    ) -> String {
        let cleanTitle = normalizeCompactText(title)
        if !cleanTitle.isEmpty {
            return cleanTitle
        }
        let rawHandle = normalizeCompactText(handle)
        let strippedHandle = String(rawHandle.drop(while: { $0 == "@" }))
        if !strippedHandle.isEmpty && !OrbitAgentLogic.isGenericHarnessHandle(strippedHandle) {
            return "@\(strippedHandle)"
        }
        return fallback
    }

    public static func resolveSessionSecondaryLine(
        effectiveTitle: String,
        taskSummary: String?,
        statusLabel: String,
        worktreeBranch: String?,
        signal: SessionSignalKind,
        pendingPermissionTitle: String? = nil,
        waitingApprovalLabel: String,
        runningFallbackLabel: String,
        errorFallbackLabel: String,
        timerFallbackLabel: String,
        remoteHostName: String? = nil
    ) -> SecondaryLineResult {
        let normTitle = normalizeCompactText(effectiveTitle).lowercased()
        let rawSummary = normalizeCompactText(taskSummary)
        let summaryDistinct = !rawSummary.isEmpty
            && rawSummary.lowercased() != normTitle
            && !normTitle.contains(rawSummary.lowercased())

        if signal == .awaitingPermission {
            let permText = normalizeCompactText(pendingPermissionTitle)
            return SecondaryLineResult(
                text: permText.isEmpty ? waitingApprovalLabel : "\(waitingApprovalLabel): \(permText)",
                tone: .warning
            )
        }
        if signal == .error {
            return SecondaryLineResult(
                text: summaryDistinct ? rawSummary : errorFallbackLabel,
                tone: .danger
            )
        }
        if signal == .running {
            let rawStatus = normalizeCompactText(statusLabel)
            if !rawStatus.isEmpty && !genericStatusLabels.contains(rawStatus.lowercased()) {
                return SecondaryLineResult(text: rawStatus, tone: .default)
            }
            if summaryDistinct {
                return SecondaryLineResult(text: rawSummary, tone: .default)
            }
            return SecondaryLineResult(text: runningFallbackLabel, tone: .default)
        }
        if summaryDistinct {
            return SecondaryLineResult(text: rawSummary, tone: .default)
        }
        if signal == .timer {
            return SecondaryLineResult(text: timerFallbackLabel, tone: .default)
        }
        let branch = normalizeCompactText(worktreeBranch)
        let host = normalizeCompactText(remoteHostName)
        if !branch.isEmpty && !host.isEmpty {
            return SecondaryLineResult(text: "\(branch) · \(host)", tone: .default)
        }
        if !branch.isEmpty {
            return SecondaryLineResult(text: branch, tone: .default)
        }
        if !host.isEmpty {
            return SecondaryLineResult(text: host, tone: .default)
        }
        return SecondaryLineResult(text: nil, tone: .default)
    }

    /// Picks which member to enter when tapping a collapsed curated workspace row or switching
    /// to another workspace:
    /// 1. Already-active member if in this workspace
    /// 2. Last-visited member in this workspace if still present
    /// 3. First member needing attention (approval / error) if any
    /// 4. First member in canonical order
    public static func resolveWorkspaceEntryAgentId(
        memberIds: [String],
        lastVisitedId: String?,
        activeAgentId: String?,
        signalsByAgentId: [String: SessionSignalKind] = [:]
    ) -> String? {
        guard !memberIds.isEmpty else { return nil }
        if let active = activeAgentId, memberIds.contains(active) {
            return active
        }
        if let visited = lastVisitedId, memberIds.contains(visited) {
            return visited
        }
        if let urgent = memberIds.first(where: {
            let sig = signalsByAgentId[$0] ?? .idle
            return sig == .awaitingPermission || sig == .error
        }) {
            return urgent
        }
        return memberIds.first
    }

    /// Chrome-style adjacent-tab focus when closing/archiving a workspace member (`#186`).
    /// Returns the next member to focus if the closed tab was active (next neighbor, else previous),
    /// or `nil` if closing a background tab or the last remaining tab.
    public static func resolveNextWorkspaceMemberAfterArchive(
        orderedMemberIds: [String],
        archivedAgentId: String,
        selectedAgentId: String?
    ) -> String? {
        guard selectedAgentId == archivedAgentId,
              let idx = orderedMemberIds.firstIndex(of: archivedAgentId) else {
            return nil
        }
        if idx + 1 < orderedMemberIds.count {
            return orderedMemberIds[idx + 1]
        }
        if idx > 0 {
            return orderedMemberIds[idx - 1]
        }
        return nil
    }

    /// Desktop `#182` parity: curated workspaces default to collapsed single rows.
    /// Inline expansion is opt-in (`expandedWorkspaceIds`), or auto-expanded during search / activeUnread filter.
    public static func isWorkspaceInlineExpanded(
        workspaceId: String,
        expandedWorkspaceIds: Set<String>,
        isSearching: Bool,
        isActiveUnreadFilter: Bool,
        serverIsCollapsed: Bool
    ) -> Bool {
        if isSearching { return true }
        if isActiveUnreadFilter && !serverIsCollapsed { return true }
        return expandedWorkspaceIds.contains(workspaceId)
    }

    public static func soleMemberSubtitle(
        workspaceTitle: String,
        soleMemberTitle: String?
    ) -> String? {
        guard let member = soleMemberTitle else { return nil }
        let cleanMember = normalizeCompactText(member)
        let cleanWs = normalizeCompactText(workspaceTitle)
        guard !cleanMember.isEmpty,
              !genericTitles.contains(cleanMember.lowercased()),
              cleanMember.lowercased() != cleanWs.lowercased() else {
            return nil
        }
        return cleanMember
    }
}

public enum OrbitPlanShelfStepStatus: String, Equatable, Sendable {
    case pending
    case inProgress = "in_progress"
    case completed
    case skipped
    case failed
}

public struct OrbitPlanShelfStepInput: Equatable, Sendable {
    public let id: String
    public let status: OrbitPlanShelfStepStatus
    public let updatedSeq: UInt64

    public init(id: String, status: OrbitPlanShelfStepStatus, updatedSeq: UInt64) {
        self.id = id
        self.status = status
        self.updatedSeq = updatedSeq
    }
}

public struct OrbitPlanShelfEvaluation: Equatable, Sendable {
    public let visible: Bool
    public let done: Int
    public let skipped: Int
    public let total: Int
    public let allSettled: Bool
    public let hasFailed: Bool
    public let hasRunning: Bool
    public let canDismiss: Bool
    public let isFromPreviousTurn: Bool
    public let versionKey: String
}

public enum OrbitPlanShelfLogic {
    public static func evaluate(
        steps: [OrbitPlanShelfStepInput],
        latestTurnAnchorSeq: UInt64?,
        isTurnBusy: Bool,
        dismissedVersionKey: String?,
        observedLiveInSession: Bool
    ) -> OrbitPlanShelfEvaluation {
        let total = steps.count
        guard total > 0 else {
            return OrbitPlanShelfEvaluation(
                visible: false,
                done: 0,
                skipped: 0,
                total: 0,
                allSettled: false,
                hasFailed: false,
                hasRunning: false,
                canDismiss: true,
                isFromPreviousTurn: false,
                versionKey: ""
            )
        }

        var completed = 0
        var skipped = 0
        var hasFailed = false
        var hasInProgress = false
        var latestSeq = steps[0].updatedSeq
        var keyParts: [String] = []
        keyParts.reserveCapacity(total)

        for step in steps {
            if step.updatedSeq > latestSeq {
                latestSeq = step.updatedSeq
            }
            switch step.status {
            case .completed:
                completed += 1
            case .skipped:
                skipped += 1
            case .failed:
                hasFailed = true
            case .inProgress:
                hasInProgress = true
            case .pending:
                break
            }
            keyParts.append("\(step.id):\(step.status.rawValue):\(step.updatedSeq)")
        }

        let done = completed + skipped
        let allSettled = done == total
        let isFromPreviousTurn: Bool
        if let anchor = latestTurnAnchorSeq {
            isFromPreviousTurn = anchor == 0 ? latestSeq > 0 : latestSeq < anchor
        } else {
            isFromPreviousTurn = false
        }
        let canDismiss = allSettled || !isTurnBusy || isFromPreviousTurn
        let versionKey = keyParts.joined(separator: "|")
        // Match Antigravity's per-request checklist lifecycle: any previous-turn plan
        // (settled or unfinished) retires on the next turn, and cold-opening an already
        // stopped historical session stays hidden until observed live.
        let retiredByNextTurn = isFromPreviousTurn
        let historicalColdHidden = !isTurnBusy && !observedLiveInSession
        let keptDismissed =
            (dismissedVersionKey?.isEmpty == false)
            && dismissedVersionKey == versionKey
            && (canDismiss || allSettled)
        let visible = !retiredByNextTurn && !historicalColdHidden && !keptDismissed
        let hasRunning = hasInProgress && isTurnBusy && !isFromPreviousTurn

        return OrbitPlanShelfEvaluation(
            visible: visible,
            done: done,
            skipped: skipped,
            total: total,
            allSettled: allSettled,
            hasFailed: hasFailed,
            hasRunning: hasRunning,
            canDismiss: canDismiss,
            isFromPreviousTurn: isFromPreviousTurn,
            versionKey: versionKey
        )
    }
}

// MARK: - Usage & Quotas Projection Logic (Multi-Account Deterministic Ordering)

public enum OrbitQuotaProbeStatusKind: String, Equatable, Hashable, Sendable {
    case ready
    case unauthenticated
    case unsupportedAuth = "unsupported_auth"
    case error
}

public enum OrbitQuotaErrorCategory: String, Equatable, Hashable, Sendable {
    case authExpired = "auth_expired"
    case rateLimited = "rate_limited"
    case timeout
    case busy
    case unavailable
    case generic
}

public enum OrbitQuotaWindowKind: String, Equatable, Hashable, Sendable {
    case fiveHour = "five_hour"
    case weekly
    case weeklyOpus = "weekly_opus"
    case rateLimit = "rate_limit"
    case custom
}

public enum OrbitUsageBreakdownKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case provider
    case model
    case project
}

public struct OrbitQuotaWindowInput: Equatable, Hashable, Sendable {
    public let label: String
    public let usedPercent: Double
    public let resetsAtRfc3339: String?
    public let unknown: Bool

    public init(label: String, usedPercent: Double, resetsAtRfc3339: String?, unknown: Bool) {
        self.label = label
        self.usedPercent = usedPercent
        self.resetsAtRfc3339 = resetsAtRfc3339
        self.unknown = unknown
    }
}

public struct OrbitQuotaSnapshotInput: Equatable, Hashable, Sendable {
    public let providerSlug: String
    public let providerLabel: String
    public let status: OrbitQuotaProbeStatusKind?
    public let accountSlotId: String?
    public let accountLabel: String?
    public let windows: [OrbitQuotaWindowInput]
    public let creditsRemaining: Double?
    public let error: String?

    public init(
        providerSlug: String,
        providerLabel: String,
        status: OrbitQuotaProbeStatusKind?,
        accountSlotId: String?,
        accountLabel: String?,
        windows: [OrbitQuotaWindowInput],
        creditsRemaining: Double?,
        error: String?
    ) {
        self.providerSlug = providerSlug
        self.providerLabel = providerLabel
        self.status = status
        self.accountSlotId = accountSlotId
        self.accountLabel = accountLabel
        self.windows = windows
        self.creditsRemaining = creditsRemaining
        self.error = error
    }
}

public struct OrbitQuotaForecastInput: Equatable, Hashable, Sendable {
    public let providerSlug: String
    public let accountSlotId: String?
    public let windowLabel: String
    public let burnRatePctPerHour: Double
    public let estimatedDepletionSecs: UInt64?
    public let likelyToExhaustBeforeReset: Bool

    public init(
        providerSlug: String,
        accountSlotId: String?,
        windowLabel: String,
        burnRatePctPerHour: Double,
        estimatedDepletionSecs: UInt64?,
        likelyToExhaustBeforeReset: Bool
    ) {
        self.providerSlug = providerSlug
        self.accountSlotId = accountSlotId
        self.windowLabel = windowLabel
        self.burnRatePctPerHour = burnRatePctPerHour
        self.estimatedDepletionSecs = estimatedDepletionSecs
        self.likelyToExhaustBeforeReset = likelyToExhaustBeforeReset
    }
}

public struct OrbitUsageModelInput: Equatable, Hashable, Sendable {
    public let providerSlug: String
    public let model: String
    public let totalTokens: UInt64
    public let costUsd: Double
    public let turns: UInt32

    public init(providerSlug: String, model: String, totalTokens: UInt64, costUsd: Double, turns: UInt32) {
        self.providerSlug = providerSlug
        self.model = model
        self.totalTokens = totalTokens
        self.costUsd = costUsd
        self.turns = turns
    }
}

public struct OrbitUsageProjectInput: Equatable, Hashable, Sendable {
    public let workspaceCwd: String
    public let totalTokens: UInt64
    public let costUsd: Double
    public let turns: UInt32

    public init(workspaceCwd: String, totalTokens: UInt64, costUsd: Double, turns: UInt32) {
        self.workspaceCwd = workspaceCwd
        self.totalTokens = totalTokens
        self.costUsd = costUsd
        self.turns = turns
    }
}

public struct OrbitUsageDailyInput: Equatable, Hashable, Sendable {
    public let costUsd: Double
    public let turns: UInt32

    public init(costUsd: Double, turns: UInt32) {
        self.costUsd = costUsd
        self.turns = turns
    }
}

public struct OrbitQuotaWindowProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let rawLabel: String
    public let kind: OrbitQuotaWindowKind
    public let fallbackLabel: String
    public let resetsAtRfc3339: String?
    public let paceDurationText: String?
    public let paceLikelyExhaust: Bool
    public let isUnknown: Bool
    public let remainingPercent: Double
    public let remainingPercentRounded: Int
}

public struct OrbitQuotaWindowGroupProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let groupHeading: String?
    public let windows: [OrbitQuotaWindowProjection]
}

public struct OrbitProviderQuotaProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let providerSlug: String
    public let providerLabel: String
    public let normalizedSlotId: String
    public let showSlotBadge: Bool
    public let isDefaultSlot: Bool
    public let slotBadgeText: String
    public let accountLabel: String?
    public let creditsText: String?
    public let windowGroups: [OrbitQuotaWindowGroupProjection]
}

public struct OrbitQuotaErrorProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let providerSlug: String
    public let providerLabel: String
    public let normalizedSlotId: String
    public let showSlotBadge: Bool
    public let isDefaultSlot: Bool
    public let slotBadgeText: String
    public let accountLabel: String?
    public let errorCategory: OrbitQuotaErrorCategory
}

public struct OrbitPartitionedQuotasProjection: Equatable, Hashable, Sendable {
    public let active: [OrbitProviderQuotaProjection]
    public let errors: [OrbitQuotaErrorProjection]
    public let inactiveCount: Int
}

public struct OrbitSpendOverviewProjection: Equatable, Hashable, Sendable {
    public let totalCostText: String
    public let perActiveDayText: String?
    public let cacheSavingsText: String?
    public let totalTokensCompact: String
    public let totalTurns: UInt32
    public let hasActivity: Bool
}

public struct OrbitUsageBreakdownRowProjection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let providerSlug: String?
    public let valueText: String
    public let compactTokens: String
    public let turns: UInt32
    public let shareText: String
    public let barFraction: Double
}

public enum OrbitUsageQuotasLogic {
    public static func formatProviderLabel(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude_code", "claude": return "Claude Code"
        case "codex": return "Codex"
        case "antigravity", "agy": return "Antigravity"
        case "gemini_cli", "gemini": return "Gemini CLI"
        case "open_code", "opencode": return "OpenCode"
        case "cursor_agent", "cursor": return "Cursor Agent"
        case "copilot": return "Copilot"
        case "goose": return "Goose"
        case "pi": return "Pi"
        case "kimi": return "Kimi"
        case "cline": return "Cline"
        case "mistral_vibe": return "Mistral Vibe"
        case "augment": return "Augment"
        case "acp": return "ACP"
        default:
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Provider" : trimmed
        }
    }

    public static func formatUsd(_ amount: Double) -> String {
        guard amount.isFinite, amount > 0 else { return "$0.00" }
        if amount < 0.01 {
            return String(format: "$%.4f", amount)
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        if let formatted = formatter.string(from: NSNumber(value: amount)) {
            return "$\(formatted)"
        }
        return String(format: "$%.2f", amount)
    }

    public static func formatTokenCompact(_ count: UInt64) -> String {
        if count >= 1_000_000_000 {
            return String(format: "%.2fB", Double(count) / 1_000_000_000.0)
        }
        if count >= 1_000_000 {
            return String(format: "%.2fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    public static func formatCompactDuration(secs: UInt64) -> String {
        if secs == 0 { return "<1m" }
        let mins = max(1, Int((Double(secs) / 60.0).rounded()))
        if mins < 60 { return "\(mins)m" }
        let hours = mins / 60
        let remMins = mins % 60
        if hours < 24 {
            return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
    }

    public static func normalizeSlotId(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "default" {
            return ""
        }
        return trimmed
    }

    public static func providerRank(_ slug: String) -> Int {
        switch slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "antigravity", "agy": return 0
        case "codex": return 1
        case "claude_code", "claude": return 2
        case "pi": return 3
        default: return 4
        }
    }

    private static func slotSortTuple(_ normalizedSlotId: String) -> (Int, UInt64, String) {
        if normalizedSlotId.isEmpty {
            return (0, 0, "")
        }
        if normalizedSlotId.hasPrefix("slot_"),
           let num = UInt64(normalizedSlotId.dropFirst(5)) {
            return (1, num, normalizedSlotId)
        }
        return (2, 0, normalizedSlotId)
    }

    private static func compareCanonical(_ lhs: OrbitQuotaSnapshotInput, _ rhs: OrbitQuotaSnapshotInput) -> Bool {
        let lr = providerRank(lhs.providerSlug)
        let rr = providerRank(rhs.providerSlug)
        if lr != rr { return lr < rr }
        let lp = lhs.providerSlug.lowercased()
        let rp = rhs.providerSlug.lowercased()
        if lp != rp { return lp < rp }
        let ls = slotSortTuple(normalizeSlotId(lhs.accountSlotId))
        let rs = slotSortTuple(normalizeSlotId(rhs.accountSlotId))
        if ls.0 != rs.0 { return ls.0 < rs.0 }
        if ls.1 != rs.1 { return ls.1 < rs.1 }
        if ls.2 != rs.2 { return ls.2 < rs.2 }
        let ll = (lhs.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rl = (rhs.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ll < rl
    }

    public static func resolveStatus(_ q: OrbitQuotaSnapshotInput) -> OrbitQuotaProbeStatusKind {
        if let explicit = q.status {
            return explicit
        }
        let trimmedErr = (q.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedErr.isEmpty && (!q.windows.isEmpty || q.creditsRemaining != nil) {
            return .ready
        }
        if !trimmedErr.isEmpty {
            let lower = trimmedErr.lowercased()
            if lower.contains("api key") || lower.contains("no subscription") || lower.contains("adc") {
                return .unsupportedAuth
            }
            if lower.contains("not found")
                || lower.contains("not signed in")
                || lower.contains("not logged in")
                || lower.contains("unauthenticated")
                || lower.contains("missing")
                || lower.contains("no stored token")
                || lower.contains("please sign in")
            {
                return .unauthenticated
            }
            return .error
        }
        return .ready
    }

    public static func resolveErrorCategory(_ rawError: String?) -> OrbitQuotaErrorCategory {
        let lower = (rawError ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("401")
            || lower.contains("403")
            || lower.contains("unauthorized")
            || lower.contains("invalid_grant")
            || lower.contains("revoked")
            || lower.contains("expired")
        {
            return .authExpired
        }
        if lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests") {
            return .rateLimited
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return .timeout
        }
        if lower.contains("already in progress") {
            return .busy
        }
        if lower.contains("http 5")
            || lower.contains("network")
            || lower.contains("dns")
            || lower.contains("connect")
            || lower.contains("error sending request")
            || lower.contains("failed to send")
        {
            return .unavailable
        }
        return .generic
    }

    private static func isRedundantPrefix(provider: String, prefixLower: String) -> Bool {
        switch provider.lowercased() {
        case "codex":
            return prefixLower == "codex"
        case "claude_code", "claude":
            return prefixLower == "claude" || prefixLower == "claude code" || prefixLower == "claude_code"
        case "antigravity", "agy":
            return prefixLower == "antigravity" || prefixLower == "agy"
        case "gemini_cli":
            return prefixLower == "gemini cli" || prefixLower == "gemini_cli"
        default:
            return false
        }
    }

    private static func stripSuffixInsensitive(_ text: String, _ suffix: String) -> String {
        guard text.count >= suffix.count else { return text }
        if text.lowercased().hasSuffix(suffix) {
            return String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func classifyWindowKind(_ cleanedLower: String) -> OrbitQuotaWindowKind {
        switch cleanedLower {
        case "five hour", "five-hour", "5-hour", "5 hour", "5h", "5-h", "five hour limit", "5-hour limit":
            return .fiveHour
        case "weekly", "7-day", "7 day", "7d", "seven day", "weekly limit":
            return .weekly
        case "weekly opus", "7-day opus", "seven day opus", "opus weekly", "opus weekly limit":
            return .weeklyOpus
        case "rate", "rate limit":
            return .rateLimit
        default:
            return .custom
        }
    }

    private static func windowKindRank(_ kind: OrbitQuotaWindowKind) -> Int {
        switch kind {
        case .fiveHour: return 0
        case .weekly: return 1
        case .weeklyOpus: return 2
        case .rateLimit: return 3
        case .custom: return 4
        }
    }

    private static func groupHeadingRank(_ heading: String?) -> Int {
        switch heading {
        case "Gemini Models": return 0
        case "Claude & GPT Models": return 1
        default: return 100
        }
    }

    private struct ParsedWindow {
        let rawLabel: String
        let groupHeading: String?
        let kind: OrbitQuotaWindowKind
        let fallbackLabel: String
        let originalIdx: Int
        let window: OrbitQuotaWindowInput
    }

    private static func parseWindow(provider: String, window: OrbitQuotaWindowInput, idx: Int) -> ParsedWindow {
        let trimmed = window.label.trimmingCharacters(in: .whitespacesAndNewlines)
        var rawPrefix: String? = nil
        var rawRest = trimmed
        if let sepRange = trimmed.range(of: "·") {
            let left = trimmed[..<sepRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let right = trimmed[sepRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty && !right.isEmpty {
                rawPrefix = left
                rawRest = right
            }
        }
        var groupHeading: String? = nil
        if let prefix = rawPrefix {
            let lower = prefix.lowercased()
            if !isRedundantPrefix(provider: provider, prefixLower: lower) {
                groupHeading = lower == "claude and gpt models" ? "Claude & GPT Models" : prefix
            }
        }
        var cleaned = stripSuffixInsensitive(rawRest, " limit remaining")
        cleaned = stripSuffixInsensitive(cleaned, " remaining")
        let withoutWindow = stripSuffixInsensitive(cleaned, " window")
        if !withoutWindow.isEmpty {
            cleaned = withoutWindow
        }
        let kind = classifyWindowKind(cleaned.lowercased())
        let fallback = !cleaned.isEmpty ? cleaned : (!rawRest.isEmpty ? rawRest : window.label)
        return ParsedWindow(
            rawLabel: window.label,
            groupHeading: groupHeading,
            kind: kind,
            fallbackLabel: fallback,
            originalIdx: idx,
            window: window
        )
    }

    public static func projectQuotas(
        _ rawQuotas: [OrbitQuotaSnapshotInput],
        forecasts: [OrbitQuotaForecastInput]
    ) -> OrbitPartitionedQuotasProjection {
        var deduped: [OrbitQuotaSnapshotInput] = []
        var indexByKey: [String: Int] = [:]
        for q in rawQuotas {
            let normSlot = normalizeSlotId(q.accountSlotId)
            let key = "\(q.providerSlug.lowercased())::\(normSlot)"
            if let existingIdx = indexByKey[key] {
                deduped[existingIdx] = q
            } else {
                indexByKey[key] = deduped.count
                deduped.append(q)
            }
        }

        var activeRaw: [OrbitQuotaSnapshotInput] = []
        var errorRaw: [OrbitQuotaSnapshotInput] = []
        var inactiveCount = 0

        for q in deduped {
            switch resolveStatus(q) {
            case .ready:
                if !q.windows.isEmpty || q.creditsRemaining != nil {
                    activeRaw.append(q)
                } else {
                    inactiveCount += 1
                }
            case .error:
                errorRaw.append(q)
            case .unauthenticated, .unsupportedAuth:
                inactiveCount += 1
            }
        }

        activeRaw.sort(by: compareCanonical)
        errorRaw.sort(by: compareCanonical)

        var visibleCountByProvider: [String: Int] = [:]
        for q in activeRaw {
            let p = q.providerSlug.lowercased()
            visibleCountByProvider[p, default: 0] += 1
        }
        for q in errorRaw {
            let p = q.providerSlug.lowercased()
            visibleCountByProvider[p, default: 0] += 1
        }

        var forecastMap: [String: OrbitQuotaForecastInput] = [:]
        for fc in forecasts {
            let normSlot = normalizeSlotId(fc.accountSlotId)
            let p = fc.providerSlug.lowercased()
            forecastMap["\(p)::\(normSlot)::\(fc.windowLabel)"] = fc
            if !normSlot.isEmpty {
                let fallbackKey = "\(p)::::\(fc.windowLabel)"
                if forecastMap[fallbackKey] == nil {
                    forecastMap[fallbackKey] = fc
                }
            }
        }

        let active: [OrbitProviderQuotaProjection] = activeRaw.map { q in
            let normSlot = normalizeSlotId(q.accountSlotId)
            let slotKey = normSlot.isEmpty ? "default" : normSlot
            let pKey = q.providerSlug.lowercased()
            let multiAccount = (visibleCountByProvider[pKey] ?? 0) >= 2
            let acctLabel = q.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let creditsText: String? = q.creditsRemaining.flatMap { c in
                c.isFinite ? formatUsd(c) : nil
            }

            var groupedOrder: [String?] = []
            var groupedItems: [String: [ParsedWindow]] = [:]
            for (idx, w) in q.windows.enumerated() {
                let parsed = parseWindow(provider: pKey, window: w, idx: idx)
                let mapKey = parsed.groupHeading ?? "__default__"
                if groupedItems[mapKey] == nil {
                    groupedOrder.append(parsed.groupHeading)
                }
                groupedItems[mapKey, default: []].append(parsed)
            }

            let sortedGroups = groupedOrder.enumerated().sorted { lhs, rhs in
                let lr = groupHeadingRank(lhs.element)
                let rr = groupHeadingRank(rhs.element)
                if lr != rr { return lr < rr }
                return lhs.offset < rhs.offset
            }.map { $0.element }

            let windowGroups: [OrbitQuotaWindowGroupProjection] = sortedGroups.map { heading in
                let mapKey = heading ?? "__default__"
                let sortedWindows = (groupedItems[mapKey] ?? []).sorted { lhs, rhs in
                    let lr = windowKindRank(lhs.kind)
                    let rr = windowKindRank(rhs.kind)
                    if lr != rr { return lr < rr }
                    return lhs.originalIdx < rhs.originalIdx
                }
                let projectedWins: [OrbitQuotaWindowProjection] = sortedWindows.enumerated().map { wIdx, parsed in
                    let w = parsed.window
                    let isUnknown = w.unknown || !w.usedPercent.isFinite
                    let remaining = isUnknown ? 0.0 : min(100.0, max(0.0, 100.0 - w.usedPercent))
                    let rounded = Int(remaining.rounded())
                    let fc = forecastMap["\(pKey)::\(normSlot)::\(parsed.rawLabel)"]
                        ?? forecastMap["\(pKey)::::\(parsed.rawLabel)"]
                    let hasPace = !isUnknown
                        && fc != nil
                        && fc?.estimatedDepletionSecs != nil
                        && (fc?.burnRatePctPerHour ?? 0.0) > 0.01
                    let paceDuration = hasPace ? fc?.estimatedDepletionSecs.map { formatCompactDuration(secs: $0) } : nil
                    return OrbitQuotaWindowProjection(
                        id: "qw::\(pKey)::\(slotKey)::\(parsed.rawLabel)::\(wIdx)",
                        rawLabel: parsed.rawLabel,
                        kind: parsed.kind,
                        fallbackLabel: parsed.fallbackLabel,
                        resetsAtRfc3339: w.resetsAtRfc3339,
                        paceDurationText: paceDuration,
                        paceLikelyExhaust: hasPace && (fc?.likelyToExhaustBeforeReset ?? false),
                        isUnknown: isUnknown,
                        remainingPercent: remaining,
                        remainingPercentRounded: rounded
                    )
                }
                return OrbitQuotaWindowGroupProjection(
                    id: "qg::\(pKey)::\(slotKey)::\(mapKey)",
                    groupHeading: heading,
                    windows: projectedWins
                )
            }

            return OrbitProviderQuotaProjection(
                id: "pq::\(pKey)::\(slotKey)",
                providerSlug: q.providerSlug,
                providerLabel: q.providerLabel.isEmpty ? formatProviderLabel(q.providerSlug) : q.providerLabel,
                normalizedSlotId: normSlot,
                showSlotBadge: multiAccount,
                isDefaultSlot: normSlot.isEmpty,
                slotBadgeText: normSlot,
                accountLabel: acctLabel?.isEmpty == false ? acctLabel : nil,
                creditsText: creditsText,
                windowGroups: windowGroups
            )
        }

        let errors: [OrbitQuotaErrorProjection] = errorRaw.map { q in
            let normSlot = normalizeSlotId(q.accountSlotId)
            let slotKey = normSlot.isEmpty ? "default" : normSlot
            let pKey = q.providerSlug.lowercased()
            let multiAccount = (visibleCountByProvider[pKey] ?? 0) >= 2
            let acctLabel = q.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            return OrbitQuotaErrorProjection(
                id: "pe::\(pKey)::\(slotKey)",
                providerSlug: q.providerSlug,
                providerLabel: q.providerLabel.isEmpty ? formatProviderLabel(q.providerSlug) : q.providerLabel,
                normalizedSlotId: normSlot,
                showSlotBadge: multiAccount,
                isDefaultSlot: normSlot.isEmpty,
                slotBadgeText: normSlot,
                accountLabel: acctLabel?.isEmpty == false ? acctLabel : nil,
                errorCategory: resolveErrorCategory(q.error)
            )
        }

        return OrbitPartitionedQuotasProjection(
            active: active,
            errors: errors,
            inactiveCount: inactiveCount
        )
    }

    public static func buildSpendOverview(
        totalCostUsd: Double,
        totalCacheSavingsUsd: Double,
        totalTokens: UInt64,
        totalTurns: UInt32,
        daily: [OrbitUsageDailyInput],
        selectedDays: UInt32,
        hasBreakdownItems: Bool
    ) -> OrbitSpendOverviewProjection {
        let activeDays = daily.filter { $0.turns > 0 || $0.costUsd > 0 }.count
        let divisor = max(1, activeDays > 0 ? activeDays : Int(selectedDays))
        let hasPositiveCost = totalCostUsd.isFinite && totalCostUsd > 0
        let hasCacheSavings = totalCacheSavingsUsd.isFinite && totalCacheSavingsUsd >= 0.01
        return OrbitSpendOverviewProjection(
            totalCostText: formatUsd(totalCostUsd),
            perActiveDayText: hasPositiveCost ? formatUsd(totalCostUsd / Double(divisor)) : nil,
            cacheSavingsText: hasCacheSavings ? formatUsd(totalCacheSavingsUsd) : nil,
            totalTokensCompact: formatTokenCompact(totalTokens),
            totalTurns: totalTurns,
            hasActivity: hasPositiveCost || totalTokens > 0 || totalTurns > 0 || hasBreakdownItems
        )
    }

    public static func buildBreakdownRows(
        models: [OrbitUsageModelInput],
        projects: [OrbitUsageProjectInput],
        view: OrbitUsageBreakdownKind
    ) -> [OrbitUsageBreakdownRowProjection] {
        struct Acc {
            let id: String
            let label: String
            let providerSlug: String?
            var cost: Double
            var tokens: UInt64
            var turns: UInt32
        }

        var rows: [Acc] = []
        switch view {
        case .project:
            rows = projects.map { p in
                let base = OrbitPathLogic.basename(p.workspaceCwd)
                let name = base.isEmpty ? p.workspaceCwd : base
                return Acc(
                    id: "proj::\(p.workspaceCwd)",
                    label: name,
                    providerSlug: nil,
                    cost: p.costUsd,
                    tokens: p.totalTokens,
                    turns: p.turns
                )
            }
        case .model:
            rows = models.map { m in
                Acc(
                    id: "model::\(m.providerSlug)::\(m.model)",
                    label: m.model,
                    providerSlug: m.providerSlug,
                    cost: m.costUsd,
                    tokens: m.totalTokens,
                    turns: m.turns
                )
            }
        case .provider:
            var idxByProv: [String: Int] = [:]
            for m in models {
                let key = m.providerSlug.lowercased()
                if let idx = idxByProv[key] {
                    rows[idx].cost += m.costUsd
                    rows[idx].tokens = rows[idx].tokens &+ m.totalTokens
                    rows[idx].turns = rows[idx].turns &+ m.turns
                } else {
                    idxByProv[key] = rows.count
                    rows.append(
                        Acc(
                            id: "prov::\(key)",
                            label: formatProviderLabel(m.providerSlug),
                            providerSlug: m.providerSlug,
                            cost: m.costUsd,
                            tokens: m.totalTokens,
                            turns: m.turns
                        )
                    )
                }
            }
        }

        let costSum = rows.reduce(0.0) { $0 + $1.cost }
        let tokenSum = rows.reduce(0.0) { $0 + Double($1.tokens) }
        let useCost = costSum > 0
        rows.sort { lhs, rhs in
            let lm = useCost ? lhs.cost : Double(lhs.tokens)
            let rm = useCost ? rhs.cost : Double(rhs.tokens)
            if lm != rm { return lm > rm }
            return lhs.label < rhs.label
        }

        let totalMetric = useCost ? costSum : tokenSum
        let peakMetric = rows.first.map { useCost ? $0.cost : Double($0.tokens) } ?? 0.0

        return rows.map { row in
            let rowMetric = useCost ? row.cost : Double(row.tokens)
            let ratio = totalMetric > 0 ? rowMetric / totalMetric : 0.0
            let shareText: String = {
                if !ratio.isFinite || ratio <= 0 { return "0%" }
                if ratio * 100.0 < 1.0 { return "<1%" }
                return "\(Int((ratio * 100.0).rounded()))%"
            }()
            let barFraction = peakMetric > 0 ? min(1.0, max(0.0, rowMetric / peakMetric)) : 0.0
            return OrbitUsageBreakdownRowProjection(
                id: row.id,
                label: row.label,
                providerSlug: row.providerSlug,
                valueText: useCost ? formatUsd(row.cost) : formatTokenCompact(row.tokens),
                compactTokens: formatTokenCompact(row.tokens),
                turns: row.turns,
                shareText: shareText,
                barFraction: barFraction
            )
        }
    }
}

// MARK: - Archived Sessions Time Bucketing & Scoped Filtering Logic

public enum OrbitArchivedTimeBucket: String, CaseIterable, Equatable, Hashable, Sendable {
    case today
    case thisWeek = "this_week"
    case earlier
}

public struct OrbitArchivedSessionInput: Equatable, Sendable {
    public let id: String
    public let hostId: String
    public let hostCompactLabel: String
    public let hostDisplayName: String
    public let hostname: String
    public let agentId: String
    public let title: String
    public let cwd: String
    public let handle: String?
    public let model: String?
    public let providerLabel: String
    public let timestampRfc3339: String

    public init(
        id: String,
        hostId: String,
        hostCompactLabel: String,
        hostDisplayName: String,
        hostname: String,
        agentId: String,
        title: String,
        cwd: String,
        handle: String? = nil,
        model: String? = nil,
        providerLabel: String,
        timestampRfc3339: String
    ) {
        self.id = id
        self.hostId = hostId
        self.hostCompactLabel = hostCompactLabel
        self.hostDisplayName = hostDisplayName
        self.hostname = hostname
        self.agentId = agentId
        self.title = title
        self.cwd = cwd
        self.handle = handle
        self.model = model
        self.providerLabel = providerLabel
        self.timestampRfc3339 = timestampRfc3339
    }
}

public struct OrbitArchivedBucketSection: Equatable, Identifiable, Sendable {
    public let bucket: OrbitArchivedTimeBucket
    public let ids: [String]
    public var id: String { bucket.rawValue }

    public init(bucket: OrbitArchivedTimeBucket, ids: [String]) {
        self.bucket = bucket
        self.ids = ids
    }
}

public struct OrbitArchivedSessionsProjection: Equatable, Sendable {
    public let totalCount: Int
    public let filteredCount: Int
    public let effectiveHostFilterId: String
    public let effectiveProjectFilter: String
    public let projectOptions: [String]
    public let filteredIds: [String]
    public let sections: [OrbitArchivedBucketSection]
}

public enum OrbitArchivedSessionsLogic {
    /// Classifies an epoch timestamp into Today / This Week (last 7 calendar days) / Earlier,
    /// matching Desktop `archived-section.tsx` and HarmonyOS `OrbitArchivedSessionsModel.ets`.
    public static func classifyTimeBucket(
        epochSeconds: TimeInterval?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> OrbitArchivedTimeBucket {
        guard let epochSeconds, epochSeconds.isFinite, epochSeconds > 0 else {
            return .earlier
        }
        let todayStart = calendar.startOfDay(for: now)
        let targetDate = Date(timeIntervalSince1970: epochSeconds)
        if targetDate >= todayStart {
            return .today
        }
        if let weekStart = calendar.date(byAdding: .day, value: -6, to: todayStart),
           targetDate >= weekStart {
            return .thisWeek
        }
        return .earlier
    }

    public static func project(
        items: [OrbitArchivedSessionInput],
        query: String,
        hostFilterId: String,
        projectFilter: String,
        validHostIds: Set<String>? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> OrbitArchivedSessionsProjection {
        let trimmedHost = hostFilterId.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost: String = {
            guard !trimmedHost.isEmpty else { return "" }
            if let validHostIds, !validHostIds.contains(trimmedHost) {
                return ""
            }
            return trimmedHost
        }()
        let trimmedProject = projectFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var projectSet: Set<String> = []
        var scoped: [(item: OrbitArchivedSessionInput, folder: String)] = []
        scoped.reserveCapacity(items.count)

        for item in items {
            if !effectiveHost.isEmpty && item.hostId != effectiveHost {
                continue
            }
            let folder = OrbitPathLogic.basename(item.cwd).trimmingCharacters(in: .whitespacesAndNewlines)
            if !folder.isEmpty {
                projectSet.insert(folder)
            }
            scoped.append((item, folder))
        }

        let projectOptions = projectSet.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let effectiveProject = (!trimmedProject.isEmpty && projectSet.contains(trimmedProject))
            ? trimmedProject
            : ""

        var filteredIds: [String] = []
        var todayIds: [String] = []
        var weekIds: [String] = []
        var earlierIds: [String] = []

        for entry in scoped {
            if !effectiveProject.isEmpty && entry.folder != effectiveProject {
                continue
            }
            let item = entry.item
            if !needle.isEmpty {
                let matched = item.title.lowercased().contains(needle)
                    || item.cwd.lowercased().contains(needle)
                    || entry.folder.lowercased().contains(needle)
                    || (item.handle?.lowercased().contains(needle) ?? false)
                    || (item.model?.lowercased().contains(needle) ?? false)
                    || item.providerLabel.lowercased().contains(needle)
                    || item.hostCompactLabel.lowercased().contains(needle)
                    || item.hostDisplayName.lowercased().contains(needle)
                    || item.hostname.lowercased().contains(needle)
                if !matched {
                    continue
                }
            }

            filteredIds.append(item.id)
            let epoch = OrbitDateLogic.parseRfc3339EpochSeconds(item.timestampRfc3339)
            switch classifyTimeBucket(epochSeconds: epoch, now: now, calendar: calendar) {
            case .today:
                todayIds.append(item.id)
            case .thisWeek:
                weekIds.append(item.id)
            case .earlier:
                earlierIds.append(item.id)
            }
        }

        var sections: [OrbitArchivedBucketSection] = []
        if !todayIds.isEmpty {
            sections.append(OrbitArchivedBucketSection(bucket: .today, ids: todayIds))
        }
        if !weekIds.isEmpty {
            sections.append(OrbitArchivedBucketSection(bucket: .thisWeek, ids: weekIds))
        }
        if !earlierIds.isEmpty {
            sections.append(OrbitArchivedBucketSection(bucket: .earlier, ids: earlierIds))
        }

        return OrbitArchivedSessionsProjection(
            totalCount: items.count,
            filteredCount: filteredIds.count,
            effectiveHostFilterId: effectiveHost,
            effectiveProjectFilter: effectiveProject,
            projectOptions: projectOptions,
            filteredIds: filteredIds,
            sections: sections
        )
    }
}
