import Foundation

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
        if working.lowercased().hasPrefix("file://") {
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
        if let dashIdx = body.firstIndex(where: { $0 == "-" || $0 == "–" || $0 == "—" }) {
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
            if OrbitExternalLinkLogic.extractNormalizedHost(from: trimmed) != nil,
               let url = URL(string: trimmed) {
                return .externalWeb(url)
            }
            return .unknown(trimmed)
        }
        if lower.hasPrefix("mailto:") {
            let afterMailto = String(trimmed.dropFirst("mailto:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !afterMailto.isEmpty, let url = URL(string: trimmed) {
                return .mailto(url)
            }
            return .unknown(trimmed)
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
