package dev.orbit.android.ui.sheets

import android.annotation.SuppressLint
import android.graphics.BitmapFactory
import android.graphics.Color as AndroidColor
import android.util.Base64
import android.view.ViewGroup
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.highlightWorkspaceCode
import dev.orbit.android.store.readWorkspaceFileChunk
import dev.orbit.android.ui.stage.MarkdownBlocks
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitSemanticFileLucideIcon
import dev.orbit.android.ui.theme.parseHexColor
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import java.io.ByteArrayInputStream
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiHighlightedLine
import uniffi.orbit_ffi_uniffi.FfiHighlightedToken
import uniffi.orbit_ffi_uniffi.FfiWorkspaceFile
import uniffi.orbit_ffi_uniffi.parseMarkdownPreview

private const val CODE_HIGHLIGHT_PAGE_LINES = 160
private const val CODE_MAX_DISPLAY_LINE_CHARS = 2048
private const val CODE_MAX_HIGHLIGHT_LINE_CHARS = 4096
private val FILE_CHUNK_MAX_BYTES = 2uL * 1024uL * 1024uL
private val FILE_CHUNK_TOTAL_CAP_BYTES = 16uL * 1024uL * 1024uL
private const val MAX_IMAGE_DECODE_DIMENSION_PX = 2048

private val HIDDEN_NOISE_DIRS = setOf(
    ".sqlx",
    ".git",
    "node_modules",
    "target",
    ".next",
    ".cache",
    "dist",
    "build",
    "__pycache__",
    ".venv",
    ".idea",
    ".hvigor",
    "oh_modules",
    ".gradle",
    ".cargo",
    ".pytest_cache",
    ".mypy_cache",
)

private data class OrbitFileTreeEntry(
    val key: String,
    val name: String,
    val fullPath: String,
    val isDir: Boolean,
    val childFileCount: Int,
)

private data class ExplorerCrumb(
    val id: String,
    val label: String,
    val targetDir: String?, // null = non-navigable ancestor prefix above workspace root
)

private data class SplitCodeMetrics(
    val lines: List<String>,
    val lastLineStartOffset: Int,
)

private data class ChunkMergeResult(
    val ok: Boolean,
    val etagMismatch: Boolean,
    val binaryTail: Boolean,
    val mergedView: FfiWorkspaceFile,
    val nextLoadedRawBytes: ULong,
)

private fun clipSafeUtf16(raw: String, maxChars: Int): String {
    if (raw.length <= maxChars) return raw
    var end = maxChars
    if (end > 0 && Character.isHighSurrogate(raw[end - 1])) {
        end -= 1
    }
    return raw.substring(0, end)
}

private fun splitCodeContentToLines(content: String): SplitCodeMetrics {
    if (content.isEmpty()) return SplitCodeMetrics(emptyList(), 0)
    val lines = ArrayList<String>(256)
    var lineStart = 0
    var lastLineStartOffset = 0
    val len = content.length
    var i = 0
    while (i < len) {
        if (content[i] == '\n') {
            val lineEnd = if (i > lineStart && content[i - 1] == '\r') i - 1 else i
            lines.add(content.substring(lineStart, lineEnd))
            lastLineStartOffset = lineStart
            lineStart = i + 1
        }
        i += 1
    }
    if (lineStart < len) {
        lines.add(content.substring(lineStart, len))
        lastLineStartOffset = lineStart
    }
    return SplitCodeMetrics(lines = lines, lastLineStartOffset = lastLineStartOffset)
}

private fun isHiddenOrNoiseFilePath(relPath: String): Boolean {
    val parts = relPath.split('/')
    for (i in parts.indices) {
        val seg = parts[i]
        if (seg.isEmpty()) continue
        if (seg in HIDDEN_NOISE_DIRS) return true
        // Hide dot-directories by default, while keeping root dotfiles (.gitignore, .env) visible.
        if (i < parts.lastIndex && seg.startsWith(".")) return true
        if (seg == ".DS_Store") return true
    }
    return false
}

private fun buildDirectoryTreeEntries(
    allFiles: List<String>,
    currentDir: String,
    showHidden: Boolean,
): List<OrbitFileTreeEntry> {
    val prefix = if (currentDir.isEmpty()) "" else "$currentDir/"
    val dirCounts = HashMap<String, Int>()
    val directFiles = ArrayList<OrbitFileTreeEntry>()

    for (raw in allFiles) {
        if (!showHidden && isHiddenOrNoiseFilePath(raw)) continue
        if (prefix.isNotEmpty() && !raw.startsWith(prefix)) continue
        val rest = if (prefix.isNotEmpty()) raw.substring(prefix.length) else raw
        if (rest.isEmpty()) continue
        val slash = rest.indexOf('/')
        if (slash >= 0) {
            val dirName = rest.substring(0, slash)
            if (dirName.isNotEmpty()) {
                dirCounts[dirName] = (dirCounts[dirName] ?: 0) + 1
            }
        } else {
            directFiles.add(
                OrbitFileTreeEntry(
                    key = "file:$raw",
                    name = rest,
                    fullPath = raw,
                    isDir = false,
                    childFileCount = 0,
                ),
            )
        }
    }

    val dirs = dirCounts.entries.map { (dirName, count) ->
        val fullDir = if (prefix.isNotEmpty()) "$prefix$dirName" else dirName
        OrbitFileTreeEntry(
            key = "dir:$fullDir",
            name = dirName,
            fullPath = fullDir,
            isDir = true,
            childFileCount = count,
        )
    }.sortedBy { it.name.lowercase() }

    directFiles.sortBy { it.name.lowercase() }
    return dirs + directFiles
}

private fun buildExplorerBreadcrumbs(cwd: String, currentDir: String): List<ExplorerCrumb> {
    val crumbs = ArrayList<ExplorerCrumb>()
    val compactRoot = OrbitFormatters.compactPath(cwd.ifBlank { "~" }).trimEnd('/')
    val rootParts = when {
        compactRoot.isEmpty() || compactRoot == "~" -> listOf("~")
        compactRoot == "/" -> listOf("/")
        else -> {
            val parts = compactRoot.split('/').filter { it.isNotEmpty() }
            if (compactRoot.startsWith("/") && parts.firstOrNull() != "~") {
                listOf("/") + parts
            } else {
                parts
            }
        }
    }
    rootParts.forEachIndexed { index, part ->
        val isWorkspaceRoot = index == rootParts.lastIndex
        crumbs.add(
            ExplorerCrumb(
                id = "root_$index:$part",
                label = part,
                targetDir = if (isWorkspaceRoot) "" else null,
            ),
        )
    }

    val subParts = currentDir.split('/').filter { it.isNotEmpty() }
    var running = ""
    subParts.forEachIndexed { idx, seg ->
        running = if (running.isEmpty()) seg else "$running/$seg"
        crumbs.add(
            ExplorerCrumb(
                id = "sub_$idx:$running",
                label = seg,
                targetDir = running,
            ),
        )
    }
    return crumbs
}

private fun middleEllipsizePath(path: String, maxChars: Int = 46): String {
    if (path.length <= maxChars) return path
    val slashIdx = path.lastIndexOf('/')
    if (slashIdx > 0) {
        val tail = path.substring(slashIdx)
        val parent = path.substring(0, slashIdx)
        val budget = (maxChars - tail.length - 1).coerceAtLeast(8)
        if (parent.length > budget) {
            val headLen = (budget * 0.45f).toInt().coerceAtLeast(4)
            val parentTailLen = (budget - headLen).coerceAtLeast(4)
            return "${parent.substring(0, headLen)}…${parent.substring(parent.length - parentTailLen)}$tail"
        }
    }
    val keepHead = ((maxChars - 1) * 0.45f).toInt().coerceAtLeast(10)
    val keepTail = (maxChars - 1 - keepHead).coerceAtLeast(10)
    return "${path.substring(0, keepHead)}…${path.substring(path.length - keepTail)}"
}

private fun formatFileBytes(bytes: ULong): String {
    val value = bytes.toDouble()
    return when {
        bytes < 1024uL -> "$bytes B"
        bytes < 1024uL * 1024uL -> String.format("%.1f KB", value / 1024.0)
        else -> String.format("%.1f MB", value / (1024.0 * 1024.0))
    }
}

private fun mergeWorkspaceFileChunkStrict(
    current: FfiWorkspaceFile,
    currentLoadedRawBytes: ULong,
    chunk: FfiWorkspaceFile,
    expectedHostId: String,
    expectedCwd: String,
    expectedPath: String,
    expectedEtag: String,
): ChunkMergeResult {
    val cleanExpectedEtag = expectedEtag.trim()
    val cleanChunkEtag = chunk.etag?.trim().orEmpty()
    if (chunk.etagMismatch) {
        return ChunkMergeResult(
            ok = false,
            etagMismatch = true,
            binaryTail = false,
            mergedView = current,
            nextLoadedRawBytes = currentLoadedRawBytes,
        )
    }
    val sameTarget = chunk.hostId == expectedHostId &&
        chunk.cwd == expectedCwd &&
        chunk.path == expectedPath
    val sameEtag = cleanExpectedEtag.isNotEmpty() && cleanChunkEtag == cleanExpectedEtag
    val isText = chunk.contentKind == "text"
    val totalSourceBytes = if (chunk.sizeBytes > 0uL) chunk.sizeBytes else current.sizeBytes
    val strictForwardProgress = chunk.offsetBytes == currentLoadedRawBytes &&
        chunk.nextOffsetBytes > currentLoadedRawBytes &&
        chunk.nextOffsetBytes <= totalSourceBytes

    if (!sameTarget || !sameEtag || !isText || !strictForwardProgress) {
        return ChunkMergeResult(
            ok = false,
            etagMismatch = !sameEtag && cleanExpectedEtag.isNotEmpty() && cleanChunkEtag.isNotEmpty(),
            binaryTail = !isText,
            mergedView = current,
            nextLoadedRawBytes = currentLoadedRawBytes,
        )
    }

    val nextLoaded = chunk.nextOffsetBytes
    val isCompleteText = !chunk.truncated && nextLoaded == totalSourceBytes
    val merged = current.copy(
        content = current.content + chunk.content,
        sizeBytes = totalSourceBytes,
        truncated = !isCompleteText,
        etag = chunk.etag ?: current.etag,
        mtimeUnixMs = chunk.mtimeUnixMs ?: current.mtimeUnixMs,
        writable = false,
        offsetBytes = 0uL,
        nextOffsetBytes = nextLoaded,
        etagMismatch = false,
    )
    return ChunkMergeResult(
        ok = true,
        etagMismatch = false,
        binaryTail = false,
        mergedView = merged,
        nextLoadedRawBytes = nextLoaded,
    )
}

/**
 * Virtualized line buffer mirroring HarmonyOS `OrbitVirtualCodeDataSource`:
 * - Exposes ALL loaded lines immediately without any "Load Full" / "Truncated" UI banners.
 * - Supports O(newChunk) tail append for > 2 MiB streaming continuation without re-splitting the file.
 * - Upgrades visible 160-line pages with on-demand Rust syntax highlighting in-place (zero scroll jump).
 */
private class OrbitVirtualCodeBuffer {
    val lines = mutableStateListOf<String>()
    val highlightedByIndex = mutableStateMapOf<Int, List<FfiHighlightedToken>>()
    private val highlightedPages = HashSet<Int>()
    private var lastLineStartOffset: Int = 0

    fun clear() {
        lines.clear()
        highlightedByIndex.clear()
        highlightedPages.clear()
        lastLineStartOffset = 0
    }

    fun applyInitialSplit(
        split: SplitCodeMetrics,
        initialHighlighted: List<FfiHighlightedLine>,
    ) {
        lines.clear()
        lines.addAll(split.lines)
        lastLineStartOffset = split.lastLineStartOffset
        highlightedByIndex.clear()
        highlightedPages.clear()

        if (initialHighlighted.isNotEmpty() && lines.isNotEmpty()) {
            val coveredCountsByPage = HashMap<Int, Int>()
            for (hl in initialHighlighted) {
                val idx0 = hl.lineNumber.toInt() - 1
                if (idx0 in 0 until lines.size) {
                    highlightedByIndex[idx0] = hl.tokens
                    val pageIdx = idx0 / CODE_HIGHLIGHT_PAGE_LINES
                    coveredCountsByPage[pageIdx] = (coveredCountsByPage[pageIdx] ?: 0) + 1
                }
            }
            for ((pageIdx, count) in coveredCountsByPage) {
                val expected = minOf(CODE_HIGHLIGHT_PAGE_LINES, lines.size - pageIdx * CODE_HIGHLIGHT_PAGE_LINES)
                if (expected > 0 && count >= expected) {
                    highlightedPages.add(pageIdx)
                }
            }
        }
    }

    fun appendTailSplit(
        mergedContent: String,
        tailSplit: SplitCodeMetrics,
    ) {
        if (lines.isEmpty()) {
            applyInitialSplit(tailSplit, emptyList())
            return
        }
        if (tailSplit.lines.isEmpty()) return

        val prevCount = lines.size
        val prevLastLine = lines[prevCount - 1]
        val prevEndIdx = lastLineStartOffset + prevLastLine.length
        val prevEndedWithNewline =
            (prevEndIdx < mergedContent.length && mergedContent[prevEndIdx] == '\n') ||
                (prevEndIdx + 1 < mergedContent.length &&
                    mergedContent[prevEndIdx] == '\r' &&
                    mergedContent[prevEndIdx + 1] == '\n')

        val firstNewLine = tailSplit.lines[0]
        if (!prevEndedWithNewline && firstNewLine != prevLastLine) {
            lines[prevCount - 1] = firstNewLine
            val lastPage = (prevCount - 1) / CODE_HIGHLIGHT_PAGE_LINES
            highlightedPages.remove(lastPage)
            highlightedByIndex.remove(prevCount - 1)
        }

        if (tailSplit.lines.size > 1) {
            lines.addAll(tailSplit.lines.subList(1, tailSplit.lines.size))
            lastLineStartOffset += tailSplit.lastLineStartOffset
        }
    }

    fun currentTailSliceOffset(): Int = lastLineStartOffset

    fun getUncoveredPages(firstIdx: Int, lastIdx: Int): List<Int> {
        if (lines.isEmpty()) return emptyList()
        val clampedStart = firstIdx.coerceIn(0, lines.lastIndex)
        val clampedEnd = lastIdx.coerceIn(clampedStart, lines.lastIndex)
        val firstPage = clampedStart / CODE_HIGHLIGHT_PAGE_LINES
        val lastPage = clampedEnd / CODE_HIGHLIGHT_PAGE_LINES
        val out = ArrayList<Int>()
        for (p in firstPage..lastPage) {
            if (p !in highlightedPages) {
                out.add(p)
            }
        }
        return out
    }

    fun buildPageCodeSlice(pageIdx: Int): String {
        val start = pageIdx * CODE_HIGHLIGHT_PAGE_LINES
        if (start < 0 || start >= lines.size) return ""
        val end = minOf(lines.size, start + CODE_HIGHLIGHT_PAGE_LINES)
        val sb = StringBuilder((end - start) * 48)
        for (i in start until end) {
            if (i > start) sb.append('\n')
            val raw = lines[i]
            if (raw.length > CODE_MAX_HIGHLIGHT_LINE_CHARS) {
                sb.append(clipSafeUtf16(raw, CODE_MAX_DISPLAY_LINE_CHARS)).append('…')
            } else {
                sb.append(raw)
            }
        }
        return sb.toString()
    }

    fun applyHighlightedPage(pageIdx: Int, hlLines: List<FfiHighlightedLine>) {
        val start = pageIdx * CODE_HIGHLIGHT_PAGE_LINES
        highlightedPages.add(pageIdx)
        for (hl in hlLines) {
            val idx0 = start + (hl.lineNumber.toInt() - 1)
            if (idx0 in 0 until lines.size) {
                highlightedByIndex[idx0] = hl.tokens
            }
        }
    }

    fun markPageHighlighted(pageIdx: Int) {
        highlightedPages.add(pageIdx)
    }
}

private fun resolveHighlightTokenColor(
    token: FfiHighlightedToken,
    fallbackFg: Color,
    isDark: Boolean,
): Color {
    if (isDark) {
        return parseHexColor(token.fgHex, fallbackFg)
    }
    val lightHex = token.lightFgHex?.takeIf { it.isNotBlank() }
    if (lightHex != null) {
        return parseHexColor(lightHex, fallbackFg)
    }
    val darkColor = parseHexColor(token.fgHex, fallbackFg)
    val luma = 0.299f * darkColor.red + 0.587f * darkColor.green + 0.114f * darkColor.blue
    return when {
        luma > 0.72f -> fallbackFg
        luma > 0.48f -> Color(
            red = (darkColor.red * 0.58f).coerceIn(0f, 1f),
            green = (darkColor.green * 0.58f).coerceIn(0f, 1f),
            blue = (darkColor.blue * 0.58f).coerceIn(0f, 1f),
            alpha = darkColor.alpha,
        )
        else -> darkColor
    }
}

private fun buildHighlightedCodeAnnotated(
    tokens: List<FfiHighlightedToken>,
    fallbackFg: Color,
    isDark: Boolean,
): AnnotatedString = buildAnnotatedString {
    for (tok in tokens) {
        val text = if (tok.text.length > CODE_MAX_DISPLAY_LINE_CHARS) {
            clipSafeUtf16(tok.text, CODE_MAX_DISPLAY_LINE_CHARS) + "…"
        } else {
            tok.text
        }
        pushStyle(
            SpanStyle(
                color = resolveHighlightTokenColor(tok, fallbackFg, isDark),
                fontWeight = if (tok.bold) FontWeight.SemiBold else FontWeight.Normal,
                fontStyle = if (tok.italic) FontStyle.Italic else FontStyle.Normal,
            ),
        )
        append(text)
        pop()
    }
}

private fun sanitizeSvgForStaticPreview(rawSvg: String): String {
    var cleaned = rawSvg
        .replace(Regex("(?is)<script[^>]*>.*?</script>"), "")
        .replace(Regex("(?is)<foreignObject[^>]*>.*?</foreignObject>"), "")
        .replace(Regex("(?i)\\son[a-z]+\\s*=\\s*\"[^\"]*\""), "")
        .replace(Regex("(?i)\\son[a-z]+\\s*=\\s*'[^']*'"), "")
        .replace(Regex("(?i)javascript:"), "")
    if (!cleaned.contains("<svg", ignoreCase = true)) {
        cleaned = ""
    }
    return cleaned
}

private fun buildSvgPreviewHtml(svgMarkup: String, isDark: Boolean): String {
    val bgHex = if (isDark) "#121318" else "#F5F6F8"
    val fgHex = if (isDark) "#F1F2F7" else "#14161D"
    return """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: $bgHex;
            color: $fgHex;
          }
          .wrap {
            width: 100%;
            min-height: 100%;
            display: flex;
            align-items: center;
            justify-content: center;
            box-sizing: border-box;
            padding: 16px;
          }
          svg {
            max-width: 100%;
            height: auto;
          }
        </style>
        </head>
        <body><div class="wrap">$svgMarkup</div></body>
        </html>
    """.trimIndent()
}

private fun decodeSampledImageBytes(bytes: ByteArray): ImageBitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    var sampleSize = 1
    val maxSide = maxOf(bounds.outWidth, bounds.outHeight)
    while (maxSide / sampleSize > MAX_IMAGE_DECODE_DIMENSION_PX) {
        sampleSize *= 2
    }
    val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)?.asImageBitmap()
}

/**
 * Pure Read-Only Mobile Files Explorer & Virtualized Code Preview Sheet (`H-34`, `H-35`, `H-37`, `H-38`, `H-39`, `H-40`).
 * Preserves full call-site compatibility with `OrbitAppShell.kt` (`WorkspaceFileSheet(ui, store) { ... }`).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun WorkspaceFileSheet(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    initialFilePath: String? = null,
    initialStartLine: Int? = null,
    initialEndLine: Int? = null,
    openNonce: Int = 0,
    onClose: () -> Unit,
) {
    val host = ui.selectedHostId
    LaunchedEffect(host) {
        if (host == null) onClose()
    }
    if (host == null) return

    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    key(host, ui.activeCwd) {
        var directory by rememberSaveable { mutableStateOf("") }
        var activePath by rememberSaveable(initialFilePath) { mutableStateOf(initialFilePath?.takeIf { it.isNotBlank() }) }
        var openedFromExplorer by rememberSaveable(initialFilePath) { mutableStateOf(initialFilePath.isNullOrBlank()) }
        var activeStartLine by rememberSaveable(initialFilePath, initialStartLine) { mutableStateOf(initialStartLine) }
        var activeEndLine by rememberSaveable(initialFilePath, initialEndLine) { mutableStateOf(initialEndLine) }
        var localOpenNonce by remember { mutableIntStateOf(1) }
        var lastHandledExternalOpenNonce by remember { mutableIntStateOf(openNonce) }
        var lastHandledExternalPath by remember { mutableStateOf(initialFilePath) }
        var filterQuery by rememberSaveable { mutableStateOf("") }
        var showHidden by rememberSaveable { mutableStateOf(false) }

        LaunchedEffect(initialFilePath, initialStartLine, initialEndLine, openNonce) {
            if (!initialFilePath.isNullOrBlank()) {
                val isExternalUpdate = openNonce != lastHandledExternalOpenNonce ||
                    initialFilePath != lastHandledExternalPath ||
                    activePath != initialFilePath ||
                    activeStartLine != initialStartLine ||
                    activeEndLine != initialEndLine
                if (isExternalUpdate) {
                    val nonceChanged = openNonce != lastHandledExternalOpenNonce
                    lastHandledExternalOpenNonce = openNonce
                    lastHandledExternalPath = initialFilePath
                    activePath = initialFilePath
                    openedFromExplorer = false
                    activeStartLine = initialStartLine
                    activeEndLine = initialEndLine
                    // External openNonce already changes openNonce * 1000 + localOpenNonce;
                    // only bump localOpenNonce if a repeated open reused the same external nonce.
                    if (!nonceChanged) {
                        localOpenNonce += 1
                    }
                }
            }
        }

        LaunchedEffect(host, ui.activeCwd) {
            store.refreshWorkspaceFiles()
        }

        ModalBottomSheet(
            onDismissRequest = onClose,
            sheetState = sheetState,
            containerColor = colors.groupedCanvas,
            contentColor = colors.fgPrimary,
        ) {
            val selectedFile = activePath
            BackHandler(enabled = selectedFile != null || directory.isNotEmpty() || filterQuery.isNotEmpty()) {
                when {
                    selectedFile != null && openedFromExplorer -> {
                        activePath = null
                        activeStartLine = null
                        activeEndLine = null
                    }
                    selectedFile != null -> onClose()
                    filterQuery.isNotEmpty() -> filterQuery = ""
                    directory.isNotEmpty() -> directory = directory.substringBeforeLast('/', "")
                }
            }

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .fillMaxHeight(0.92f)
                    .imePadding()
                    .navigationBarsPadding(),
            ) {
                if (selectedFile != null) {
                    WorkspaceFileContent(
                        host = host,
                        cwd = ui.activeCwd,
                        path = selectedFile,
                        store = store,
                        startLine = activeStartLine,
                        endLine = activeEndLine,
                        openNonce = openNonce * 1000 + localOpenNonce,
                        showHeader = true,
                        showBackArrow = openedFromExplorer,
                        onBack = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            activePath = null
                            activeStartLine = null
                            activeEndLine = null
                        },
                        onClose = onClose,
                        modifier = Modifier.fillMaxSize(),
                    )
                } else {
                    val hiddenCount = remember(ui.workspaceFiles) {
                        ui.workspaceFiles.count { isHiddenOrNoiseFilePath(it) }
                    }
                    val visibleCount = (ui.workspaceFiles.size - if (showHidden) 0 else hiddenCount).coerceAtLeast(0)
                    val normalizedQuery = remember(filterQuery) { filterQuery.trim().lowercase() }
                    val isSearching = normalizedQuery.isNotEmpty()

                    val searchMatches = remember(ui.workspaceFiles, normalizedQuery, showHidden) {
                        if (normalizedQuery.isEmpty()) {
                            emptyList()
                        } else {
                            val includeHidden = showHidden || normalizedQuery.startsWith(".")
                            ui.workspaceFiles
                                .asSequence()
                                .filter { p ->
                                    (includeHidden || !isHiddenOrNoiseFilePath(p)) &&
                                        p.lowercase().contains(normalizedQuery)
                                }
                                .distinct()
                                .toList()
                        }
                    }

                    val directoryEntries = remember(ui.workspaceFiles, directory, showHidden) {
                        buildDirectoryTreeEntries(ui.workspaceFiles, directory, showHidden)
                    }

                    val crumbs = remember(ui.activeCwd, directory) {
                        buildExplorerBreadcrumbs(ui.activeCwd, directory)
                    }
                    val crumbScroll = rememberScrollState()
                    LaunchedEffect(directory, ui.activeCwd) {
                        crumbScroll.animateScrollTo(crumbScroll.maxValue)
                    }

                    // Clean Single-Bar Header: Title + Count + Close (NO multi-tab bar, NO left < button)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = OrbitSpacing.lg)
                            .padding(bottom = OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        Column(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(2.dp),
                        ) {
                            Text(
                                text = stringResource(R.string.files_title),
                                style = typography.title,
                                color = colors.fgPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                text = stringResource(
                                    R.string.w2_tools_files_header_summary,
                                    OrbitFormatters.shortPath(ui.activeCwd),
                                    visibleCount,
                                ),
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        Box(
                            modifier = Modifier
                                .size(36.dp)
                                .clip(CircleShape)
                                .background(colors.subtleFill, CircleShape)
                                .clickable {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onClose()
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.nav_close),
                                tint = colors.fgSecondary,
                                size = 16.dp,
                            )
                        }
                    }

                    // Search Bar + Optional Hidden Dot-Dir Toggle
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = OrbitSpacing.lg)
                            .padding(bottom = OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                    ) {
                        val searchShape = RoundedCornerShape(10.dp)
                        Row(
                            modifier = Modifier
                                .weight(1f)
                                .height(38.dp)
                                .clip(searchShape)
                                .background(colors.elevated, searchShape)
                                .border(OrbitSpacing.hairline, colors.hairline, searchShape)
                                .padding(horizontal = OrbitSpacing.md),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Search,
                                contentDescription = null,
                                tint = colors.fgMuted,
                                size = 15.dp,
                            )
                            Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                                if (filterQuery.isEmpty()) {
                                    Text(
                                        text = stringResource(R.string.w2_tools_files_filter_placeholder),
                                        style = typography.subhead,
                                        color = colors.fgMuted,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                BasicTextField(
                                    value = filterQuery,
                                    onValueChange = { filterQuery = it },
                                    singleLine = true,
                                    textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                    cursorBrush = SolidColor(colors.primary),
                                    modifier = Modifier.fillMaxWidth(),
                                )
                            }
                            if (filterQuery.isNotEmpty()) {
                                Box(
                                    modifier = Modifier
                                        .size(24.dp)
                                        .clip(CircleShape)
                                        .clickable {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            filterQuery = ""
                                        },
                                    contentAlignment = Alignment.Center,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.X,
                                        contentDescription = stringResource(R.string.w2_tools_files_clear_search_a11y),
                                        tint = colors.fgMuted,
                                        size = 13.dp,
                                    )
                                }
                            }
                        }

                        if (hiddenCount > 0) {
                            val pillShape = CircleShape
                            Box(
                                modifier = Modifier
                                    .height(38.dp)
                                    .clip(pillShape)
                                    .background(
                                        if (showHidden) colors.primary else colors.elevated,
                                        pillShape,
                                    )
                                    .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                                    .clickable {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        showHidden = !showHidden
                                    }
                                    .padding(horizontal = OrbitSpacing.md),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    text = if (showHidden) {
                                        stringResource(R.string.w2_tools_files_hide_hidden)
                                    } else {
                                        stringResource(R.string.w2_tools_files_show_hidden, hiddenCount)
                                    },
                                    style = typography.metaMedium,
                                    color = if (showHidden) colors.onPrimary else colors.fgSecondary,
                                    maxLines = 1,
                                )
                            }
                        }
                    }

                    // Minimalist Inline Breadcrumb Trail (`~ / Code / orbit`, NO left `<` back button)
                    if (!isSearching) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = OrbitSpacing.lg)
                                .padding(bottom = OrbitSpacing.sm),
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .horizontalScroll(crumbScroll)
                                    .padding(end = OrbitSpacing.lg),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(2.dp),
                            ) {
                                crumbs.forEachIndexed { idx, crumb ->
                                    val isLast = idx == crumbs.lastIndex
                                    if (idx > 0 && crumbs[idx - 1].label != "/") {
                                        Text(
                                            text = "/",
                                            style = typography.meta,
                                            color = colors.fgMuted.copy(alpha = 0.6f),
                                            modifier = Modifier.padding(horizontal = 2.dp),
                                        )
                                    }
                                    val canTap = !isLast && crumb.targetDir != null
                                    if (canTap) {
                                        Box(
                                            modifier = Modifier
                                                .heightIn(min = 30.dp)
                                                .clip(RoundedCornerShape(6.dp))
                                                .clickable {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    directory = crumb.targetDir.orEmpty()
                                                }
                                                .padding(horizontal = 4.dp, vertical = 4.dp),
                                            contentAlignment = Alignment.Center,
                                        ) {
                                            Text(
                                                text = crumb.label,
                                                style = typography.metaMedium,
                                                color = colors.fgSecondary,
                                                maxLines = 1,
                                            )
                                        }
                                    } else {
                                        // Non-tappable ancestor above root OR final current directory
                                        Text(
                                            text = crumb.label,
                                            style = if (isLast) typography.metaSemiBold else typography.meta,
                                            color = if (isLast) colors.fgPrimary else colors.fgMuted,
                                            maxLines = 1,
                                            modifier = Modifier.padding(horizontal = 4.dp, vertical = 4.dp),
                                        )
                                    }
                                }
                            }
                            // Right edge gradient fade into groupedCanvas
                            Box(
                                modifier = Modifier
                                    .align(Alignment.CenterEnd)
                                    .width(20.dp)
                                    .height(30.dp)
                                    .background(
                                        Brush.horizontalGradient(
                                            colors = listOf(Color.Transparent, colors.groupedCanvas),
                                        ),
                                    ),
                            )
                        }
                    }

                    HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

                    // Virtualized File / Search List (Sheet-Safe Direct LazyColumn)
                    if (isSearching) {
                        if (searchMatches.isEmpty()) {
                            Box(
                                modifier = Modifier
                                    .weight(1f)
                                    .fillMaxWidth()
                                    .padding(OrbitSpacing.xl),
                                contentAlignment = Alignment.Center,
                            ) {
                                Column(
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Search,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 24.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.w2_tools_files_no_matches),
                                        style = typography.subhead,
                                        color = colors.fgSecondary,
                                    )
                                }
                            }
                        } else {
                            LazyColumn(
                                modifier = Modifier
                                    .weight(1f)
                                    .fillMaxWidth(),
                                contentPadding = PaddingValues(OrbitSpacing.lg),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                item(key = "search_count") {
                                    Text(
                                        text = stringResource(R.string.w2_tools_files_search_count, searchMatches.size),
                                        style = typography.metaMedium,
                                        color = colors.fgMuted,
                                        modifier = Modifier.padding(start = OrbitSpacing.xs, bottom = OrbitSpacing.xs),
                                    )
                                }
                                itemsIndexed(
                                    items = searchMatches,
                                    key = { idx, matchPath -> "sf:$matchPath:$idx" },
                                ) { _, matchPath ->
                                    val basename = matchPath.substringAfterLast('/')
                                    val parentDir = matchPath.substringBeforeLast('/', "")
                                    OrbitGroupedInsetCard(cornerRadius = 12.dp) {
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .clickable {
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    openedFromExplorer = true
                                                    activeStartLine = null
                                                    activeEndLine = null
                                                    activePath = matchPath
                                                    localOpenNonce += 1
                                                }
                                                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                                        ) {
                                            OrbitLucideIcon(
                                                iconRes = orbitSemanticFileLucideIcon(basename),
                                                contentDescription = null,
                                                tint = colors.fgSecondary,
                                                size = 16.dp,
                                            )
                                            Column(
                                                modifier = Modifier.weight(1f),
                                                verticalArrangement = Arrangement.spacedBy(1.dp),
                                            ) {
                                                Text(
                                                    text = basename,
                                                    style = typography.subheadMedium,
                                                    color = colors.fgPrimary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                                if (parentDir.isNotEmpty()) {
                                                    Text(
                                                        text = middleEllipsizePath(parentDir, 46),
                                                        style = typography.code,
                                                        color = colors.fgMuted,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                }
                                            }
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ChevronRight,
                                                contentDescription = null,
                                                tint = colors.fgMuted,
                                                size = 14.dp,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    } else if (directoryEntries.isEmpty()) {
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .fillMaxWidth()
                                .padding(OrbitSpacing.xl),
                            contentAlignment = Alignment.Center,
                        ) {
                            Column(
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Folder,
                                    contentDescription = null,
                                    tint = colors.fgMuted,
                                    size = 24.dp,
                                )
                                Text(
                                    text = stringResource(R.string.w2_tools_files_empty_dir),
                                    style = typography.subhead,
                                    color = colors.fgSecondary,
                                )
                            }
                        }
                    } else {
                        val lastEntryIdx = directoryEntries.lastIndex
                        LazyColumn(
                            modifier = Modifier
                                .weight(1f)
                                .fillMaxWidth(),
                            contentPadding = PaddingValues(OrbitSpacing.lg),
                        ) {
                            itemsIndexed(
                                items = directoryEntries,
                                key = { idx, entry -> "${entry.key}:$idx" },
                                contentType = { _, entry -> if (entry.isDir) "dir_row" else "file_row" },
                            ) { idx, entry ->
                                val isFirst = idx == 0
                                val isLast = idx == lastEntryIdx
                                val rowShape = when {
                                    isFirst && isLast -> RoundedCornerShape(14.dp)
                                    isFirst -> RoundedCornerShape(topStart = 14.dp, topEnd = 14.dp)
                                    isLast -> RoundedCornerShape(bottomStart = 14.dp, bottomEnd = 14.dp)
                                    else -> RoundedCornerShape(0.dp)
                                }
                                val borderColor = colors.hairline
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(rowShape)
                                        .background(colors.elevated, rowShape)
                                        .then(
                                            if (isFirst && isLast) {
                                                Modifier.border(OrbitSpacing.hairline, borderColor, rowShape)
                                            } else {
                                                Modifier.drawWithContent {
                                                    drawContent()
                                                    val strokePx = OrbitSpacing.hairline.toPx()
                                                    if (size.width <= strokePx || size.height <= 0f) return@drawWithContent
                                                    val half = strokePx / 2f
                                                    val radiusPx = 14.dp.toPx()
                                                    when {
                                                        isFirst -> drawRoundRect(
                                                            color = borderColor,
                                                            topLeft = Offset(half, half),
                                                            size = Size(size.width - strokePx, size.height + radiusPx),
                                                            cornerRadius = CornerRadius(radiusPx, radiusPx),
                                                            style = Stroke(strokePx),
                                                        )
                                                        isLast -> drawRoundRect(
                                                            color = borderColor,
                                                            topLeft = Offset(half, -radiusPx),
                                                            size = Size(size.width - strokePx, size.height + radiusPx - half),
                                                            cornerRadius = CornerRadius(radiusPx, radiusPx),
                                                            style = Stroke(strokePx),
                                                        )
                                                        else -> {
                                                            drawLine(
                                                                color = borderColor,
                                                                start = Offset(half, 0f),
                                                                end = Offset(half, size.height),
                                                                strokeWidth = strokePx,
                                                            )
                                                            drawLine(
                                                                color = borderColor,
                                                                start = Offset(size.width - half, 0f),
                                                                end = Offset(size.width - half, size.height),
                                                                strokeWidth = strokePx,
                                                            )
                                                        }
                                                    }
                                                }
                                            },
                                        ),
                                ) {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clickable {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                if (entry.isDir) {
                                                    directory = entry.fullPath
                                                } else {
                                                    openedFromExplorer = true
                                                    activeStartLine = null
                                                    activeEndLine = null
                                                    activePath = entry.fullPath
                                                    localOpenNonce += 1
                                                }
                                            }
                                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = if (entry.isDir) {
                                                OrbitLucideIcons.Folder
                                            } else {
                                                orbitSemanticFileLucideIcon(entry.name)
                                            },
                                            contentDescription = null,
                                            tint = if (entry.isDir) colors.primary else colors.fgSecondary,
                                            size = 16.dp,
                                        )
                                        Text(
                                            text = entry.name,
                                            style = if (entry.isDir) typography.subheadMedium else typography.subhead,
                                            color = colors.fgPrimary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        if (entry.isDir) {
                                            Text(
                                                text = entry.childFileCount.toString(),
                                                style = typography.meta,
                                                color = colors.fgMuted,
                                            )
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ChevronRight,
                                                contentDescription = null,
                                                tint = colors.fgMuted,
                                                size = 14.dp,
                                            )
                                        }
                                    }
                                    if (!isLast) {
                                        HorizontalDivider(
                                            thickness = OrbitSpacing.hairline,
                                            color = colors.hairline,
                                            modifier = Modifier.padding(start = 42.dp),
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/**
 * Pure Read-Only Virtualized File Preview Content (`H-35`, `H-38`, `H-39`).
 * - Always fetches fresh content on every `(host, cwd, path, openNonce)` open.
 * - Zero Edit / Save / Refresh / "Load Full" / "Truncated" controls.
 * - Optional Preview/Source toggle ONLY for Markdown & SVG files.
 * - Background > 2 MiB streaming continuation via `readWorkspaceFileChunk`.
 * - Debounced 160-line viewport on-demand syntax highlighting via `highlightWorkspaceCode`.
 * - Sheet-safe per-row horizontal scroll so vertical drag at scroll 0 dismisses the sheet smoothly.
 */
@Composable
internal fun WorkspaceFileContent(
    host: String,
    cwd: String,
    path: String,
    store: OrbitAndroidStore,
    startLine: Int? = null,
    endLine: Int? = null,
    openNonce: Int = 0,
    showHeader: Boolean = false,
    showBackArrow: Boolean = false,
    onBack: (() -> Unit)? = null,
    onClose: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()

    key(host, cwd, path) {
        var file by remember { mutableStateOf<FfiWorkspaceFile?>(null) }
        var isLoading by remember { mutableStateOf(true) }
        var errorMessage by remember { mutableStateOf<String?>(null) }
        var loadedByteOffset by remember { mutableStateOf(0uL) }
        var isLoadingChunk by remember { mutableStateOf(false) }
        var chunkLocked by remember { mutableStateOf(false) }
        var etagAutoRetried by remember { mutableStateOf(false) }
        var internalRetryNonce by remember { mutableIntStateOf(0) }
        var showSourceMode by remember(path) { mutableStateOf(false) }

        val codeBuffer = remember(host, cwd, path) { OrbitVirtualCodeBuffer() }
        val listState = rememberLazyListState()
        val codePanState = rememberOrbitSyncedHorizontalPanState(host, cwd, path, openNonce, internalRetryNonce)

        val lowerPath = remember(path) { path.lowercase() }
        val isMarkdownFile = remember(file?.language, lowerPath) {
            file?.language.equals("markdown", ignoreCase = true) ||
                lowerPath.endsWith(".md") ||
                lowerPath.endsWith(".mdx")
        }
        val isSvgFile = remember(file?.mimeType, lowerPath) {
            lowerPath.endsWith(".svg") ||
                (file?.mimeType?.contains("svg", ignoreCase = true) == true)
        }
        val supportsPreviewToggle = isMarkdownFile || isSvgFile

        // Auto-fresh host fetch on every open / openNonce bump (H-38)
        LaunchedEffect(host, cwd, path, openNonce, internalRetryNonce) {
            isLoading = true
            errorMessage = null
            chunkLocked = false
            isLoadingChunk = false
            loadedByteOffset = 0uL
            codeBuffer.clear()

            val outcome = store.readWorkspaceFileChunk(
                hostId = host,
                cwd = cwd,
                path = path,
            )
            when (outcome) {
                is OrbitScopedOutcome.Stale -> return@LaunchedEffect
                is OrbitScopedOutcome.Failure -> {
                    file = null
                    errorMessage = outcome.message
                    isLoading = false
                }
                is OrbitScopedOutcome.Success -> {
                    val loaded = outcome.value
                    file = loaded
                    loadedByteOffset = if (loaded.nextOffsetBytes > 0uL) {
                        loaded.nextOffsetBytes
                    } else {
                        loaded.content.toByteArray(Charsets.UTF_8).size.toULong()
                    }
                    if (loaded.contentKind == "text" && loaded.content.isNotEmpty()) {
                        val split = withContext(Dispatchers.Default) {
                            splitCodeContentToLines(loaded.content)
                        }
                        codeBuffer.applyInitialSplit(split, loaded.highlightedLines)
                    }
                    isLoading = false
                }
            }
        }

        // Immediate highlight + scroll-to around #L12-L40 target lines (H-14 / H-39)
        LaunchedEffect(file?.etag, startLine, endLine, showSourceMode, codeBuffer.lines.size) {
            val current = file ?: return@LaunchedEffect
            val targetStart = startLine?.takeIf { it > 0 } ?: return@LaunchedEffect
            if (current.contentKind != "text") return@LaunchedEffect
            if (isMarkdownFile && !showSourceMode) {
                // Jumping to an explicit line in a markdown file switches cleanly to Source so line highlight is visible.
                showSourceMode = true
                return@LaunchedEffect
            }
            val total = codeBuffer.lines.size
            if (total == 0) return@LaunchedEffect
            val clampedIdx = (targetStart - 1).coerceIn(0, total - 1)
            val lang = current.language
            if (!lang.equals("text", ignoreCase = true)) {
                val pages = codeBuffer.getUncoveredPages(clampedIdx - 40, clampedIdx + 80)
                for (pageIdx in pages) {
                    val slice = codeBuffer.buildPageCodeSlice(pageIdx)
                    if (slice.isEmpty()) {
                        codeBuffer.markPageHighlighted(pageIdx)
                    } else {
                        val hl = store.highlightWorkspaceCode(
                            language = lang,
                            code = slice,
                            maxLines = CODE_HIGHLIGHT_PAGE_LINES.toUInt(),
                        )
                        if (hl != null && hl.lines.isNotEmpty()) {
                            codeBuffer.applyHighlightedPage(pageIdx, hl.lines)
                        } else {
                            codeBuffer.markPageHighlighted(pageIdx)
                        }
                    }
                }
            }
            val scrollTarget = (clampedIdx - 3).coerceAtLeast(0)
            listState.scrollToItem(scrollTarget)
        }

        // Debounced 160-line viewport on-demand syntax highlighting + transparent >2 MiB streaming (H-39)
        LaunchedEffect(file?.etag, file?.language, showSourceMode, isLoading) {
            val current = file ?: return@LaunchedEffect
            if (isLoading || current.contentKind != "text") return@LaunchedEffect
            if ((isMarkdownFile || isSvgFile) && !showSourceMode) return@LaunchedEffect

            snapshotFlow {
                val info = listState.layoutInfo.visibleItemsInfo
                if (info.isEmpty()) {
                    0 to minOf(CODE_HIGHLIGHT_PAGE_LINES - 1, (codeBuffer.lines.size - 1).coerceAtLeast(0))
                } else {
                    info.first().index to info.last().index
                }
            }
                .distinctUntilChanged()
                .collect { (firstIdx, lastIdx) ->
                    delay(24L)
                    val latest = file ?: return@collect
                    val lang = latest.language
                    if (!lang.equals("text", ignoreCase = true) && codeBuffer.lines.isNotEmpty()) {
                        val uncovered = codeBuffer.getUncoveredPages(firstIdx, lastIdx + 40)
                        for (pageIdx in uncovered) {
                            val slice = codeBuffer.buildPageCodeSlice(pageIdx)
                            if (slice.isEmpty()) {
                                codeBuffer.markPageHighlighted(pageIdx)
                                continue
                            }
                            val hl = store.highlightWorkspaceCode(
                                language = lang,
                                code = slice,
                                maxLines = CODE_HIGHLIGHT_PAGE_LINES.toUInt(),
                            )
                            if (hl != null && hl.lines.isNotEmpty()) {
                                codeBuffer.applyHighlightedPage(pageIdx, hl.lines)
                            } else {
                                codeBuffer.markPageHighlighted(pageIdx)
                            }
                        }
                    }

                    // Transparent background > 2 MiB chunk continuation near tail (ZERO "Load Full" button!)
                    val etag = latest.etag?.trim().orEmpty()
                    val canStreamMore = latest.truncated &&
                        !isLoadingChunk &&
                        !chunkLocked &&
                        etag.isNotEmpty() &&
                        loadedByteOffset > 0uL &&
                        loadedByteOffset < FILE_CHUNK_TOTAL_CAP_BYTES &&
                        loadedByteOffset < latest.sizeBytes

                    val nearBottom = codeBuffer.lines.isEmpty() || lastIdx >= codeBuffer.lines.size - 80
                    if (canStreamMore && nearBottom) {
                        isLoadingChunk = true
                        try {
                            val offset = loadedByteOffset
                            val chunkOutcome = store.readWorkspaceFileChunk(
                                hostId = host,
                                cwd = cwd,
                                path = path,
                                offsetBytes = offset,
                                maxBytes = FILE_CHUNK_MAX_BYTES,
                                expectedEtag = etag,
                            )
                            if (chunkOutcome is OrbitScopedOutcome.Success) {
                                val currentView = file ?: return@collect
                                val merged = mergeWorkspaceFileChunkStrict(
                                    current = currentView,
                                    currentLoadedRawBytes = offset,
                                    chunk = chunkOutcome.value,
                                    expectedHostId = host,
                                    expectedCwd = cwd,
                                    expectedPath = path,
                                    expectedEtag = etag,
                                )
                                file = merged.mergedView
                                loadedByteOffset = merged.nextLoadedRawBytes
                                if (!merged.ok) {
                                    if (merged.etagMismatch && !etagAutoRetried) {
                                        etagAutoRetried = true
                                        internalRetryNonce += 1
                                    } else {
                                        chunkLocked = true
                                    }
                                } else {
                                    val tailOffset = codeBuffer.currentTailSliceOffset()
                                    val mergedText = merged.mergedView.content
                                    val tailSlice = if (tailOffset in 0..mergedText.length) {
                                        mergedText.substring(tailOffset)
                                    } else {
                                        ""
                                    }
                                    val tailSplit = withContext(Dispatchers.Default) {
                                        splitCodeContentToLines(tailSlice)
                                    }
                                    codeBuffer.appendTailSplit(mergedText, tailSplit)
                                }
                            } else if (chunkOutcome is OrbitScopedOutcome.Failure) {
                                chunkLocked = true
                            }
                        } finally {
                            isLoadingChunk = false
                        }
                    }
                }
        }

        Column(modifier = modifier) {
            if (showHeader) {
                val basename = path.substringAfterLast('/')
                val relativeDir = path.substringBeforeLast('/', "")
                val currentFile = file
                val metaLine = if (currentFile != null) {
                    val sizeText = formatFileBytes(currentFile.sizeBytes)
                    val kindLabel = when {
                        currentFile.contentKind == "image" ->
                            currentFile.mimeType?.substringAfter('/', "IMAGE")?.replace("+xml", "")?.uppercase() ?: "IMAGE"
                        currentFile.contentKind != "text" ->
                            (currentFile.mimeType ?: currentFile.contentKind).uppercase()
                        else -> currentFile.language
                    }
                    val lineSuffix = if (currentFile.contentKind == "text" && codeBuffer.lines.isNotEmpty()) {
                        " · " + stringResource(R.string.w2_tools_files_lines_count, codeBuffer.lines.size)
                    } else {
                        ""
                    }
                    "$kindLabel · $sizeText$lineSuffix"
                } else {
                    relativeDir.takeIf { it.isNotEmpty() }?.let { middleEllipsizePath(it, 48) }.orEmpty()
                }

                // Pure Read-Only Identity Header: optional < back (only from Explorer), filename, deduplicated subtitle, Preview/Source (MD/SVG only), Close
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.lg)
                        .padding(bottom = OrbitSpacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    if (showBackArrow && onBack != null) {
                        Box(
                            modifier = Modifier
                                .size(36.dp)
                                .clip(CircleShape)
                                .background(colors.subtleFill, CircleShape)
                                .clickable { onBack() },
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.ChevronLeft,
                                contentDescription = stringResource(R.string.w2_tools_files_back_a11y),
                                tint = colors.fgPrimary,
                                size = 18.dp,
                            )
                        }
                    }

                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(1.dp),
                    ) {
                        Text(
                            text = basename,
                            style = typography.bodySemiBold,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        if (metaLine.isNotEmpty()) {
                            Text(
                                text = metaLine,
                                style = typography.code,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        // Deduplicated relative directory subtitle only when file metadata replaced it above
                        if (currentFile != null && relativeDir.isNotEmpty()) {
                            Text(
                                text = middleEllipsizePath(relativeDir, 52),
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    if (supportsPreviewToggle && currentFile != null) {
                        val toggleShape = RoundedCornerShape(8.dp)
                        Row(
                            modifier = Modifier
                                .clip(toggleShape)
                                .background(colors.subtleFill, toggleShape)
                                .border(OrbitSpacing.hairline, colors.hairline, toggleShape)
                                .padding(2.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            listOf(
                                false to stringResource(R.string.w2_tools_files_preview_tab),
                                true to stringResource(R.string.w2_tools_files_source_tab),
                            ).forEach { (isSource, label) ->
                                val selected = showSourceMode == isSource
                                Box(
                                    modifier = Modifier
                                        .clip(RoundedCornerShape(6.dp))
                                        .background(if (selected) colors.elevated else Color.Transparent)
                                        .clickable {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            showSourceMode = isSource
                                        }
                                        .padding(horizontal = 8.dp, vertical = 4.dp),
                                ) {
                                    Text(
                                        text = label,
                                        style = typography.metaMedium,
                                        color = if (selected) colors.fgPrimary else colors.fgMuted,
                                        maxLines = 1,
                                    )
                                }
                            }
                        }
                    }

                    if (onClose != null) {
                        Box(
                            modifier = Modifier
                                .size(36.dp)
                                .clip(CircleShape)
                                .background(colors.subtleFill, CircleShape)
                                .clickable {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onClose()
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.nav_close),
                                tint = colors.fgSecondary,
                                size = 16.dp,
                            )
                        }
                    }
                }
                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
            }

            val current = file
            val bodySizeModifier = if (showHeader) {
                Modifier.fillMaxWidth().weight(1f)
            } else {
                Modifier.fillMaxWidth().heightIn(min = 180.dp, max = 420.dp)
            }
            when {
                isLoading -> {
                    Box(
                        modifier = bodySizeModifier,
                        contentAlignment = Alignment.Center,
                    ) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(22.dp),
                            strokeWidth = 2.dp,
                            color = colors.fgSecondary,
                        )
                    }
                }
                current == null -> {
                    Box(
                        modifier = bodySizeModifier.padding(OrbitSpacing.xl),
                        contentAlignment = Alignment.Center,
                    ) {
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.TriangleAlert,
                                contentDescription = null,
                                tint = colors.dangerRemoved,
                                size = 24.dp,
                            )
                            Text(
                                text = errorMessage ?: stringResource(R.string.w2_tools_files_unavailable),
                                style = typography.subhead,
                                color = colors.fgSecondary,
                                textAlign = TextAlign.Center,
                            )
                        }
                    }
                }
                isSvgFile && !showSourceMode -> {
                    val svgText = remember(current.content, current.contentKind) {
                        val raw = if (current.contentKind == "image") {
                            runCatching {
                                String(Base64.decode(current.content, Base64.DEFAULT), Charsets.UTF_8)
                            }.getOrDefault("")
                        } else {
                            current.content
                        }
                        sanitizeSvgForStaticPreview(raw)
                    }
                    if (svgText.isNotEmpty()) {
                        val svgHtml = remember(svgText, colors.isDark) {
                            buildSvgPreviewHtml(svgText, colors.isDark)
                        }
                        SafeSvgStaticPreview(
                            htmlTag = svgHtml,
                            modifier = bodySizeModifier,
                        )
                    } else {
                        BinaryOrUnavailableFileNotice(
                            filename = path.substringAfterLast('/'),
                            sizeText = formatFileBytes(current.sizeBytes),
                            notice = stringResource(R.string.w2_tools_files_binary_notice),
                            modifier = bodySizeModifier,
                        )
                    }
                }
                current.contentKind == "image" -> {
                    var decodedBitmap by remember(current.etag, current.content.length) {
                        mutableStateOf<ImageBitmap?>(null)
                    }
                    var decoding by remember(current.etag, current.content.length) {
                        mutableStateOf(!current.truncated && current.content.isNotEmpty())
                    }
                    LaunchedEffect(current.etag, current.content) {
                        if (current.truncated || current.content.isEmpty()) {
                            decodedBitmap = null
                            decoding = false
                            return@LaunchedEffect
                        }
                        decoding = true
                        decodedBitmap = withContext(Dispatchers.Default) {
                            runCatching {
                                val bytes = Base64.decode(current.content, Base64.DEFAULT)
                                decodeSampledImageBytes(bytes)
                            }.getOrNull()
                        }
                        decoding = false
                    }
                    Box(
                        modifier = bodySizeModifier
                            .background(colors.code)
                            .padding(OrbitSpacing.lg),
                        contentAlignment = Alignment.Center,
                    ) {
                        val readyBitmap = decodedBitmap
                        when {
                            decoding -> CircularProgressIndicator(
                                modifier = Modifier.size(22.dp),
                                strokeWidth = 2.dp,
                                color = colors.fgSecondary,
                            )
                            readyBitmap != null -> Image(
                                bitmap = readyBitmap,
                                contentDescription = path.substringAfterLast('/'),
                                contentScale = ContentScale.Fit,
                                modifier = Modifier
                                    .fillMaxSize()
                                    .clip(RoundedCornerShape(10.dp)),
                            )
                            else -> BinaryOrUnavailableFileNotice(
                                filename = path.substringAfterLast('/'),
                                sizeText = formatFileBytes(current.sizeBytes),
                                notice = stringResource(R.string.w2_tools_files_image_too_large),
                            )
                        }
                    }
                }
                current.contentKind != "text" -> {
                    BinaryOrUnavailableFileNotice(
                        filename = path.substringAfterLast('/'),
                        sizeText = formatFileBytes(current.sizeBytes),
                        notice = stringResource(R.string.w2_tools_files_binary_notice),
                        modifier = bodySizeModifier,
                    )
                }
                isMarkdownFile && !showSourceMode -> {
                    val blocks = remember(current.content, current.markdownBlocks) {
                        if (current.markdownBlocks.isNotEmpty()) {
                            current.markdownBlocks
                        } else {
                            runCatching { parseMarkdownPreview(current.content, false) }.getOrDefault(emptyList())
                        }
                    }
                    Column(
                        modifier = bodySizeModifier
                            .background(colors.canvas)
                            .verticalScroll(rememberScrollState())
                            .padding(OrbitSpacing.lg),
                    ) {
                        MarkdownBlocks(blocks = blocks, fallbackText = current.content)
                    }
                }
                else -> {
                    // Virtualized Full-File Code Viewer (`H-35`, `H-39`, `P0-3`):
                    // Direct vertical LazyColumn with sheet-safe synchronized horizontal pan
                    // (ZERO shared ScrollState snap-to-0 trap!) + adaptive line-number gutter + #L range highlight.
                    val totalLineCount = codeBuffer.lines.size
                    val lineDigits = remember(totalLineCount) {
                        maxOf(3, totalLineCount.coerceAtLeast(1).toString().length)
                    }
                    val gutterWidthDp: Dp = remember(lineDigits) {
                        (lineDigits * 8 + 16).dp
                    }
                    val focusStart = startLine?.takeIf { it > 0 } ?: 0
                    val focusEnd = if (focusStart > 0) maxOf(focusStart, endLine ?: focusStart) else 0
                    val focusBg = colors.info.copy(alpha = if (colors.isDark) 0.18f else 0.11f)

                    LazyColumn(
                        state = listState,
                        modifier = bodySizeModifier
                            .background(colors.code)
                            .orbitSyncedHorizontalPanContainer(codePanState),
                        contentPadding = PaddingValues(vertical = OrbitSpacing.sm),
                    ) {
                        itemsIndexed(
                            items = codeBuffer.lines,
                            key = { idx, _ -> idx },
                            contentType = { _, _ -> "code_line" },
                        ) { idx, rawLine ->
                            val lineNum = idx + 1
                            val isFocused = focusStart > 0 && lineNum in focusStart..focusEnd
                            val tokens = codeBuffer.highlightedByIndex[idx]
                            VirtualizedCodeLineRow(
                                lineNumber = lineNum,
                                lineDigits = lineDigits,
                                gutterWidth = gutterWidthDp,
                                rawLine = rawLine,
                                tokens = tokens,
                                focused = isFocused,
                                focusBg = focusBg,
                                horizontalPanState = codePanState,
                            )
                        }

                        if (isLoadingChunk) {
                            item(key = "chunk_spinner", contentType = "chunk_spinner") {
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = OrbitSpacing.md),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(16.dp),
                                        strokeWidth = 2.dp,
                                        color = colors.fgMuted,
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun VirtualizedCodeLineRow(
    lineNumber: Int,
    lineDigits: Int,
    gutterWidth: Dp,
    rawLine: String,
    tokens: List<FfiHighlightedToken>?,
    focused: Boolean,
    focusBg: Color,
    horizontalPanState: OrbitSyncedHorizontalPanState,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val fgPrimary = colors.fgPrimary
    val isDark = colors.isDark

    val displayPlain = remember(rawLine) {
        if (rawLine.length > CODE_MAX_DISPLAY_LINE_CHARS) {
            clipSafeUtf16(rawLine, CODE_MAX_DISPLAY_LINE_CHARS) + "…"
        } else {
            rawLine
        }
    }
    val styledLine = remember(tokens, fgPrimary, isDark) {
        tokens?.let { buildHighlightedCodeAnnotated(it, fgPrimary, isDark) }
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .background(if (focused) focusBg else Color.Transparent)
            .padding(vertical = 1.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Text(
            text = lineNumber.toString().padStart(lineDigits, ' '),
            style = typography.code,
            color = if (focused) colors.info else colors.fgMuted,
            fontWeight = if (focused) FontWeight.SemiBold else FontWeight.Normal,
            textAlign = TextAlign.End,
            maxLines = 1,
            softWrap = false,
            modifier = Modifier
                .width(gutterWidth)
                .padding(end = OrbitSpacing.sm),
        )
        Box(
            modifier = Modifier
                .weight(1f)
                .orbitSyncedHorizontalPanViewport(horizontalPanState),
        ) {
            if (styledLine != null) {
                Text(
                    text = styledLine,
                    style = typography.code,
                    maxLines = 1,
                    softWrap = false,
                    modifier = Modifier.padding(end = OrbitSpacing.md),
                )
            } else {
                Text(
                    text = displayPlain,
                    style = typography.code,
                    color = fgPrimary,
                    maxLines = 1,
                    softWrap = false,
                    modifier = Modifier.padding(end = OrbitSpacing.md),
                )
            }
        }
    }
}

@Composable
private fun BinaryOrUnavailableFileNotice(
    filename: String,
    sizeText: String,
    notice: String,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Box(
        modifier = modifier
            .heightIn(min = 180.dp)
            .padding(OrbitSpacing.xl),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            OrbitLucideIcon(
                iconRes = orbitSemanticFileLucideIcon(filename),
                contentDescription = null,
                tint = colors.fgMuted,
                size = 28.dp,
            )
            Text(
                text = "$filename · $sizeText",
                style = typography.subheadMedium,
                color = colors.fgPrimary,
                textAlign = TextAlign.Center,
            )
            Text(
                text = notice,
                style = typography.meta,
                color = colors.fgMuted,
                textAlign = TextAlign.Center,
            )
        }
    }
}

@SuppressLint("ClickableViewAccessibility")
@Composable
private fun SafeSvgStaticPreview(
    htmlTag: String,
    modifier: Modifier = Modifier,
) {
    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            WebView(ctx).apply {
                layoutParams = ViewGroup.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                )
                setBackgroundColor(AndroidColor.TRANSPARENT)
                settings.javaScriptEnabled = false
                settings.allowFileAccess = false
                settings.allowContentAccess = false
                settings.blockNetworkLoads = true
                settings.blockNetworkImage = true
                settings.setSupportZoom(true)
                settings.builtInZoomControls = true
                settings.displayZoomControls = false
                settings.loadWithOverviewMode = true
                settings.useWideViewPort = true
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(
                        view: WebView?,
                        request: WebResourceRequest?,
                    ): Boolean = true

                    override fun shouldInterceptRequest(
                        view: WebView?,
                        request: WebResourceRequest?,
                    ): WebResourceResponse? {
                        val scheme = request?.url?.scheme?.lowercase()
                        return if (scheme == "data" || scheme == "about") {
                            null
                        } else {
                            WebResourceResponse("text/plain", "UTF-8", ByteArrayInputStream(ByteArray(0)))
                        }
                    }
                }
                tag = htmlTag
                loadDataWithBaseURL(null, htmlTag, "text/html", "UTF-8", null)
            }
        },
        update = { web ->
            if (web.tag != htmlTag) {
                web.tag = htmlTag
                web.loadDataWithBaseURL(null, htmlTag, "text/html", "UTF-8", null)
            }
        },
        onRelease = { web ->
            web.stopLoading()
            web.loadUrl("about:blank")
            web.removeAllViews()
            web.destroy()
        },
    )
}
