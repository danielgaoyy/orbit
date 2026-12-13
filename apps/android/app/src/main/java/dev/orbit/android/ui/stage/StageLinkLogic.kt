package dev.orbit.android.ui.stage

import androidx.compose.ui.platform.UriHandler
import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets

/**
 * Pure Markdown/Stage hyperlink parser & workspace file path resolver for Android.
 * 1:1 parity with HarmonyOS `StageLinkLogic.ets` & Desktop `apps/desktop/src/lib/file-links.ts`:
 * - `http://`, `https://`, `mailto:` -> external browser/app via `UriHandler`
 * - `file://...`, `vscode://file/...`, `vscode-insiders://file/...`, `cursor://file/...`,
 *   `zed://file/...`, or bare workspace-relative/absolute file paths with optional
 *   `#L12-L40` / `#L12` / `#12` / `:12:5` / `:12-20` suffixes -> Orbit File Preview with line jump
 * - `javascript:`, `data:`, `vbscript:`, `blob:`, `about:` -> strictly rejected
 */
enum class StageLinkTargetKind {
    EXTERNAL,
    FILE,
    ANCHOR,
}

data class StageLinkTarget(
    val kind: StageLinkTargetKind,
    val url: String = "",
    val rawPath: String = "",
    val startLine: Int? = null,
    val endLine: Int? = null,
    val fragment: String = "",
)

private data class ParsedLineRange(
    val startLine: Int?,
    val endLine: Int?,
)

private data class StrippedPathLine(
    val path: String,
    val startLine: Int?,
    val endLine: Int?,
)

private val DISALLOWED_SCHEMES = setOf(
    "javascript:",
    "data:",
    "vbscript:",
    "blob:",
    "about:",
    "intent:",
    "content:",
    "android.resource:",
    "android-app:",
)

private val EDITOR_FILE_SCHEMES = setOf(
    "vscode:",
    "vscode-insiders:",
    "zed:",
    "cursor:",
)

private val GITHUB_LINE_HASH_REGEX =
    Regex("""^[lL](\d+)(?:[cC]\d+)?(?:-[lL]?(\d+)(?:[cC]\d+)?)?$""")
private val PLAIN_LINE_HASH_REGEX =
    Regex("""^(\d+)(?::\d+)?(?:-(\d+))?$""")
private val COLON_LINE_SUFFIX_REGEX =
    Regex("""^(.*?):(\d+)(?::(\d+)|-(\d+))?$""")
private val WINDOWS_DRIVE_LEADING_SLASH_REGEX =
    Regex("""^/[a-zA-Z]:[\\/]""")
private val WINDOWS_DRIVE_PREFIX_REGEX =
    Regex("""^[a-zA-Z]:[\\/]""")
private val SCHEME_PREFIX_REGEX =
    Regex("""^([a-zA-Z][a-zA-Z0-9+.-]*):""")

/**
 * RFC 3986 percent-decoder that preserves literal `+` characters in filenames (e.g. `c++.md`).
 */
private fun safeDecodeUriSegment(raw: String): String {
    if ('%' !in raw) return raw
    return try {
        val out = ByteArrayOutputStream(raw.length)
        var i = 0
        var runStart = 0
        while (i < raw.length) {
            if (raw[i] == '%' && i + 2 < raw.length) {
                val hi = Character.digit(raw[i + 1], 16)
                val lo = Character.digit(raw[i + 2], 16)
                if (hi >= 0 && lo >= 0) {
                    if (i > runStart) {
                        out.write(raw.substring(runStart, i).toByteArray(StandardCharsets.UTF_8))
                    }
                    out.write((hi shl 4) or lo)
                    i += 3
                    runStart = i
                    continue
                }
            }
            i += 1
        }
        if (runStart < raw.length) {
            out.write(raw.substring(runStart).toByteArray(StandardCharsets.UTF_8))
        }
        String(out.toByteArray(), StandardCharsets.UTF_8)
    } catch (_: Throwable) {
        raw
    }
}

private fun parsePositiveInt(raw: String?): Int? {
    if (raw.isNullOrEmpty()) return null
    val parsed = raw.toIntOrNull() ?: return null
    return parsed.takeIf { it > 0 }
}

private fun normalizeRange(start: Int?, end: Int?): ParsedLineRange {
    if (start == null) return ParsedLineRange(null, null)
    if (end == null || end < start) return ParsedLineRange(start, null)
    return ParsedLineRange(start, end)
}

private fun parseLineHash(rawHash: String): ParsedLineRange {
    val clean = rawHash.removePrefix("#").trim()
    if (clean.isEmpty()) return ParsedLineRange(null, null)

    GITHUB_LINE_HASH_REGEX.matchEntire(clean)?.let { m ->
        return normalizeRange(
            parsePositiveInt(m.groupValues.getOrNull(1)),
            parsePositiveInt(m.groupValues.getOrNull(2)),
        )
    }
    PLAIN_LINE_HASH_REGEX.matchEntire(clean)?.let { m ->
        return normalizeRange(
            parsePositiveInt(m.groupValues.getOrNull(1)),
            parsePositiveInt(m.groupValues.getOrNull(2)),
        )
    }
    return ParsedLineRange(null, null)
}

private fun stripPathLineSuffix(rawPath: String): StrippedPathLine {
    var working = rawPath.trim()
    var startLine: Int? = null
    var endLine: Int? = null

    val hashIdx = working.indexOf('#')
    if (hashIdx >= 0) {
        val hashPart = working.substring(hashIdx)
        val parsedHash = parseLineHash(hashPart)
        startLine = parsedHash.startLine
        endLine = parsedHash.endLine
        working = working.substring(0, hashIdx)
    }

    val queryIdx = working.indexOf('?')
    if (queryIdx >= 0) {
        working = working.substring(0, queryIdx)
    }

    // Strip trailing `:12-20`, `:12:5`, or `:12` without stripping Windows drive `C:\`
    val colonMatch = COLON_LINE_SUFFIX_REGEX.matchEntire(working)
    if (colonMatch != null && colonMatch.groupValues[1].length > 1) {
        val lineStart = parsePositiveInt(colonMatch.groupValues.getOrNull(2))
        val lineEnd = parsePositiveInt(colonMatch.groupValues.getOrNull(4))
        if (lineStart != null) {
            working = colonMatch.groupValues[1]
            if (startLine == null) {
                val normalized = normalizeRange(lineStart, lineEnd)
                startLine = normalized.startLine
                endLine = normalized.endLine
            }
        }
    }

    return StrippedPathLine(
        path = working.trim(),
        startLine = startLine,
        endLine = endLine,
    )
}

private fun normalizeWindowsDriveLeadingSlash(pathVal: String): String =
    if (WINDOWS_DRIVE_LEADING_SLASH_REGEX.containsMatchIn(pathVal)) {
        pathVal.substring(1)
    } else {
        pathVal
    }

private fun parseFileSchemeUri(trimmed: String): StageLinkTarget? {
    val rest = trimmed.substring("file:".length)
    val body = when {
        rest.startsWith("///") -> rest.substring(2) // keep single leading `/`
        rest.startsWith("//localhost/", ignoreCase = true) -> rest.substring("//localhost".length)
        rest.startsWith("//") -> rest.substring(2)
        else -> rest
    }
    val stripped = stripPathLineSuffix(body)
    val decoded = normalizeWindowsDriveLeadingSlash(safeDecodeUriSegment(stripped.path)).trim()
    if (decoded.isEmpty()) return null
    return StageLinkTarget(
        kind = StageLinkTargetKind.FILE,
        rawPath = decoded,
        startLine = stripped.startLine,
        endLine = stripped.endLine,
    )
}

private fun parseEditorFileSchemeUri(trimmed: String, schemeLength: Int): StageLinkTarget? {
    val rest = trimmed.substring(schemeLength)
    if (!rest.startsWith("//")) return null
    val afterSlashes = rest.substring(2)
    val slashIdx = afterSlashes.indexOf('/')
    if (slashIdx < 0) return null
    val host = afterSlashes.substring(0, slashIdx).lowercase()
    if (host != "file") return null
    var pathname = afterSlashes.substring(slashIdx)
    if (pathname.startsWith("//")) {
        pathname = pathname.substring(1)
    }
    val stripped = stripPathLineSuffix(pathname)
    val decoded = normalizeWindowsDriveLeadingSlash(safeDecodeUriSegment(stripped.path)).trim()
    if (decoded.isEmpty()) return null
    return StageLinkTarget(
        kind = StageLinkTargetKind.FILE,
        rawPath = decoded,
        startLine = stripped.startLine,
        endLine = stripped.endLine,
    )
}

fun parseStageLinkTarget(rawHref: String): StageLinkTarget? {
    val trimmed = rawHref.trim()
    if (trimmed.isEmpty()) return null
    if (trimmed.startsWith("#")) {
        return StageLinkTarget(
            kind = StageLinkTargetKind.ANCHOR,
            fragment = trimmed.substring(1),
        )
    }

    val schemeMatch = SCHEME_PREFIX_REGEX.find(trimmed)
    val hasWindowsDrive = WINDOWS_DRIVE_PREFIX_REGEX.containsMatchIn(trimmed)
    if (schemeMatch != null && !hasWindowsDrive) {
        val scheme = "${schemeMatch.groupValues[1].lowercase()}:"
        if (scheme in DISALLOWED_SCHEMES) return null
        if (scheme == "http:" || scheme == "https:" || scheme == "mailto:") {
            return StageLinkTarget(
                kind = StageLinkTargetKind.EXTERNAL,
                url = trimmed,
            )
        }
        if (scheme == "file:") {
            return parseFileSchemeUri(trimmed)
        }
        if (scheme in EDITOR_FILE_SCHEMES) {
            return parseEditorFileSchemeUri(trimmed, scheme.length)
        }
        if (isSafeNonWebSchemeLink(trimmed)) {
            return StageLinkTarget(
                kind = StageLinkTargetKind.EXTERNAL,
                url = trimmed,
            )
        }
        if ("://" in trimmed) return null
    }

    val stripped = stripPathLineSuffix(trimmed)
    val decoded = safeDecodeUriSegment(stripped.path).trim()
    if (decoded.isEmpty()) return null
    return StageLinkTarget(
        kind = StageLinkTargetKind.FILE,
        rawPath = decoded,
        startLine = stripped.startLine,
        endLine = stripped.endLine,
    )
}

private fun normalizeSlashes(input: String): String =
    input.trim().replace('\\', '/')

private fun resolveAgainstBaseFile(linkPath: String, baseFilePath: String): String {
    val cleanLink = normalizeSlashes(linkPath)
    val cleanBase = normalizeSlashes(baseFilePath)
    if (
        cleanBase.isEmpty() ||
        cleanLink.startsWith("/") ||
        cleanLink.startsWith("~/") ||
        WINDOWS_DRIVE_PREFIX_REGEX.containsMatchIn(cleanLink)
    ) {
        return cleanLink
    }
    val lastSlash = cleanBase.lastIndexOf('/')
    if (lastSlash < 0) return cleanLink
    val baseDir = cleanBase.substring(0, lastSlash)
    val combined = ArrayList<String>()
    baseDir.split('/').forEach { part ->
        if (part.isNotEmpty()) combined.add(part)
    }
    cleanLink.split('/').forEach { seg ->
        when {
            seg.isEmpty() || seg == "." -> Unit
            seg == ".." -> {
                if (combined.isNotEmpty() && combined.last() != "..") {
                    combined.removeAt(combined.lastIndex)
                } else if (!cleanBase.startsWith("/")) {
                    combined.add("..")
                }
            }
            else -> combined.add(seg)
        }
    }
    val prefix = if (cleanBase.startsWith("/")) "/" else ""
    val joined = "$prefix${combined.joinToString("/")}"
    return joined.ifEmpty { cleanLink }
}

/**
 * Normalizes a parsed file link path against `activeCwd` and optional `workspaceFiles` so both
 * absolute `file:///repo/a/b.kt` and shortened relative links (`b.kt` or `stage/b.kt`) open
 * directly in Orbit's File Preview.
 */
fun resolveStageFileLinkPath(
    rawPath: String,
    activeCwd: String,
    workspaceFiles: List<String> = emptyList(),
    baseFilePath: String? = null,
): String {
    var candidate = normalizeSlashes(rawPath)
    if (candidate.isEmpty()) return ""

    if (!baseFilePath.isNullOrBlank() && (candidate.startsWith("./") || candidate.startsWith("../"))) {
        candidate = resolveAgainstBaseFile(candidate, baseFilePath)
    }
    if (candidate.startsWith("./")) {
        candidate = candidate.substring(2)
    }

    val cleanCwd = normalizeSlashes(activeCwd).trimEnd('/')
    if (cleanCwd.isNotEmpty() && cleanCwd != "~" && candidate.startsWith("$cleanCwd/")) {
        candidate = candidate.substring(cleanCwd.length + 1)
    }

    if (workspaceFiles.isNotEmpty()) {
        val stripped = candidate.removePrefix("./").trimStart('/')
        if (stripped.isNotEmpty()) {
            val suffix = "/$stripped"
            var uniqueMatch: String? = null
            var ambiguousSuffix = false
            for (file in workspaceFiles) {
                if (file == stripped) {
                    return stripped
                }
                if (!ambiguousSuffix && file.endsWith(suffix)) {
                    if (uniqueMatch != null && uniqueMatch != file) {
                        uniqueMatch = null
                        ambiguousSuffix = true
                    } else {
                        uniqueMatch = file
                    }
                }
            }
            if (uniqueMatch != null) return uniqueMatch
        }
    }

    return candidate
}

private val DIRECT_IMAGE_PREVIEW_EXTENSIONS = setOf(
    "png",
    "jpg",
    "jpeg",
    "gif",
    "webp",
    "bmp",
    "ico",
    "heic",
    "heif",
    "avif",
    "tif",
    "tiff",
)

/**
 * Returns `true` when [rawPath] refers to a raster image file that should open directly in
 * Orbit's native full-screen image viewer (`PromptImageGalleryDialog`) instead of the file
 * preview bottom sheet / code preview dialog. Excludes `.svg` (served as text XML by daemon).
 */
fun isDirectImagePreviewPath(rawPath: String): Boolean {
    val trimmed = rawPath.trim()
    if (trimmed.isEmpty()) return false
    val stripped = stripPathLineSuffix(trimmed).path
    val withoutQuery = stripped.substringBefore('?')
    val filename = withoutQuery.replace('\\', '/').substringAfterLast('/')
    val dotIdx = filename.lastIndexOf('.')
    if (dotIdx <= 0 || dotIdx + 1 >= filename.length) return false
    val ext = filename.substring(dotIdx + 1).lowercase()
    return ext in DIRECT_IMAGE_PREVIEW_EXTENSIONS
}

/**
 * Unified Stage link dispatcher used by Markdown paragraphs, headings, lists, blockquotes,
 * table cells, and prompt file badges (`H-14`).
 */
fun openStageLink(
    rawHref: String,
    activeCwd: String,
    workspaceFiles: List<String>,
    uriHandler: UriHandler,
    onOpenWorkspaceFile: ((path: String, startLine: Int?, endLine: Int?) -> Unit)?,
    onCopyFallback: ((String) -> Unit)? = null,
    onOpenExternalUrl: ((String) -> Boolean)? = null,
) {
    val target = parseStageLinkTarget(rawHref) ?: return
    when (target.kind) {
        StageLinkTargetKind.ANCHOR -> Unit
        StageLinkTargetKind.FILE -> {
            val resolved = resolveStageFileLinkPath(
                rawPath = target.rawPath,
                activeCwd = activeCwd,
                workspaceFiles = workspaceFiles,
            )
            if (resolved.isNotEmpty() && onOpenWorkspaceFile != null) {
                onOpenWorkspaceFile(resolved, target.startLine, target.endLine)
            } else if (resolved.isNotEmpty()) {
                onCopyFallback?.invoke(resolved)
            }
        }
        StageLinkTargetKind.EXTERNAL -> {
            if (onOpenExternalUrl != null) {
                val handled = runCatching { onOpenExternalUrl(target.url) }.getOrDefault(false)
                if (!handled) {
                    onCopyFallback?.invoke(target.url)
                }
            } else {
                runCatching { uriHandler.openUri(target.url) }
                    .onFailure { onCopyFallback?.invoke(target.url) }
            }
        }
    }
}
