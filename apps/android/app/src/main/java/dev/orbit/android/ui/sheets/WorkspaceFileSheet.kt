package dev.orbit.android.ui.sheets

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.BitmapFactory
import android.graphics.Color as AndroidColor
import android.text.format.Formatter
import android.util.Base64
import android.view.MotionEvent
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
import androidx.compose.ui.graphics.luminance
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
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
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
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
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.highlightWorkspaceCode
import dev.orbit.android.store.readWorkspaceFileChunk
import dev.orbit.android.ui.stage.MarkdownBlocks
import dev.orbit.android.ui.stage.OrbitNativeMediaDialog
import dev.orbit.android.ui.stage.OrbitNativeMediaKind
import dev.orbit.android.ui.stage.OrbitNativeMediaRequest
import dev.orbit.android.ui.stage.OrbitPromptImageCache
import dev.orbit.android.ui.stage.PromptGalleryItem
import dev.orbit.android.ui.stage.PromptGalleryRequest
import dev.orbit.android.ui.stage.PromptImageGalleryDialog
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import dev.orbit.android.ui.theme.orbitSemanticFileLucideIcon
import dev.orbit.android.ui.theme.parseHexColor
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import java.io.ByteArrayInputStream
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiHighlightedLine
import uniffi.orbit_ffi_uniffi.FfiHighlightedToken
import uniffi.orbit_ffi_uniffi.FfiRichBlock
import uniffi.orbit_ffi_uniffi.FfiWorkspaceFile
import uniffi.orbit_ffi_uniffi.parseMarkdownPreview

private const val CODE_HIGHLIGHT_PAGE_LINES = 160
internal const val CODE_MAX_DISPLAY_LINE_CHARS = 2048
private const val CODE_MAX_HIGHLIGHT_LINE_CHARS = 4096
private val FILE_CHUNK_MAX_BYTES = 2uL * 1024uL * 1024uL
private val FILE_CHUNK_TOTAL_CAP_BYTES = 16uL * 1024uL * 1024uL
private const val MAX_IMAGE_DECODE_DIMENSION_PX = 2048

private val SVG_SCRIPT_TAG_REGEX = Regex("(?is)<script[^>]*>.*?</script>")
private val SVG_FOREIGN_OBJECT_REGEX = Regex("(?is)<foreignObject[^>]*>.*?</foreignObject>")
private val SVG_DOUBLE_QUOTED_HANDLER_REGEX = Regex("(?i)\\son[a-z]+\\s*=\\s*\"[^\"]*\"")
private val SVG_SINGLE_QUOTED_HANDLER_REGEX = Regex("(?i)\\son[a-z]+\\s*=\\s*'[^']*'")
private val SVG_JS_SCHEME_REGEX = Regex("(?i)javascript:")
private val OrbitCompactActionRipple = ripple(bounded = true)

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

private val MIN_HIDDEN_NOISE_DIR_LEN = HIDDEN_NOISE_DIRS.minOf { it.length }
private val MAX_HIDDEN_NOISE_DIR_LEN = HIDDEN_NOISE_DIRS.maxOf { it.length }

@Immutable
private data class WorkspaceFileScopedState(
    val hostId: String?,
    val activeCwd: String,
    val workspaceFiles: List<String>,
)

private fun OrbitUiState.toWorkspaceFileScopedState(): WorkspaceFileScopedState =
    WorkspaceFileScopedState(
        hostId = selectedHostId,
        activeCwd = activeCwd,
        workspaceFiles = workspaceFiles,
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
    val endsWithNewline: Boolean,
)

private data class ChunkMergeResult(
    val ok: Boolean,
    val etagMismatch: Boolean,
    val binaryTail: Boolean,
    val mergedView: FfiWorkspaceFile,
    val nextLoadedRawBytes: ULong,
)

private data class AsyncMarkdownPreviewState(
    val isParsing: Boolean,
    val blocks: List<FfiRichBlock>,
    val fallbackText: String,
)

private data class AsyncSvgPreviewState(
    val isPreparing: Boolean,
    val svgHtml: String,
)

internal fun clipSafeUtf16(raw: String, maxChars: Int): String {
    if (raw.length <= maxChars) return raw
    var end = maxChars
    if (end > 0 && Character.isHighSurrogate(raw[end - 1])) {
        end -= 1
    }
    return raw.substring(0, end)
}

internal fun Color.toCssHex(): String =
    String.format(Locale.US, "#%06X", toArgb() and 0x00FFFFFF)

/**
 * Generates stable unique `LazyColumn`/`LazyRow` keys without encoding mutable list indices
 * on unique items, while appending `#N` only when duplicate keys appear in a snapshot.
 */
internal inline fun buildStableUniqueKeys(
    count: Int,
    baseKeyAt: (Int) -> String,
): List<String> {
    if (count <= 0) return emptyList()
    val seen = HashMap<String, Int>(count)
    val result = ArrayList<String>(count)
    for (i in 0 until count) {
        val base = baseKeyAt(i)
        val occ = seen[base] ?: 0
        seen[base] = occ + 1
        result.add(if (occ == 0) base else "$base#$occ")
    }
    return result
}

/**
 * Shared grouped-card outer-stroke surface for virtualized `LazyColumn` rows (`A22-03`).
 * Renders top/bottom rounded corners on first/last items and continuous hairline side strokes
 * with zero per-row full-border double lines.
 */
internal fun Modifier.orbitGroupedCardRowSurface(
    isFirst: Boolean,
    isLast: Boolean,
    cornerRadius: Dp = 14.dp,
    backgroundColor: Color,
    borderColor: Color,
): Modifier {
    val rowShape = when {
        isFirst && isLast -> RoundedCornerShape(cornerRadius)
        isFirst -> RoundedCornerShape(topStart = cornerRadius, topEnd = cornerRadius)
        isLast -> RoundedCornerShape(bottomStart = cornerRadius, bottomEnd = cornerRadius)
        else -> RoundedCornerShape(0.dp)
    }
    return this
        .fillMaxWidth()
        .clip(rowShape)
        .background(backgroundColor, rowShape)
        .then(
            if (isFirst && isLast) {
                Modifier.border(OrbitSpacing.hairline, borderColor, rowShape)
            } else {
                Modifier.drawWithContent {
                    drawContent()
                    val strokePx = OrbitSpacing.hairline.toPx()
                    if (size.width <= strokePx || size.height <= 0f) return@drawWithContent
                    val half = strokePx / 2f
                    val radiusPx = cornerRadius.toPx()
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
        )
}

/**
 * Compact `32.dp` visual circular icon action centered inside a full `48.dp` Material 3 touch target
 * with bounded circular ripple (`A22-09`).
 */
@Composable
internal fun OrbitCompactIconAction(
    iconRes: Int,
    contentDescription: String,
    tint: Color,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    containerColor: Color = Color.Transparent,
    visualSize: Dp = 32.dp,
    iconSize: Dp = 14.dp,
    enabled: Boolean = true,
) {
    val interactionSource = remember { MutableInteractionSource() }
    val resolvedTint = if (enabled) tint else tint.copy(alpha = 0.45f)
    Box(
        modifier = modifier
            .size(OrbitSpacing.touchTarget)
            .semantics(mergeDescendants = true) {
                this.contentDescription = contentDescription
            }
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                enabled = enabled,
                role = Role.Button,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .size(visualSize)
                .clip(CircleShape)
                .background(containerColor, CircleShape)
                .indication(interactionSource, OrbitCompactActionRipple),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = iconRes,
                contentDescription = null,
                tint = resolvedTint,
                size = iconSize,
            )
        }
    }
}

private fun splitCodeContentToLines(content: String): SplitCodeMetrics {
    if (content.isEmpty()) return SplitCodeMetrics(emptyList(), endsWithNewline = false)
    val lines = ArrayList<String>(256)
    var lineStart = 0
    val len = content.length
    var i = 0
    while (i < len) {
        if (content[i] == '\n') {
            val lineEnd = if (i > lineStart && content[i - 1] == '\r') i - 1 else i
            lines.add(content.substring(lineStart, lineEnd))
            lineStart = i + 1
        }
        i += 1
    }
    if (lineStart < len) {
        lines.add(content.substring(lineStart, len))
    }
    return SplitCodeMetrics(
        lines = lines,
        endsWithNewline = content[len - 1] == '\n',
    )
}

private fun isHiddenOrNoiseFilePath(relPath: String): Boolean {
    val len = relPath.length
    var start = 0
    while (start < len) {
        val slash = relPath.indexOf('/', start)
        val end = if (slash >= 0) slash else len
        if (end > start) {
            val isDirSegment = slash >= 0
            // Hide dot-directories by default, while keeping root dotfiles (.gitignore, .env) visible.
            if (isDirSegment && relPath[start] == '.') return true
            val segLen = end - start
            if (segLen == 9 && relPath.regionMatches(start, ".DS_Store", 0, 9)) return true
            if (segLen in MIN_HIDDEN_NOISE_DIR_LEN..MAX_HIDDEN_NOISE_DIR_LEN) {
                val seg = relPath.substring(start, end)
                if (seg in HIDDEN_NOISE_DIRS) return true
            }
        }
        if (slash < 0) break
        start = slash + 1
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

private fun formatFileBytes(context: Context, bytes: ULong): String {
    val clamped = bytes.coerceAtMost(Long.MAX_VALUE.toULong()).toLong()
    return Formatter.formatShortFileSize(context, clamped)
}

private fun mergeWorkspaceFileChunkStrict(
    current: FfiWorkspaceFile,
    currentLoadedRawBytes: ULong,
    chunk: FfiWorkspaceFile,
    expectedHostId: String,
    expectedCwd: String,
    expectedPath: String,
    expectedEtag: String,
    appendContent: Boolean = true,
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
        content = if (appendContent) current.content + chunk.content else current.content,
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
 * - Supports O(newChunk) tail append for > 2 MiB streaming continuation without re-splitting
 *   or O(N²) string concatenation (`A22-04`).
 * - Upgrades visible 160-line pages with on-demand Rust syntax highlighting in-place (zero scroll jump).
 */
private class OrbitVirtualCodeBuffer {
    val lines = mutableStateListOf<String>()
    val highlightedByIndex = mutableStateMapOf<Int, List<FfiHighlightedToken>>()
    private val highlightedPages = HashSet<Int>()
    private val contentChunks = ArrayList<String>()
    private var endsWithNewline: Boolean = false

    fun clear() {
        lines.clear()
        highlightedByIndex.clear()
        highlightedPages.clear()
        contentChunks.clear()
        endsWithNewline = false
    }

    fun applyInitialSplit(
        rawContent: String,
        split: SplitCodeMetrics,
        initialHighlighted: List<FfiHighlightedLine>,
    ) {
        lines.clear()
        lines.addAll(split.lines)
        contentChunks.clear()
        if (rawContent.isNotEmpty()) {
            contentChunks.add(rawContent)
        }
        endsWithNewline = split.endsWithNewline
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

    fun tailCarryLine(): String? =
        if (lines.isEmpty() || endsWithNewline) null else lines[lines.lastIndex]

    fun appendChunkSplit(
        chunkContent: String,
        mergedWithCarryLine: Boolean,
        tailSplit: SplitCodeMetrics,
    ) {
        if (chunkContent.isNotEmpty()) {
            contentChunks.add(chunkContent)
        }
        if (lines.isEmpty()) {
            lines.addAll(tailSplit.lines)
            endsWithNewline = tailSplit.endsWithNewline
            return
        }
        if (mergedWithCarryLine) {
            if (tailSplit.lines.isNotEmpty()) {
                val prevIdx = lines.lastIndex
                val firstNewLine = tailSplit.lines[0]
                if (firstNewLine != lines[prevIdx]) {
                    lines[prevIdx] = firstNewLine
                    highlightedPages.remove(prevIdx / CODE_HIGHLIGHT_PAGE_LINES)
                    highlightedByIndex.remove(prevIdx)
                }
                if (tailSplit.lines.size > 1) {
                    lines.addAll(tailSplit.lines.subList(1, tailSplit.lines.size))
                }
            }
        } else if (tailSplit.lines.isNotEmpty()) {
            lines.addAll(tailSplit.lines)
        }
        if (chunkContent.isNotEmpty()) {
            endsWithNewline = tailSplit.endsWithNewline
        }
    }

    fun snapshotChunks(): List<String> = contentChunks.toList()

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

private fun joinChunksOnWorker(chunks: List<String>, fallback: String): String {
    if (chunks.isEmpty()) return fallback
    if (chunks.size == 1) return chunks[0]
    var totalLen = 0
    for (c in chunks) totalLen += c.length
    val sb = StringBuilder(totalLen)
    for (c in chunks) sb.append(c)
    return sb.toString()
}

private fun wcagContrastRatio(fg: Color, bg: Color): Float {
    val l1 = fg.luminance()
    val l2 = bg.luminance()
    val lighter = maxOf(l1, l2)
    val darker = minOf(l1, l2)
    return (lighter + 0.05f) / (darker + 0.05f)
}

private fun resolveHighlightTokenColor(
    token: FfiHighlightedToken,
    fallbackFg: Color,
    surfaceBg: Color,
    isDark: Boolean,
): Color {
    val packed = if (isDark) {
        token.fgRgb
    } else if (token.lightFgRgb != 0u) {
        token.lightFgRgb
    } else {
        token.fgRgb
    }
    val parsed = if (packed != 0u) {
        Color(0xFF000000L or (packed.toLong() and 0x00FFFFFFL))
    } else {
        val rawHex = if (isDark) {
            token.fgHex
        } else {
            token.lightFgHex?.takeIf { it.isNotBlank() } ?: token.fgHex
        }
        parseHexColor(rawHex, fallbackFg)
    }
    if (wcagContrastRatio(parsed, surfaceBg) >= 4.5f) {
        return parsed
    }
    var low = 0f
    var high = 1f
    var best = fallbackFg
    for (step in 0 until 6) {
        val mid = (low + high) * 0.5f
        val candidate = Color(
            red = parsed.red + (fallbackFg.red - parsed.red) * mid,
            green = parsed.green + (fallbackFg.green - parsed.green) * mid,
            blue = parsed.blue + (fallbackFg.blue - parsed.blue) * mid,
            alpha = parsed.alpha,
        )
        if (wcagContrastRatio(candidate, surfaceBg) >= 4.5f) {
            best = candidate
            high = mid
        } else {
            low = mid
        }
    }
    return best
}

private fun buildHighlightedCodeAnnotated(
    tokens: List<FfiHighlightedToken>,
    fallbackFg: Color,
    surfaceBg: Color,
    isDark: Boolean,
): AnnotatedString = buildAnnotatedString {
    var remaining = CODE_MAX_DISPLAY_LINE_CHARS
    for (tok in tokens) {
        if (remaining <= 0) {
            append('…')
            break
        }
        val clipped = tok.text.length > remaining
        val text = if (clipped) clipSafeUtf16(tok.text, remaining) else tok.text
        pushStyle(
            SpanStyle(
                color = resolveHighlightTokenColor(tok, fallbackFg, surfaceBg, isDark),
                fontWeight = if (tok.bold) FontWeight.SemiBold else FontWeight.Normal,
                fontStyle = if (tok.italic) FontStyle.Italic else FontStyle.Normal,
            ),
        )
        append(text)
        pop()
        remaining -= text.length
        if (clipped) {
            append('…')
            break
        }
    }
}

private fun sanitizeSvgForStaticPreview(rawSvg: String): String {
    var cleaned = rawSvg
        .replace(SVG_SCRIPT_TAG_REGEX, "")
        .replace(SVG_FOREIGN_OBJECT_REGEX, "")
        .replace(SVG_DOUBLE_QUOTED_HANDLER_REGEX, "")
        .replace(SVG_SINGLE_QUOTED_HANDLER_REGEX, "")
        .replace(SVG_JS_SCHEME_REGEX, "")
    if (!cleaned.contains("<svg", ignoreCase = true)) {
        cleaned = ""
    }
    return cleaned
}

private fun buildSvgPreviewHtml(svgMarkup: String, bgHex: String, fgHex: String): String {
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
 * Projects only `(selectedHostId, activeCwd, workspaceFiles)` so 20–40 Hz streaming chat updates
 * do not recompose the open file explorer or preview (`A22`).
 */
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
    val initialScoped = remember(store) { ui.toWorkspaceFileScopedState() }
    val scopedFlow = remember(store) {
        store.state
            .map { it.toWorkspaceFileScopedState() }
            .distinctUntilChanged()
    }
    val scoped by scopedFlow.collectAsStateWithLifecycle(initialValue = initialScoped)
    val latestOnClose by rememberUpdatedState(onClose)
    val stableOnClose = remember { { latestOnClose() } }

    WorkspaceFileSheetBody(
        scoped = scoped,
        store = store,
        initialFilePath = initialFilePath,
        initialStartLine = initialStartLine,
        initialEndLine = initialEndLine,
        openNonce = openNonce,
        onClose = stableOnClose,
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun WorkspaceFileSheetBody(
    scoped: WorkspaceFileScopedState,
    store: OrbitAndroidStore,
    initialFilePath: String?,
    initialStartLine: Int?,
    initialEndLine: Int?,
    openNonce: Int,
    onClose: () -> Unit,
) {
    val host = scoped.hostId
    LaunchedEffect(host) {
        if (host == null) onClose()
    }
    if (host == null) return

    val activeCwd = scoped.activeCwd
    val workspaceFiles = scoped.workspaceFiles
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val density = LocalDensity.current
    val isHighFontScale = density.fontScale >= 1.35f
    val keyboardController = LocalSoftwareKeyboardController.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    key(host, activeCwd) {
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

        LaunchedEffect(host, activeCwd) {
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
                        cwd = activeCwd,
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
                    val hiddenCount = remember(workspaceFiles) {
                        workspaceFiles.count { isHiddenOrNoiseFilePath(it) }
                    }
                    val visibleCount = (workspaceFiles.size - if (showHidden) 0 else hiddenCount).coerceAtLeast(0)
                    val normalizedQuery = remember(filterQuery) { filterQuery.trim().lowercase() }
                    val isSearching = normalizedQuery.isNotEmpty()

                    val searchMatches = remember(workspaceFiles, normalizedQuery, showHidden) {
                        if (normalizedQuery.isEmpty()) {
                            emptyList()
                        } else {
                            val includeHidden = showHidden || normalizedQuery.startsWith(".")
                            workspaceFiles
                                .asSequence()
                                .filter { p ->
                                    (includeHidden || !isHiddenOrNoiseFilePath(p)) &&
                                        p.lowercase().contains(normalizedQuery)
                                }
                                .distinct()
                                .toList()
                        }
                    }

                    val directoryEntries = remember(workspaceFiles, directory, showHidden) {
                        buildDirectoryTreeEntries(workspaceFiles, directory, showHidden)
                    }
                    val directoryEntryKeys = remember(directoryEntries) {
                        buildStableUniqueKeys(directoryEntries.size) { directoryEntries[it].key }
                    }

                    val crumbs = remember(activeCwd, directory) {
                        buildExplorerBreadcrumbs(activeCwd, directory)
                    }
                    val crumbScroll = rememberScrollState()
                    LaunchedEffect(directory, activeCwd) {
                        crumbScroll.animateScrollTo(crumbScroll.maxValue)
                    }

                    // Clean Single-Bar Header: Title + Count + Close (NO multi-tab bar, NO left < button)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = OrbitSpacing.lg)
                            .padding(bottom = OrbitSpacing.xs),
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
                                modifier = Modifier.semantics { heading() },
                            )
                            Text(
                                text = stringResource(
                                    R.string.w2_tools_files_header_summary,
                                    OrbitFormatters.shortPath(activeCwd),
                                    visibleCount,
                                ),
                                style = typography.meta,
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.MiddleEllipsis,
                            )
                        }
                        FilledTonalIconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onClose()
                            },
                            shape = CircleShape,
                            colors = IconButtonDefaults.filledTonalIconButtonColors(
                                containerColor = colors.subtleFill,
                                contentColor = colors.fgSecondary,
                            ),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.nav_close),
                                size = OrbitSpacing.iconSm,
                            )
                        }
                    }

                    // Search Bar + Optional Hidden Dot-Dir Toggle
                    val searchField: @Composable (Modifier) -> Unit = { fieldModifier ->
                        val searchShape = RoundedCornerShape(10.dp)
                        Box(
                            modifier = fieldModifier.heightIn(min = OrbitSpacing.touchTarget),
                            contentAlignment = Alignment.CenterStart,
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 40.dp)
                                    .clip(searchShape)
                                    .background(colors.elevated, searchShape)
                                    .border(OrbitSpacing.hairline, colors.hairline, searchShape)
                                    .padding(
                                        start = OrbitSpacing.md,
                                        end = if (filterQuery.isNotEmpty()) 44.dp else OrbitSpacing.md,
                                        top = OrbitSpacing.sm,
                                        bottom = OrbitSpacing.sm,
                                    ),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Search,
                                    contentDescription = null,
                                    tint = colors.fgTertiary,
                                    size = 15.dp,
                                )
                                Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                                    if (filterQuery.isEmpty()) {
                                        Text(
                                            text = stringResource(R.string.w2_tools_files_filter_placeholder),
                                            style = typography.subhead,
                                            color = colors.fgTertiary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                    BasicTextField(
                                        value = filterQuery,
                                        onValueChange = { filterQuery = it },
                                        singleLine = true,
                                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                                        keyboardActions = KeyboardActions(
                                            onSearch = { keyboardController?.hide() },
                                        ),
                                        textStyle = typography.subhead.copy(color = colors.fgPrimary),
                                        cursorBrush = SolidColor(colors.primary),
                                        modifier = Modifier.fillMaxWidth(),
                                    )
                                }
                            }
                            if (filterQuery.isNotEmpty()) {
                                OrbitCompactIconAction(
                                    iconRes = OrbitLucideIcons.X,
                                    contentDescription = stringResource(R.string.w2_tools_files_clear_search_a11y),
                                    tint = colors.fgTertiary,
                                    iconSize = 14.dp,
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        filterQuery = ""
                                    },
                                    modifier = Modifier.align(Alignment.CenterEnd),
                                )
                            }
                        }
                    }

                    val hiddenToggle: @Composable () -> Unit = {
                        val pillShape = CircleShape
                        Box(
                            modifier = Modifier
                                .minimumInteractiveComponentSize()
                                .heightIn(min = 40.dp)
                                .clip(pillShape)
                                .background(
                                    if (showHidden) colors.primary else colors.elevated,
                                    pillShape,
                                )
                                .border(OrbitSpacing.hairline, colors.hairline, pillShape)
                                .toggleable(
                                    value = showHidden,
                                    role = Role.Switch,
                                    onValueChange = { next ->
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        showHidden = next
                                    },
                                )
                                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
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
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    if (isHighFontScale && hiddenCount > 0) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = OrbitSpacing.lg)
                                .padding(bottom = OrbitSpacing.xs),
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        ) {
                            searchField(Modifier.fillMaxWidth())
                            hiddenToggle()
                        }
                    } else {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = OrbitSpacing.lg)
                                .padding(bottom = OrbitSpacing.xs),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        ) {
                            searchField(Modifier.weight(1f))
                            if (hiddenCount > 0) {
                                hiddenToggle()
                            }
                        }
                    }

                    // Minimalist Inline Breadcrumb Trail (`~ / Code / orbit`, NO left `<` back button)
                    if (!isSearching) {
                        val fadeColor = colors.groupedCanvas
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = OrbitSpacing.lg)
                                .padding(bottom = OrbitSpacing.xs)
                                .drawWithContent {
                                    drawContent()
                                    val fadeWidthPx = 20.dp.toPx().coerceAtMost(size.width)
                                    if (fadeWidthPx > 0f && size.height > 0f) {
                                        drawRect(
                                            brush = Brush.horizontalGradient(
                                                colors = listOf(Color.Transparent, fadeColor),
                                                startX = size.width - fadeWidthPx,
                                                endX = size.width,
                                            ),
                                            topLeft = Offset(size.width - fadeWidthPx, 0f),
                                            size = Size(fadeWidthPx, size.height),
                                        )
                                    }
                                }
                                .orbitHorizontalScrollDrawerArbitration(crumbScroll)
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
                                        color = colors.fgTertiary,
                                        modifier = Modifier.padding(horizontal = 2.dp),
                                    )
                                }
                                val canTap = !isLast && crumb.targetDir != null
                                if (canTap) {
                                    Box(
                                        modifier = Modifier
                                            .minimumInteractiveComponentSize()
                                            .heightIn(min = 32.dp)
                                            .clip(RoundedCornerShape(6.dp))
                                            .clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                directory = crumb.targetDir.orEmpty()
                                            }
                                            .padding(horizontal = 6.dp, vertical = 6.dp),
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
                                        color = if (isLast) colors.fgPrimary else colors.fgTertiary,
                                        maxLines = 1,
                                        modifier = Modifier.padding(horizontal = 4.dp, vertical = 6.dp),
                                    )
                                }
                            }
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
                                        tint = colors.fgTertiary,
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
                                item(key = "search_count", contentType = "search_count") {
                                    Text(
                                        text = stringResource(R.string.w2_tools_files_search_count, searchMatches.size),
                                        style = typography.metaMedium,
                                        color = colors.fgTertiary,
                                        modifier = Modifier.padding(start = OrbitSpacing.xs, bottom = OrbitSpacing.xs),
                                    )
                                }
                                itemsIndexed(
                                    items = searchMatches,
                                    key = { _, matchPath -> "sf:$matchPath" },
                                    contentType = { _, _ -> "search_file_row" },
                                ) { _, matchPath ->
                                    val basename = matchPath.substringAfterLast('/')
                                    val parentDir = matchPath.substringBeforeLast('/', "")
                                    OrbitGroupedInsetCard(cornerRadius = 12.dp) {
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = OrbitSpacing.touchTarget)
                                                .semantics(mergeDescendants = true) {}
                                                .clickable(role = Role.Button) {
                                                    keyboardController?.hide()
                                                    haptics.perform(OrbitHapticTier.SELECTION)
                                                    openedFromExplorer = true
                                                    activeStartLine = null
                                                    activeEndLine = null
                                                    activePath = matchPath
                                                    localOpenNonce += 1
                                                }
                                                .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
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
                                                    overflow = TextOverflow.MiddleEllipsis,
                                                )
                                                if (parentDir.isNotEmpty()) {
                                                    Text(
                                                        text = parentDir,
                                                        style = typography.code,
                                                        color = colors.fgTertiary,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.MiddleEllipsis,
                                                    )
                                                }
                                            }
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ChevronRight,
                                                contentDescription = null,
                                                tint = colors.fgTertiary,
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
                                    tint = colors.fgTertiary,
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
                                key = { idx, _ -> directoryEntryKeys[idx] },
                                contentType = { _, entry -> if (entry.isDir) "dir_row" else "file_row" },
                            ) { idx, entry ->
                                val isFirst = idx == 0
                                val isLast = idx == lastEntryIdx
                                Column(
                                    modifier = Modifier.orbitGroupedCardRowSurface(
                                        isFirst = isFirst,
                                        isLast = isLast,
                                        cornerRadius = 14.dp,
                                        backgroundColor = colors.elevated,
                                        borderColor = colors.hairline,
                                    ),
                                ) {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .semantics(mergeDescendants = true) {}
                                            .clickable(role = Role.Button) {
                                                keyboardController?.hide()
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
                                            overflow = TextOverflow.MiddleEllipsis,
                                            modifier = Modifier.weight(1f),
                                        )
                                        if (entry.isDir) {
                                            Text(
                                                text = entry.childFileCount.toString(),
                                                style = typography.meta,
                                                color = colors.fgTertiary,
                                            )
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ChevronRight,
                                                contentDescription = null,
                                                tint = colors.fgTertiary,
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
@OptIn(ExperimentalMaterial3Api::class)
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
    val context = LocalContext.current
    val density = LocalDensity.current
    val configuration = LocalConfiguration.current
    val textMeasurer = rememberTextMeasurer()
    val isInlineToggleViewport = configuration.screenWidthDp >= 600 && density.fontScale < 1.35f

    key(host, cwd, path) {
        var file by remember { mutableStateOf<FfiWorkspaceFile?>(null) }
        var isLoading by remember { mutableStateOf(true) }
        var errorMessage by remember { mutableStateOf<String?>(null) }
        var loadedByteOffset by remember { mutableStateOf(0uL) }
        var isLoadingChunk by remember { mutableStateOf(false) }
        var chunkLocked by remember { mutableStateOf(false) }
        var etagAutoRetried by remember { mutableStateOf(false) }
        var internalRetryNonce by remember { mutableIntStateOf(0) }
        var chunkVersion by remember { mutableIntStateOf(0) }
        var showSourceMode by remember(path) { mutableStateOf(false) }
        var hasScrolledToTarget by remember(host, cwd, path, openNonce, startLine, endLine, showSourceMode) {
            mutableStateOf(false)
        }

        val codeBuffer = remember(host, cwd, path) { OrbitVirtualCodeBuffer() }
        val listState = rememberLazyListState()
        val codePanState = rememberOrbitSyncedHorizontalPanState(
            host,
            cwd,
            path,
            openNonce,
            internalRetryNonce,
            showSourceMode,
        )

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
            chunkVersion = 0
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
                    val (resolvedOffset, split) = withContext(Dispatchers.Default) {
                        val byteOffset = if (loaded.nextOffsetBytes > 0uL) {
                            loaded.nextOffsetBytes
                        } else {
                            loaded.content.toByteArray(Charsets.UTF_8).size.toULong()
                        }
                        val initialSplit = if (loaded.contentKind == "text" && loaded.content.isNotEmpty()) {
                            splitCodeContentToLines(loaded.content)
                        } else {
                            null
                        }
                        byteOffset to initialSplit
                    }
                    file = loaded
                    loadedByteOffset = resolvedOffset
                    if (split != null) {
                        codeBuffer.applyInitialSplit(loaded.content, split, loaded.highlightedLines)
                    }
                    isLoading = false
                }
            }
        }

        // One-shot immediate highlight + scroll-to around #L12-L40 target lines (`H-14`, `H-39`, `A22-05`).
        // Never snaps the reader back once completed during subsequent >2 MiB chunk appends.
        LaunchedEffect(
            file?.etag,
            isLoading,
            startLine,
            endLine,
            showSourceMode,
            codeBuffer.lines.size,
            chunkLocked,
            hasScrolledToTarget,
        ) {
            if (hasScrolledToTarget || isLoading) return@LaunchedEffect
            val current = file ?: return@LaunchedEffect
            val targetStart = startLine?.takeIf { it > 0 } ?: return@LaunchedEffect
            if (current.contentKind != "text") return@LaunchedEffect
            if ((isMarkdownFile || isSvgFile) && !showSourceMode) {
                // Jumping to an explicit line in a markdown/SVG file switches cleanly to Source so line highlight is visible.
                showSourceMode = true
                return@LaunchedEffect
            }
            val total = codeBuffer.lines.size
            val canLoadMore = current.truncated &&
                !chunkLocked &&
                !current.etag.isNullOrBlank() &&
                loadedByteOffset > 0uL &&
                loadedByteOffset < FILE_CHUNK_TOTAL_CAP_BYTES &&
                loadedByteOffset < current.sizeBytes
            if (total < targetStart && canLoadMore) {
                return@LaunchedEffect
            }
            if (total == 0) {
                if (!canLoadMore) hasScrolledToTarget = true
                return@LaunchedEffect
            }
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
            hasScrolledToTarget = true
        }

        // Debounced 160-line viewport on-demand syntax highlighting + transparent >2 MiB streaming (`H-39`, `A22-04`)
        LaunchedEffect(file?.etag, file?.language, showSourceMode, isLoading, startLine, hasScrolledToTarget) {
            val current = file ?: return@LaunchedEffect
            if (isLoading || current.contentKind != "text") return@LaunchedEffect
            if ((isMarkdownFile || isSvgFile) && !showSourceMode) return@LaunchedEffect

            snapshotFlow {
                val lineCount = codeBuffer.lines.size
                val info = listState.layoutInfo.visibleItemsInfo
                if (info.isEmpty()) {
                    Triple(0, minOf(CODE_HIGHLIGHT_PAGE_LINES - 1, (lineCount - 1).coerceAtLeast(0)), lineCount)
                } else {
                    Triple(info.first().index, info.last().index, lineCount)
                }
            }
                .distinctUntilChanged()
                .collect { (firstIdx, lastIdx, lineCount) ->
                    delay(24L)
                    val latest = file ?: return@collect
                    val lang = latest.language
                    if (!lang.equals("text", ignoreCase = true) && lineCount > 0) {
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

                    val targetLine = startLine?.takeIf { it > 0 } ?: 0
                    val needsMoreForTarget = !hasScrolledToTarget && targetLine > codeBuffer.lines.size
                    val nearBottom = codeBuffer.lines.isEmpty() || lastIdx >= codeBuffer.lines.size - 80
                    if (canStreamMore && (nearBottom || needsMoreForTarget)) {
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
                                val carryLine = codeBuffer.tailCarryLine()
                                val chunkPayload = chunkOutcome.value
                                val (merged, tailSplit) = withContext(Dispatchers.Default) {
                                    val mergeResult = mergeWorkspaceFileChunkStrict(
                                        current = currentView,
                                        currentLoadedRawBytes = offset,
                                        chunk = chunkPayload,
                                        expectedHostId = host,
                                        expectedCwd = cwd,
                                        expectedPath = path,
                                        expectedEtag = etag,
                                        appendContent = false,
                                    )
                                    val splitResult = if (mergeResult.ok) {
                                        val tailInput = if (carryLine != null) {
                                            carryLine + chunkPayload.content
                                        } else {
                                            chunkPayload.content
                                        }
                                        splitCodeContentToLines(tailInput)
                                    } else {
                                        null
                                    }
                                    mergeResult to splitResult
                                }
                                if (file?.etag != currentView.etag || loadedByteOffset != offset) {
                                    return@collect
                                }
                                file = merged.mergedView
                                loadedByteOffset = merged.nextLoadedRawBytes
                                if (!merged.ok) {
                                    if (merged.etagMismatch && !etagAutoRetried) {
                                        etagAutoRetried = true
                                        internalRetryNonce += 1
                                    } else {
                                        chunkLocked = true
                                    }
                                } else if (tailSplit != null) {
                                    codeBuffer.appendChunkSplit(
                                        chunkContent = chunkPayload.content,
                                        mergedWithCarryLine = carryLine != null,
                                        tailSplit = tailSplit,
                                    )
                                    chunkVersion += 1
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
                    val sizeText = formatFileBytes(context, currentFile.sizeBytes)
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
                    relativeDir
                }

                val previewSourceSegmented: @Composable (Modifier) -> Unit = { segModifier ->
                    val activeContainer = if (colors.isDark) colors.tonalContainerHigh else colors.elevated
                    val options = listOf(
                        false to stringResource(R.string.w2_tools_files_preview_tab),
                        true to stringResource(R.string.w2_tools_files_source_tab),
                    )
                    SingleChoiceSegmentedButtonRow(modifier = segModifier) {
                        options.forEachIndexed { index, (isSource, label) ->
                            val selected = showSourceMode == isSource
                            SegmentedButton(
                                selected = selected,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    showSourceMode = isSource
                                },
                                shape = SegmentedButtonDefaults.itemShape(index = index, count = options.size),
                                colors = SegmentedButtonDefaults.colors(
                                    activeContainerColor = activeContainer,
                                    activeContentColor = colors.fgPrimary,
                                    inactiveContainerColor = colors.code,
                                    inactiveContentColor = colors.fgSecondary,
                                    activeBorderColor = colors.borderStrong,
                                    inactiveBorderColor = colors.hairline,
                                ),
                                icon = {},
                                modifier = Modifier.heightIn(min = 40.dp),
                            ) {
                                Text(
                                    text = label,
                                    style = if (selected) typography.metaSemiBold else typography.metaMedium,
                                    maxLines = 1,
                                    softWrap = false,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    }
                }

                // Pure Read-Only Identity Header: optional < back (only from Explorer), filename, deduplicated subtitle, Preview/Source (MD/SVG only), Close
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = OrbitSpacing.lg)
                        .padding(bottom = if (supportsPreviewToggle && currentFile != null && !isInlineToggleViewport) OrbitSpacing.xs else OrbitSpacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    if (showBackArrow && onBack != null) {
                        FilledTonalIconButton(
                            onClick = onBack,
                            shape = CircleShape,
                            colors = IconButtonDefaults.filledTonalIconButtonColors(
                                containerColor = colors.subtleFill,
                                contentColor = colors.fgPrimary,
                            ),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.ChevronLeft,
                                contentDescription = stringResource(R.string.w2_tools_files_back_a11y),
                                size = OrbitSpacing.iconMd,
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
                            overflow = TextOverflow.MiddleEllipsis,
                            modifier = Modifier.semantics { heading() },
                        )
                        if (metaLine.isNotEmpty()) {
                            Text(
                                text = metaLine,
                                style = typography.code,
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = if (currentFile != null) TextOverflow.Ellipsis else TextOverflow.MiddleEllipsis,
                            )
                        }
                        // Deduplicated relative directory subtitle only when file metadata replaced it above
                        if (currentFile != null && relativeDir.isNotEmpty()) {
                            Text(
                                text = relativeDir,
                                style = typography.meta,
                                color = colors.fgTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.MiddleEllipsis,
                            )
                        }
                    }

                    if (supportsPreviewToggle && currentFile != null && isInlineToggleViewport) {
                        previewSourceSegmented(Modifier)
                    }

                    if (onClose != null) {
                        FilledTonalIconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onClose()
                            },
                            shape = CircleShape,
                            colors = IconButtonDefaults.filledTonalIconButtonColors(
                                containerColor = colors.subtleFill,
                                contentColor = colors.fgSecondary,
                            ),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = stringResource(R.string.nav_close),
                                size = OrbitSpacing.iconSm,
                            )
                        }
                    }
                }
                if (supportsPreviewToggle && currentFile != null && !isInlineToggleViewport) {
                    previewSourceSegmented(
                        Modifier
                            .fillMaxWidth()
                            .padding(horizontal = OrbitSpacing.lg)
                            .padding(bottom = OrbitSpacing.sm),
                    )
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
                    val bgHex = remember(colors.code) { colors.code.toCssHex() }
                    val fgHex = remember(colors.fgPrimary) { colors.fgPrimary.toCssHex() }
                    val svgState by produceState(
                        initialValue = AsyncSvgPreviewState(isPreparing = true, svgHtml = ""),
                        key1 = current.etag,
                        key2 = Triple(current.contentKind, chunkVersion, current.content.length),
                        key3 = bgHex to fgHex,
                    ) {
                        val chunksSnapshot = if (chunkVersion > 0 && current.contentKind != "image") {
                            codeBuffer.snapshotChunks()
                        } else {
                            emptyList()
                        }
                        val html = withContext(Dispatchers.Default) {
                            val raw = if (current.contentKind == "image") {
                                runCatching {
                                    String(Base64.decode(current.content, Base64.DEFAULT), Charsets.UTF_8)
                                }.getOrDefault("")
                            } else if (chunksSnapshot.isNotEmpty()) {
                                joinChunksOnWorker(chunksSnapshot, current.content)
                            } else {
                                current.content
                            }
                            val sanitized = sanitizeSvgForStaticPreview(raw)
                            if (sanitized.isNotEmpty()) {
                                buildSvgPreviewHtml(sanitized, bgHex = bgHex, fgHex = fgHex)
                            } else {
                                ""
                            }
                        }
                        value = AsyncSvgPreviewState(isPreparing = false, svgHtml = html)
                    }
                    when {
                        svgState.isPreparing -> Box(
                            modifier = bodySizeModifier.background(colors.code),
                            contentAlignment = Alignment.Center,
                        ) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(22.dp),
                                strokeWidth = 2.dp,
                                color = colors.fgSecondary,
                            )
                        }
                        svgState.svgHtml.isNotEmpty() -> SafeSvgStaticPreview(
                            htmlTag = svgState.svgHtml,
                            modifier = bodySizeModifier,
                        )
                        else -> BinaryOrUnavailableFileNotice(
                            filename = path.substringAfterLast('/'),
                            sizeText = formatFileBytes(context, current.sizeBytes),
                            notice = stringResource(R.string.w2_tools_files_binary_notice),
                            modifier = bodySizeModifier,
                        )
                    }
                }
                current.contentKind == "image" -> {
                    var galleryOverlay by remember { mutableStateOf<PromptGalleryRequest?>(null) }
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
                                    .clip(RoundedCornerShape(10.dp))
                                    .clickable(role = Role.Image) {
                                        galleryOverlay = PromptGalleryRequest(
                                            hostId = host,
                                            cwd = cwd,
                                            items = listOf(PromptGalleryItem(label = path.substringAfterLast('/'), path = path)),
                                            initialIndex = 0,
                                        )
                                    },
                            )
                            else -> BinaryOrUnavailableFileNotice(
                                filename = path.substringAfterLast('/'),
                                sizeText = formatFileBytes(context, current.sizeBytes),
                                notice = stringResource(R.string.w2_tools_files_image_too_large),
                            )
                        }
                    }
                    galleryOverlay?.let { req ->
                        PromptImageGalleryDialog(
                            request = req,
                            store = store,
                            onDismiss = { galleryOverlay = null },
                        )
                    }
                }
                current.contentKind == "video" || current.contentKind == "audio" || current.contentKind == "pdf" -> {
                    var nativeMediaOverlay by remember { mutableStateOf<OrbitNativeMediaRequest?>(null) }
                    val mediaKind = when (current.contentKind) {
                        "video" -> OrbitNativeMediaKind.VIDEO
                        "audio" -> OrbitNativeMediaKind.AUDIO
                        else -> OrbitNativeMediaKind.PDF
                    }
                    Box(
                        modifier = bodySizeModifier
                            .background(colors.code)
                            .padding(OrbitSpacing.xl),
                        contentAlignment = Alignment.Center,
                    ) {
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                        ) {
                            OrbitLucideIcon(
                                iconRes = when (mediaKind) {
                                    OrbitNativeMediaKind.VIDEO -> OrbitLucideIcons.Film
                                    OrbitNativeMediaKind.AUDIO -> OrbitLucideIcons.Music
                                    else -> OrbitLucideIcons.FileText
                                },
                                contentDescription = null,
                                tint = colors.primary,
                                size = 32.dp,
                            )
                            Text(
                                text = path.substringAfterLast('/'),
                                style = typography.subheadSemiBold,
                                color = colors.fgPrimary,
                                maxLines = 2,
                                overflow = TextOverflow.MiddleEllipsis,
                            )
                            Text(
                                text = formatFileBytes(context, current.sizeBytes),
                                style = typography.meta,
                                color = colors.fgMuted,
                            )
                            FilledTonalButton(
                                onClick = {
                                    store.resolveMediaUrlAsync(host, cwd, path) { rawStreamUrl ->
                                        val streamUrl = if (rawStreamUrl != null && mediaKind == OrbitNativeMediaKind.VIDEO) {
                                            OrbitPromptImageCache.appendLoopbackMediaVariantQuery(rawStreamUrl, "stream=preview")
                                        } else {
                                            rawStreamUrl
                                        }
                                        if (!streamUrl.isNullOrBlank()) {
                                            nativeMediaOverlay = OrbitNativeMediaRequest(
                                                kind = mediaKind,
                                                hostId = host,
                                                cwd = cwd,
                                                path = path,
                                                title = path.substringAfterLast('/'),
                                                streamUrl = streamUrl,
                                            )
                                        }
                                    }
                                },
                            ) {
                                Text(
                                    text = stringResource(
                                        if (mediaKind == OrbitNativeMediaKind.PDF) {
                                            R.string.stage_media_open_pdf
                                        } else {
                                            R.string.stage_media_play
                                        },
                                    ),
                                    style = typography.subheadMedium,
                                )
                            }
                        }
                    }
                    nativeMediaOverlay?.let { req ->
                        OrbitNativeMediaDialog(
                            request = req,
                            onDismiss = { nativeMediaOverlay = null },
                        )
                    }
                }
                current.contentKind != "text" -> {
                    BinaryOrUnavailableFileNotice(
                        filename = path.substringAfterLast('/'),
                        sizeText = formatFileBytes(context, current.sizeBytes),
                        notice = stringResource(R.string.w2_tools_files_binary_notice),
                        modifier = bodySizeModifier,
                    )
                }
                isMarkdownFile && !showSourceMode -> {
                    val hasPreparsed = current.markdownBlocks.isNotEmpty() && chunkVersion == 0
                    val markdownState by produceState(
                        initialValue = if (hasPreparsed) {
                            AsyncMarkdownPreviewState(
                                isParsing = false,
                                blocks = current.markdownBlocks,
                                fallbackText = current.content,
                            )
                        } else {
                            AsyncMarkdownPreviewState(
                                isParsing = true,
                                blocks = emptyList(),
                                fallbackText = "",
                            )
                        },
                        key1 = current.etag,
                        key2 = chunkVersion,
                        key3 = current.content.length to current.markdownBlocks.size,
                    ) {
                        if (current.markdownBlocks.isNotEmpty() && chunkVersion == 0) {
                            value = AsyncMarkdownPreviewState(
                                isParsing = false,
                                blocks = current.markdownBlocks,
                                fallbackText = current.content,
                            )
                        } else {
                            val chunksSnapshot = if (chunkVersion > 0) codeBuffer.snapshotChunks() else emptyList()
                            val parsedResult = withContext(Dispatchers.Default) {
                                val fullText = if (chunksSnapshot.isNotEmpty()) {
                                    joinChunksOnWorker(chunksSnapshot, current.content)
                                } else {
                                    current.content
                                }
                                val parsed = runCatching { parseMarkdownPreview(fullText, false) }
                                    .getOrDefault(emptyList())
                                AsyncMarkdownPreviewState(
                                    isParsing = false,
                                    blocks = parsed,
                                    fallbackText = if (parsed.isEmpty()) fullText else "",
                                )
                            }
                            value = parsedResult
                        }
                    }
                    when {
                        markdownState.isParsing -> Box(
                            modifier = bodySizeModifier.background(colors.canvas),
                            contentAlignment = Alignment.Center,
                        ) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(22.dp),
                                strokeWidth = 2.dp,
                                color = colors.fgSecondary,
                            )
                        }
                        markdownState.blocks.isEmpty() -> LazyColumn(
                            modifier = bodySizeModifier.background(colors.canvas),
                            contentPadding = PaddingValues(OrbitSpacing.lg),
                        ) {
                            item(key = "md_fallback", contentType = "md_fallback") {
                                MarkdownBlocks(
                                    blocks = emptyList(),
                                    fallbackText = markdownState.fallbackText,
                                    cacheKeyPrefix = "ws:$path:fallback",
                                )
                            }
                        }
                        else -> LazyColumn(
                            modifier = bodySizeModifier.background(colors.canvas),
                            contentPadding = PaddingValues(OrbitSpacing.lg),
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        ) {
                            itemsIndexed(
                                items = markdownState.blocks,
                                key = { idx, block -> "md:$idx:${block::class.simpleName.orEmpty()}" },
                                contentType = { _, block -> block::class.simpleName ?: "md_block" },
                            ) { idx, block ->
                                val singleBlock = remember(block) { listOf(block) }
                                MarkdownBlocks(
                                    blocks = singleBlock,
                                    fallbackText = "",
                                    cacheKeyPrefix = "ws:$path:$idx",
                                )
                            }
                        }
                    }
                }
                else -> {
                    // Virtualized Full-File Code Viewer (`H-35`, `H-39`, `P0-3`, `A22-06`):
                    // Direct vertical LazyColumn with sheet-safe synchronized horizontal pan
                    // + fontScale-aware measured line-number gutter + #L range highlight.
                    val totalLineCount = codeBuffer.lines.size
                    val lineDigits = remember(totalLineCount) {
                        maxOf(3, totalLineCount.coerceAtLeast(1).toString().length)
                    }
                    val codeStyle = typography.code
                    val sampleDigits = remember(lineDigits) { "8".repeat(lineDigits) }
                    val gutterWidthDp: Dp = remember(sampleDigits, codeStyle, density.density, density.fontScale) {
                        val measuredPx = textMeasurer.measure(
                            text = sampleDigits,
                            style = codeStyle,
                            maxLines = 1,
                            softWrap = false,
                        ).size.width
                        with(density) { measuredPx.toDp() } + OrbitSpacing.sm + OrbitSpacing.sm + 4.dp
                    }
                    val focusStart = startLine?.takeIf { it > 0 } ?: 0
                    val focusEnd = if (focusStart > 0) maxOf(focusStart, endLine ?: focusStart) else 0
                    val focusBg = colors.info.copy(alpha = if (colors.isDark) 0.18f else 0.11f)

                    LazyColumn(
                        state = listState,
                        modifier = bodySizeModifier
                            .background(colors.code)
                            .orbitSyncedPanDrawerArbitration(codePanState)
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
                                        color = colors.fgTertiary,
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
    val codeBg = colors.code
    val isDark = colors.isDark

    val gutterLabel = remember(lineNumber, lineDigits) {
        lineNumber.toString().padStart(lineDigits, ' ')
    }
    val displayPlain = remember(rawLine) {
        if (rawLine.length > CODE_MAX_DISPLAY_LINE_CHARS) {
            clipSafeUtf16(rawLine, CODE_MAX_DISPLAY_LINE_CHARS) + "…"
        } else {
            rawLine
        }
    }
    val styledLine = remember(tokens, fgPrimary, codeBg, isDark) {
        tokens?.let { buildHighlightedCodeAnnotated(it, fgPrimary, codeBg, isDark) }
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .background(if (focused) focusBg else Color.Transparent)
            .padding(vertical = 1.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Text(
            text = gutterLabel,
            style = typography.code,
            color = if (focused) colors.info else colors.fgTertiary,
            fontWeight = if (focused) FontWeight.SemiBold else FontWeight.Normal,
            textAlign = TextAlign.End,
            maxLines = 1,
            softWrap = false,
            modifier = Modifier
                .width(gutterWidth)
                .padding(start = OrbitSpacing.sm, end = OrbitSpacing.sm),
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
                tint = colors.fgTertiary,
                size = 28.dp,
            )
            Text(
                text = "$filename · $sizeText",
                style = typography.subheadTabular,
                color = colors.fgPrimary,
                textAlign = TextAlign.Center,
            )
            Text(
                text = notice,
                style = typography.meta,
                color = colors.fgSecondary,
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
                setOnTouchListener { v, event ->
                    when (event.actionMasked) {
                        MotionEvent.ACTION_DOWN,
                        MotionEvent.ACTION_MOVE,
                        MotionEvent.ACTION_POINTER_DOWN -> {
                            val blockParent = event.pointerCount > 1 ||
                                v.canScrollVertically(-1) ||
                                v.canScrollHorizontally(-1) ||
                                v.canScrollHorizontally(1)
                            v.parent?.requestDisallowInterceptTouchEvent(blockParent)
                        }
                        MotionEvent.ACTION_UP,
                        MotionEvent.ACTION_CANCEL -> {
                            v.parent?.requestDisallowInterceptTouchEvent(false)
                        }
                    }
                    false
                }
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
