package dev.orbit.android.ui.stage

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.util.LruCache
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.LinkInteractionListener
import androidx.compose.ui.text.ParagraphStyle
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextIndent
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.orbit.android.R
import dev.orbit.android.ui.theme.OrbitColors
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.OrbitTypographyScale
import dev.orbit.android.ui.theme.parseHexColor
import kotlinx.coroutines.delay
import uniffi.orbit_ffi_uniffi.FfiDiagramKind
import uniffi.orbit_ffi_uniffi.FfiHighlightedLine
import uniffi.orbit_ffi_uniffi.FfiInlineSpan
import uniffi.orbit_ffi_uniffi.FfiRichBlock
import uniffi.orbit_ffi_uniffi.FfiTableAlignment
import uniffi.orbit_ffi_uniffi.FfiTableCell
import uniffi.orbit_ffi_uniffi.detectDiagramKind

/**
 * CompositionLocal stage link router (`H-14`). Provided by `StreamStageScreen` so Markdown
 * paragraphs, lists, blockquotes, and table cells route `file://`, editor URIs, and workspace
 * paths (`#L12-L40` / `:12:5`) straight into Orbit's File Preview and external URLs to `UriHandler`.
 */
val LocalStageLinkHandler = staticCompositionLocalOf<((String) -> Unit)?> { null }

/**
 * CompositionLocal fullscreen Math lightbox handler (`H-18`). Provided by `StreamStageScreen`
 * so complex inline math pills and `MathBlock` cards open the unified fullscreen modal.
 */
val LocalMathLightboxHandler = staticCompositionLocalOf<((tex: String, mathMl: String) -> Unit)?> { null }

private data class StyledTextCacheKey(
    val rowKey: String,
    val blockVersion: Int,
    val headingLevel: Int,
    val isDark: Boolean,
    val colorArgb: Int,
)

private data class CodeBlockCacheKey(
    val codeHash: Int,
    val codeLength: Int,
    val lineCount: Int,
    val isDark: Boolean,
    val showLineNumbers: Boolean,
)

/**
 * Bounded LRU `AnnotatedString` cache (`H-21`) keyed by `(rowKey, blockVersion, headingLevel, isDark)`
 * for zero-reparse scrolling across long conversations and large syntax-highlighted code blocks.
 */
internal object OrbitStyledTextCache {
    private const val MAX_PROSE_ENTRIES = 320
    private const val MAX_CODE_ENTRIES = 128

    private val lock = Any()
    private val proseCache = LruCache<StyledTextCacheKey, AnnotatedString>(MAX_PROSE_ENTRIES)
    private val codeCache = LruCache<CodeBlockCacheKey, AnnotatedString>(MAX_CODE_ENTRIES)

    fun getOrBuildProse(
        rowKey: String,
        blockVersion: Int,
        headingLevel: Int,
        isDark: Boolean,
        color: Color,
        builder: () -> AnnotatedString,
    ): AnnotatedString {
        val key = StyledTextCacheKey(
            rowKey = rowKey,
            blockVersion = blockVersion,
            headingLevel = headingLevel,
            isDark = isDark,
            colorArgb = color.toArgb(),
        )
        synchronized(lock) {
            proseCache.get(key)?.let { return it }
        }
        val built = builder()
        synchronized(lock) {
            proseCache.put(key, built)
        }
        return built
    }

    fun getOrBuildCode(
        block: FfiRichBlock.CodeBlock,
        isDark: Boolean,
        showLineNumbers: Boolean,
        defaultFg: Color,
        gutterFg: Color,
    ): AnnotatedString {
        val key = CodeBlockCacheKey(
            codeHash = block.rawCode.hashCode() * 31 + block.language.hashCode(),
            codeLength = block.rawCode.length,
            lineCount = block.lines.size,
            isDark = isDark,
            showLineNumbers = showLineNumbers,
        )
        synchronized(lock) {
            codeCache.get(key)?.let { return it }
        }
        val built = buildCodeBlockAnnotatedString(
            block = block,
            showLineNumbers = showLineNumbers,
            defaultFg = defaultFg,
            gutterFg = gutterFg,
        )
        synchronized(lock) {
            codeCache.put(key, built)
        }
        return built
    }

    fun clear() {
        synchronized(lock) {
            proseCache.evictAll()
            codeCache.evictAll()
        }
    }
}

private fun hasInteractiveSpans(spans: List<FfiInlineSpan>): Boolean =
    spans.any { !it.linkUrl.isNullOrBlank() || it.mathComplex }

private fun blockHasInteractiveSpans(block: FfiRichBlock): Boolean = when (block) {
    is FfiRichBlock.Heading -> hasInteractiveSpans(block.spans)
    is FfiRichBlock.Paragraph -> hasInteractiveSpans(block.spans)
    is FfiRichBlock.ListItem -> hasInteractiveSpans(block.spans)
    is FfiRichBlock.BlockQuote -> hasInteractiveSpans(block.spans)
    is FfiRichBlock.CodeBlock,
    is FfiRichBlock.Table,
    is FfiRichBlock.MathBlock,
    FfiRichBlock.HorizontalRule -> false
}

@Composable
private fun rememberEffectiveLinkOpener(): (String) -> Unit {
    val stageHandler = LocalStageLinkHandler.current
    val externalOpener = LocalExternalLinkOpener.current
    val uriHandler = LocalUriHandler.current
    val context = LocalContext.current
    val colors = OrbitTheme.colors
    val toolbarArgb = colors.canvas.toArgb()
    return remember(stageHandler, externalOpener, uriHandler, context, colors.isDark, toolbarArgb) {
        stageHandler ?: { rawHref ->
            openStageLink(
                rawHref = rawHref,
                activeCwd = "~",
                workspaceFiles = emptyList(),
                uriHandler = uriHandler,
                onOpenWorkspaceFile = null,
                onOpenExternalUrl = { url ->
                    externalOpener?.invoke(url, OrbitExternalLinkMode.SMART)
                        ?: openExternalLink(
                            context = context,
                            rawUrl = url,
                            isDark = colors.isDark,
                            toolbarColorArgb = toolbarArgb,
                            mode = OrbitExternalLinkMode.SMART,
                        )
                },
            )
        }
    }
}

/**
 * Renders a single flattened `StageDisplayRow.MarkdownBlock` directly inside the virtualized
 * Stage `LazyColumn` with LRU `AnnotatedString` caching (`H-09`, `H-13`, `H-14`, `H-21`).
 */
@Composable
internal fun MarkdownSingleBlockRow(
    row: StageDisplayRow.MarkdownBlock,
    textColor: Color = OrbitTheme.colors.fgPrimary,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val block = row.block
    if (block == null) {
        if (row.fallbackText.isNotBlank()) {
            SelectionContainer(modifier = modifier.fillMaxWidth()) {
                Text(
                    text = row.fallbackText,
                    style = typography.body,
                    color = textColor,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
        return
    }

    val openLink = rememberEffectiveLinkOpener()
    val openMath = LocalMathLightboxHandler.current

    when (block) {
        is FfiRichBlock.Heading -> {
            val level = block.level.toInt()
            val interactive = remember(block.spans) { hasInteractiveSpans(block.spans) }
            val styled = remember(
                row.stableKey,
                row.blockVersion,
                level,
                colors.isDark,
                textColor,
                if (interactive) openLink else Unit,
                if (interactive) openMath else Unit,
            ) {
                if (!interactive) {
                    OrbitStyledTextCache.getOrBuildProse(
                        rowKey = row.stableKey,
                        blockVersion = row.blockVersion,
                        headingLevel = level,
                        isDark = colors.isDark,
                        color = textColor,
                    ) {
                        buildSingleProseBlockAnnotatedString(
                            block = block,
                            baseColor = textColor,
                            colors = colors,
                            typography = typography,
                            onOpenLink = null,
                            onOpenMath = null,
                        )
                    }
                } else {
                    buildSingleProseBlockAnnotatedString(
                        block = block,
                        baseColor = textColor,
                        colors = colors,
                        typography = typography,
                        onOpenLink = openLink,
                        onOpenMath = openMath,
                    )
                }
            }
            SelectionContainer(modifier = modifier.fillMaxWidth()) {
                Text(
                    text = styled,
                    style = typography.body,
                    color = textColor,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }

        is FfiRichBlock.Paragraph -> {
            val interactive = remember(block.spans) { hasInteractiveSpans(block.spans) }
            val styled = remember(
                row.stableKey,
                row.blockVersion,
                colors.isDark,
                textColor,
                if (interactive) openLink else Unit,
                if (interactive) openMath else Unit,
            ) {
                if (!interactive) {
                    OrbitStyledTextCache.getOrBuildProse(
                        rowKey = row.stableKey,
                        blockVersion = row.blockVersion,
                        headingLevel = 0,
                        isDark = colors.isDark,
                        color = textColor,
                    ) {
                        buildSingleProseBlockAnnotatedString(
                            block = block,
                            baseColor = textColor,
                            colors = colors,
                            typography = typography,
                            onOpenLink = null,
                            onOpenMath = null,
                        )
                    }
                } else {
                    buildSingleProseBlockAnnotatedString(
                        block = block,
                        baseColor = textColor,
                        colors = colors,
                        typography = typography,
                        onOpenLink = openLink,
                        onOpenMath = openMath,
                    )
                }
            }
            SelectionContainer(modifier = modifier.fillMaxWidth()) {
                Text(
                    text = styled,
                    style = typography.body,
                    color = textColor,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }

        is FfiRichBlock.ListItem -> {
            if (block.checked != null) {
                SelectionContainer(modifier = modifier.fillMaxWidth()) {
                    TaskListItemRow(
                        item = block,
                        rowKey = row.stableKey,
                        blockVersion = row.blockVersion,
                        textColor = textColor,
                        onOpenLink = openLink,
                        onOpenMath = openMath,
                    )
                }
            } else {
                val interactive = remember(block.spans) { hasInteractiveSpans(block.spans) }
                val styled = remember(
                    row.stableKey,
                    row.blockVersion,
                    colors.isDark,
                    textColor,
                    if (interactive) openLink else Unit,
                    if (interactive) openMath else Unit,
                ) {
                    if (!interactive) {
                        OrbitStyledTextCache.getOrBuildProse(
                            rowKey = row.stableKey,
                            blockVersion = row.blockVersion,
                            headingLevel = -1,
                            isDark = colors.isDark,
                            color = textColor,
                        ) {
                            buildSingleProseBlockAnnotatedString(
                                block = block,
                                baseColor = textColor,
                                colors = colors,
                                typography = typography,
                                onOpenLink = null,
                                onOpenMath = null,
                            )
                        }
                    } else {
                        buildSingleProseBlockAnnotatedString(
                            block = block,
                            baseColor = textColor,
                            colors = colors,
                            typography = typography,
                            onOpenLink = openLink,
                            onOpenMath = openMath,
                        )
                    }
                }
                SelectionContainer(modifier = modifier.fillMaxWidth()) {
                    Text(
                        text = styled,
                        style = typography.body,
                        color = textColor,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            }
        }

        is FfiRichBlock.BlockQuote -> {
            SelectionContainer(modifier = modifier.fillMaxWidth()) {
                BlockQuoteRow(
                    block = block,
                    rowKey = row.stableKey,
                    blockVersion = row.blockVersion,
                    onOpenLink = openLink,
                    onOpenMath = openMath,
                )
            }
        }

        is FfiRichBlock.CodeBlock -> {
            val diagramKind = remember(block.diagramKind, block.language, block.rawCode, block.contentHash) {
                resolveCodeBlockDiagramKind(block)
            }
            if (diagramKind != null && LocalDiagramRenderer.current != null) {
                DiagramBlockSurface(kind = diagramKind, block = block, modifier = modifier)
            } else {
                CodeBlockSurface(block = block, modifier = modifier)
            }
        }

        is FfiRichBlock.Table -> {
            SelectionContainer(modifier = modifier.fillMaxWidth()) {
                MarkdownTableSurface(
                    block = block,
                    rowKeyPrefix = row.stableKey,
                    textColor = textColor,
                    onOpenLink = openLink,
                    onOpenMath = openMath,
                )
            }
        }

        is FfiRichBlock.MathBlock -> {
            MathBlockSurface(
                block = block,
                textColor = textColor,
                onExpand = openMath?.let { handler -> { handler(block.tex, block.mathMl) } },
                modifier = modifier,
            )
        }

        FfiRichBlock.HorizontalRule -> {
            HorizontalDivider(
                thickness = OrbitSpacing.hairline,
                color = colors.hairline,
                modifier = modifier.padding(vertical = OrbitSpacing.xs),
            )
        }
    }
}

private sealed class MarkdownRenderSegment {
    data class ProseRun(val blocks: List<FfiRichBlock>) : MarkdownRenderSegment()
    data class TaskListItem(val block: FfiRichBlock.ListItem) : MarkdownRenderSegment()
    data class BlockQuote(val block: FfiRichBlock.BlockQuote) : MarkdownRenderSegment()
    data class CodeBlock(val block: FfiRichBlock.CodeBlock) : MarkdownRenderSegment()
    data class Table(val block: FfiRichBlock.Table) : MarkdownRenderSegment()
    data class MathBlock(val block: FfiRichBlock.MathBlock) : MarkdownRenderSegment()
    data object HorizontalRule : MarkdownRenderSegment()
}

private fun isProseMergeable(block: FfiRichBlock): Boolean = when (block) {
    is FfiRichBlock.Heading -> true
    is FfiRichBlock.Paragraph -> true
    is FfiRichBlock.ListItem -> block.checked == null
    is FfiRichBlock.BlockQuote,
    is FfiRichBlock.CodeBlock,
    is FfiRichBlock.Table,
    is FfiRichBlock.MathBlock,
    FfiRichBlock.HorizontalRule -> false
}

private fun groupMarkdownBlocks(blocks: List<FfiRichBlock>): List<MarkdownRenderSegment> {
    val result = mutableListOf<MarkdownRenderSegment>()
    val pendingProse = mutableListOf<FfiRichBlock>()

    fun flushProse() {
        if (pendingProse.isNotEmpty()) {
            result += MarkdownRenderSegment.ProseRun(pendingProse.toList())
            pendingProse.clear()
        }
    }

    blocks.forEach { block ->
        if (isProseMergeable(block)) {
            pendingProse += block
        } else {
            flushProse()
            when (block) {
                is FfiRichBlock.ListItem -> result += MarkdownRenderSegment.TaskListItem(block)
                is FfiRichBlock.BlockQuote -> result += MarkdownRenderSegment.BlockQuote(block)
                is FfiRichBlock.CodeBlock -> result += MarkdownRenderSegment.CodeBlock(block)
                is FfiRichBlock.Table -> result += MarkdownRenderSegment.Table(block)
                is FfiRichBlock.MathBlock -> result += MarkdownRenderSegment.MathBlock(block)
                FfiRichBlock.HorizontalRule -> result += MarkdownRenderSegment.HorizontalRule
                is FfiRichBlock.Heading,
                is FfiRichBlock.Paragraph -> Unit
            }
        }
    }
    flushProse()
    return result
}

@Composable
fun MarkdownBlocks(
    blocks: List<FfiRichBlock>,
    fallbackText: String = "",
    textColor: Color = OrbitTheme.colors.fgPrimary,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val openLink = rememberEffectiveLinkOpener()
    val openMath = LocalMathLightboxHandler.current

    if (blocks.isEmpty()) {
        if (fallbackText.isNotBlank()) {
            SelectionContainer {
                Text(
                    text = fallbackText,
                    style = typography.body,
                    color = textColor,
                    modifier = modifier,
                )
            }
        }
        return
    }

    val segments = remember(blocks) { groupMarkdownBlocks(blocks) }

    SelectionContainer {
        Column(
            modifier = modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            segments.forEachIndexed { segIdx, seg ->
                when (seg) {
                    is MarkdownRenderSegment.ProseRun -> {
                        val interactive = remember(seg.blocks) { seg.blocks.any(::blockHasInteractiveSpans) }
                        val version = remember(seg.blocks) { seg.blocks.hashCode() }
                        val combined = remember(
                            seg.blocks,
                            textColor,
                            colors.isDark,
                            if (interactive) openLink else Unit,
                            if (interactive) openMath else Unit,
                        ) {
                            if (!interactive) {
                                OrbitStyledTextCache.getOrBuildProse(
                                    rowKey = "prose-run:$segIdx:${seg.blocks.size}",
                                    blockVersion = version,
                                    headingLevel = 0,
                                    isDark = colors.isDark,
                                    color = textColor,
                                ) {
                                    buildCombinedProseAnnotatedString(
                                        blocks = seg.blocks,
                                        baseColor = textColor,
                                        colors = colors,
                                        typography = typography,
                                        onOpenLink = null,
                                        onOpenMath = null,
                                    )
                                }
                            } else {
                                buildCombinedProseAnnotatedString(
                                    blocks = seg.blocks,
                                    baseColor = textColor,
                                    colors = colors,
                                    typography = typography,
                                    onOpenLink = openLink,
                                    onOpenMath = openMath,
                                )
                            }
                        }
                        Text(
                            text = combined,
                            style = typography.body,
                            color = textColor,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }

                    is MarkdownRenderSegment.TaskListItem -> {
                        TaskListItemRow(
                            item = seg.block,
                            rowKey = "task:$segIdx",
                            blockVersion = seg.block.hashCode(),
                            textColor = textColor,
                            onOpenLink = openLink,
                            onOpenMath = openMath,
                        )
                    }

                    is MarkdownRenderSegment.BlockQuote -> {
                        BlockQuoteRow(
                            block = seg.block,
                            rowKey = "bq:$segIdx",
                            blockVersion = seg.block.hashCode(),
                            onOpenLink = openLink,
                            onOpenMath = openMath,
                        )
                    }

                    is MarkdownRenderSegment.CodeBlock -> {
                        val diagramKind = remember(seg.block.diagramKind, seg.block.language, seg.block.rawCode, seg.block.contentHash) {
                            resolveCodeBlockDiagramKind(seg.block)
                        }
                        if (diagramKind != null && LocalDiagramRenderer.current != null) {
                            DiagramBlockSurface(kind = diagramKind, block = seg.block)
                        } else {
                            CodeBlockSurface(block = seg.block)
                        }
                    }

                    is MarkdownRenderSegment.Table -> {
                        MarkdownTableSurface(
                            block = seg.block,
                            rowKeyPrefix = "tbl:$segIdx",
                            textColor = textColor,
                            onOpenLink = openLink,
                            onOpenMath = openMath,
                        )
                    }

                    is MarkdownRenderSegment.MathBlock -> {
                        MathBlockSurface(
                            block = seg.block,
                            textColor = textColor,
                            onExpand = openMath?.let { handler -> { handler(seg.block.tex, seg.block.mathMl) } },
                        )
                    }

                    MarkdownRenderSegment.HorizontalRule -> {
                        HorizontalDivider(
                            thickness = OrbitSpacing.hairline,
                            color = colors.hairline,
                            modifier = Modifier.padding(vertical = OrbitSpacing.xs),
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun TaskListItemRow(
    item: FfiRichBlock.ListItem,
    rowKey: String,
    blockVersion: Int,
    textColor: Color,
    onOpenLink: (String) -> Unit,
    onOpenMath: ((String, String) -> Unit)?,
) {
    val colors = OrbitTheme.colors
    val checked = item.checked == true
    val nestedIndentDp = (item.depth.toInt().coerceAtMost(6) * 16).dp
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = nestedIndentDp),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        verticalAlignment = Alignment.Top,
    ) {
        val boxShape = RoundedCornerShape(4.dp)
        Box(
            modifier = Modifier
                .padding(top = 3.dp)
                .size(16.dp)
                .clip(boxShape)
                .background(
                    if (checked) colors.primary else colors.subtleFill,
                    boxShape,
                )
                .border(
                    OrbitSpacing.hairline,
                    if (checked) colors.primary else colors.hairline,
                    boxShape,
                ),
            contentAlignment = Alignment.Center,
        ) {
            if (checked) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Check,
                    contentDescription = null,
                    tint = colors.onPrimary,
                    size = 11.dp,
                )
            }
        }
        RichSpanText(
            spans = item.spans,
            rowKey = rowKey,
            blockVersion = blockVersion,
            textColor = if (checked) colors.fgMuted else textColor,
            onOpenLink = onOpenLink,
            onOpenMath = onOpenMath,
            modifier = Modifier.weight(1f),
        )
    }
}

@Composable
private fun BlockQuoteRow(
    block: FfiRichBlock.BlockQuote,
    rowKey: String,
    blockVersion: Int,
    onOpenLink: (String) -> Unit,
    onOpenMath: ((String, String) -> Unit)?,
) {
    val colors = OrbitTheme.colors
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .height(IntrinsicSize.Min),
    ) {
        Box(
            modifier = Modifier
                .width(2.dp)
                .fillMaxHeight()
                .background(colors.hairline, RoundedCornerShape(1.dp))
        )
        Spacer(modifier = Modifier.width(OrbitSpacing.md))
        RichSpanText(
            spans = block.spans,
            rowKey = rowKey,
            blockVersion = blockVersion,
            textColor = colors.fgSecondary,
            onOpenLink = onOpenLink,
            onOpenMath = onOpenMath,
            modifier = Modifier
                .weight(1f)
                .padding(vertical = 2.dp),
        )
    }
}

@Composable
private fun MathBlockSurface(
    block: FfiRichBlock.MathBlock,
    textColor: Color,
    onExpand: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    var copied by remember(block.tex) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val mathShape = RoundedCornerShape(12.dp)
    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(mathShape)
            .background(colors.code, mathShape)
            .border(OrbitSpacing.hairline, colors.hairline, mathShape),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs, top = 5.dp, bottom = 5.dp),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = stringResource(R.string.stage_w1_math_label),
                style = typography.metaMedium,
                color = colors.fgMuted,
            )
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                if (onExpand != null) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                onExpand()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Maximize2,
                            contentDescription = stringResource(R.string.stage_w1_math_expand),
                            tint = colors.fgMuted,
                            size = 13.dp,
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .clickable {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                            cm?.setPrimaryClip(ClipData.newPlainText("LaTeX", block.tex))
                            copied = true
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                        contentDescription = stringResource(R.string.nav_copy),
                        tint = if (copied) colors.directAdded else colors.fgMuted,
                        size = 13.dp,
                    )
                }
            }
        }
        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .then(
                    if (onExpand != null) {
                        Modifier.clickable { onExpand() }
                    } else {
                        Modifier
                    }
                )
                .horizontalScroll(rememberScrollState())
                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
        ) {
            Text(
                text = block.unicodeFallback?.trim()?.takeIf { it.isNotEmpty() } ?: block.tex.trim(),
                style = if (!block.unicodeFallback.isNullOrBlank()) typography.body else typography.code,
                color = textColor,
            )
        }
    }
}

private fun resolveCodeBlockDiagramKind(block: FfiRichBlock.CodeBlock): FfiDiagramKind? {
    when (block.diagramKind?.trim()?.lowercase()) {
        "mermaid" -> return FfiDiagramKind.MERMAID
        "svg" -> return FfiDiagramKind.SVG
        "graphviz", "dot" -> return FfiDiagramKind.GRAPHVIZ
    }
    if (block.contentHash.isNotEmpty()) return null
    return detectDiagramKind(block.language, block.rawCode)
}

private fun buildSingleProseBlockAnnotatedString(
    block: FfiRichBlock,
    baseColor: Color,
    colors: OrbitColors,
    typography: OrbitTypographyScale,
    onOpenLink: ((String) -> Unit)?,
    onOpenMath: ((String, String) -> Unit)?,
): AnnotatedString = buildAnnotatedString {
    appendProseBlock(
        block = block,
        baseColor = baseColor,
        colors = colors,
        typography = typography,
        onOpenLink = onOpenLink,
        onOpenMath = onOpenMath,
    )
}

private fun buildCombinedProseAnnotatedString(
    blocks: List<FfiRichBlock>,
    baseColor: Color,
    colors: OrbitColors,
    typography: OrbitTypographyScale,
    onOpenLink: ((String) -> Unit)?,
    onOpenMath: ((String, String) -> Unit)?,
): AnnotatedString = buildAnnotatedString {
    blocks.forEachIndexed { idx, block ->
        val prev = blocks.getOrNull(idx - 1)
        if (idx > 0) {
            val tightListPair = prev is FfiRichBlock.ListItem && block is FfiRichBlock.ListItem
            append(if (tightListPair) "\n" else "\n\n")
        }
        appendProseBlock(
            block = block,
            baseColor = baseColor,
            colors = colors,
            typography = typography,
            onOpenLink = onOpenLink,
            onOpenMath = onOpenMath,
        )
    }
}

private fun AnnotatedString.Builder.appendProseBlock(
    block: FfiRichBlock,
    baseColor: Color,
    colors: OrbitColors,
    typography: OrbitTypographyScale,
    onOpenLink: ((String) -> Unit)?,
    onOpenMath: ((String, String) -> Unit)?,
) {
    when (block) {
        is FfiRichBlock.Heading -> {
            val (fontSize, lineHeight) = when {
                block.level <= 1u -> 18.sp to 25.sp
                block.level == 2u.toUByte() -> 16.5.sp to 23.sp
                else -> 15.sp to 21.sp
            }
            withStyle(ParagraphStyle(lineHeight = lineHeight)) {
                withStyle(
                    SpanStyle(
                        color = baseColor,
                        fontSize = fontSize,
                        fontWeight = FontWeight.SemiBold,
                    )
                ) {
                    appendStyledSpans(
                        spans = block.spans,
                        baseColor = baseColor,
                        colors = colors,
                        onOpenLink = onOpenLink,
                        onOpenMath = onOpenMath,
                    )
                }
            }
        }

        is FfiRichBlock.Paragraph -> {
            withStyle(ParagraphStyle(lineHeight = typography.body.lineHeight)) {
                appendStyledSpans(
                    spans = block.spans,
                    baseColor = baseColor,
                    colors = colors,
                    onOpenLink = onOpenLink,
                    onOpenMath = onOpenMath,
                )
            }
        }

        is FfiRichBlock.ListItem -> {
            val depth = block.depth.toInt().coerceAtMost(6)
            val bullet = when (depth % 3) {
                1 -> "◦"
                2 -> "▪"
                else -> "•"
            }
            val prefix = if (block.ordered) "${block.index}.  " else "$bullet  "
            val baseIndentSp = (depth * 16).sp
            val indentStyle = ParagraphStyle(
                lineHeight = typography.body.lineHeight,
                textIndent = TextIndent(firstLine = baseIndentSp, restLine = (depth * 16 + 16).sp),
            )
            withStyle(indentStyle) {
                withStyle(SpanStyle(color = colors.fgSecondary, fontWeight = FontWeight.Medium)) {
                    append(prefix)
                }
                appendStyledSpans(
                    spans = block.spans,
                    baseColor = baseColor,
                    colors = colors,
                    onOpenLink = onOpenLink,
                    onOpenMath = onOpenMath,
                )
            }
        }

        is FfiRichBlock.BlockQuote,
        is FfiRichBlock.CodeBlock,
        is FfiRichBlock.Table,
        is FfiRichBlock.MathBlock,
        FfiRichBlock.HorizontalRule -> Unit
    }
}

@Composable
private fun RichSpanText(
    spans: List<FfiInlineSpan>,
    rowKey: String,
    blockVersion: Int,
    textColor: Color,
    onOpenLink: (String) -> Unit,
    onOpenMath: ((String, String) -> Unit)?,
    modifier: Modifier = Modifier,
    style: TextStyle = OrbitTheme.typography.body,
) {
    val colors = OrbitTheme.colors
    val interactive = remember(spans) { hasInteractiveSpans(spans) }
    val styled = remember(
        rowKey,
        blockVersion,
        spans,
        textColor,
        colors.isDark,
        if (interactive) onOpenLink else Unit,
        if (interactive) onOpenMath else Unit,
    ) {
        if (!interactive) {
            OrbitStyledTextCache.getOrBuildProse(
                rowKey = rowKey,
                blockVersion = blockVersion,
                headingLevel = -2,
                isDark = colors.isDark,
                color = textColor,
            ) {
                buildAnnotatedString {
                    appendStyledSpans(
                        spans = spans,
                        baseColor = textColor,
                        colors = colors,
                        onOpenLink = null,
                        onOpenMath = null,
                    )
                }
            }
        } else {
            buildAnnotatedString {
                appendStyledSpans(
                    spans = spans,
                    baseColor = textColor,
                    colors = colors,
                    onOpenLink = onOpenLink,
                    onOpenMath = onOpenMath,
                )
            }
        }
    }
    Text(
        text = styled,
        style = style,
        color = textColor,
        modifier = modifier,
    )
}

private fun AnnotatedString.Builder.appendStyledSpans(
    spans: List<FfiInlineSpan>,
    baseColor: Color,
    colors: OrbitColors,
    onOpenLink: ((String) -> Unit)?,
    onOpenMath: ((String, String) -> Unit)?,
) {
    spans.forEach { sp ->
        val url = sp.linkUrl?.trim()?.takeIf { it.isNotEmpty() }
        val isComplexMath = sp.mathComplex && (!sp.mathMl.isNullOrBlank() || sp.text.isNotBlank())
        val mathUnicodeText = sp.mathUnicode?.takeIf { it.isNotBlank() }

        if (isComplexMath && onOpenMath != null) {
            val mathPillStyle = SpanStyle(
                color = colors.primary,
                fontFamily = FontFamily.Monospace,
                fontSize = 13.sp,
                background = colors.subtleFill,
            )
            val tex = sp.text
            val ml = sp.mathMl.orEmpty()
            val label = mathUnicodeText ?: tex.ifBlank { "fx" }
            withLink(
                LinkAnnotation.Clickable(
                    tag = "math:$tex",
                    styles = TextLinkStyles(style = mathPillStyle),
                    linkInteractionListener = LinkInteractionListener { onOpenMath(tex, ml) },
                )
            ) {
                append(" $label ")
            }
            return@forEach
        }

        val decoration = when {
            sp.strikethrough && url != null -> TextDecoration.combine(
                listOf(TextDecoration.LineThrough, TextDecoration.Underline)
            )
            sp.strikethrough -> TextDecoration.LineThrough
            url != null -> TextDecoration.Underline
            else -> TextDecoration.None
        }
        val isMathInline = mathUnicodeText != null || !sp.mathMl.isNullOrBlank()
        val style = SpanStyle(
            color = if (url != null) colors.primary else baseColor,
            fontWeight = if (sp.bold) FontWeight.SemiBold else null,
            fontStyle = if (sp.italic || isMathInline) FontStyle.Italic else null,
            fontFamily = if (sp.inlineCode) FontFamily.Monospace else null,
            fontSize = if (sp.inlineCode) 13.sp else TextUnit.Unspecified,
            background = if (sp.inlineCode) colors.subtleFill else Color.Transparent,
            textDecoration = decoration,
        )
        val displayText = mathUnicodeText ?: sp.text
        if (url != null && onOpenLink != null) {
            withLink(
                LinkAnnotation.Clickable(
                    tag = url,
                    styles = TextLinkStyles(style = style),
                    linkInteractionListener = LinkInteractionListener { onOpenLink(url) },
                )
            ) {
                append(displayText)
            }
        } else {
            withStyle(style) {
                append(displayText)
            }
        }
    }
}

private fun buildCodeBlockAnnotatedString(
    block: FfiRichBlock.CodeBlock,
    showLineNumbers: Boolean,
    defaultFg: Color,
    gutterFg: Color,
): AnnotatedString = buildAnnotatedString {
    if (block.lines.isEmpty()) {
        val rawLines = block.rawCode.split('\n')
        val digits = rawLines.size.toString().length.coerceAtLeast(2)
        rawLines.forEachIndexed { idx, line ->
            if (idx > 0) append('\n')
            if (showLineNumbers) {
                withStyle(SpanStyle(color = gutterFg)) {
                    append("${(idx + 1).toString().padStart(digits)}  ")
                }
            }
            withStyle(SpanStyle(color = defaultFg)) {
                append(line)
            }
        }
        return@buildAnnotatedString
    }

    val digits = block.lines.size.toString().length.coerceAtLeast(2)
    block.lines.forEachIndexed { idx, line ->
        if (idx > 0) append('\n')
        if (showLineNumbers) {
            withStyle(SpanStyle(color = gutterFg)) {
                append("${(idx + 1).toString().padStart(digits)}  ")
            }
        }
        if (line.tokens.isEmpty()) {
            append("")
        } else {
            line.tokens.forEach { tok ->
                pushStyle(
                    SpanStyle(
                        color = parseHexColor(tok.fgHex, defaultFg),
                        fontWeight = if (tok.bold) FontWeight.SemiBold else FontWeight.Normal,
                        fontStyle = if (tok.italic) FontStyle.Italic else FontStyle.Normal,
                    )
                )
                append(tok.text)
                pop()
            }
        }
    }
}

@Composable
internal fun CodeBlockSurface(
    block: FfiRichBlock.CodeBlock,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    var copied by remember(block.rawCode) { mutableStateOf(false) }
    var showLineNumbers by remember(block.rawCode) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val shape = RoundedCornerShape(12.dp)
    val defaultCodeFg = if (colors.isDark) Color(0xFFE6E8EE) else colors.fgPrimary
    val lineCount = remember(block.lines.size, block.rawCode) {
        if (block.lines.isNotEmpty()) block.lines.size else block.rawCode.count { it == '\n' } + 1
    }
    val highlighted = remember(block.rawCode, block.lines.size, colors.isDark, showLineNumbers) {
        OrbitStyledTextCache.getOrBuildCode(
            block = block,
            isDark = colors.isDark,
            showLineNumbers = showLineNumbers,
            defaultFg = defaultCodeFg,
            gutterFg = colors.fgMuted,
        )
    }

    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.code, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs, top = 5.dp, bottom = 5.dp),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
            ) {
                Text(
                    text = block.language.ifBlank { "text" },
                    style = typography.metaMedium,
                    color = colors.fgMuted,
                )
                if (lineCount > 1) {
                    Text(
                        text = "· ${stringResource(R.string.stage_w1_code_lines_count, lineCount)}",
                        style = typography.meta,
                        color = colors.fgTertiary,
                    )
                }
            }
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                if (lineCount > 1) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .background(if (showLineNumbers) colors.subtleFill else Color.Transparent, CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                showLineNumbers = !showLineNumbers
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = "#",
                            style = typography.codeMedium,
                            color = if (showLineNumbers) colors.fgPrimary else colors.fgMuted,
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .clickable {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                            cm?.setPrimaryClip(ClipData.newPlainText("Code block", block.rawCode))
                            copied = true
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                        contentDescription = stringResource(R.string.nav_copy),
                        tint = if (copied) colors.directAdded else colors.fgMuted,
                        size = 14.dp,
                    )
                }
            }
        }
        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

        SelectionContainer {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState())
                    .padding(OrbitSpacing.md),
            ) {
                Text(
                    text = highlighted,
                    style = typography.code.copy(lineHeight = 19.sp),
                )
            }
        }
    }
}

private fun estimateTableColumnWidthsDp(block: FfiRichBlock.Table, colCount: Int): List<Dp> {
    return List(colCount) { colIdx ->
        var maxChars = block.headers.getOrNull(colIdx)?.spans?.sumOf { it.text.length } ?: 0
        block.rows.forEach { row ->
            val len = row.cells.getOrNull(colIdx)?.spans?.sumOf { it.text.length } ?: 0
            if (len > maxChars) maxChars = len
        }
        val estimated = (maxChars.coerceAtLeast(6) * 8 + 28).coerceIn(96, 256)
        estimated.dp
    }
}

@Composable
private fun MarkdownTableSurface(
    block: FfiRichBlock.Table,
    rowKeyPrefix: String,
    textColor: Color,
    onOpenLink: (String) -> Unit,
    onOpenMath: ((String, String) -> Unit)?,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val scrollState = rememberScrollState()
    val colCount = maxOf(
        block.headers.size,
        block.rows.maxOfOrNull { it.cells.size } ?: 0,
        1,
    )
    val colWidths = remember(block, colCount) { estimateTableColumnWidthsDp(block, colCount) }
    val shape = RoundedCornerShape(OrbitSpacing.md)
    val edgeFadeColor = colors.code

    @Composable
    fun TableCellBox(
        cell: FfiTableCell?,
        isHeader: Boolean,
        rowIdx: Int,
        colIndex: Int,
    ) {
        val align = block.alignments.getOrNull(colIndex) ?: FfiTableAlignment.NONE
        val boxAlign = when (align) {
            FfiTableAlignment.CENTER -> Alignment.Center
            FfiTableAlignment.RIGHT -> Alignment.CenterEnd
            else -> Alignment.CenterStart
        }
        val spans = cell?.spans.orEmpty()
        Box(
            modifier = Modifier
                .width(colWidths[colIndex])
                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
            contentAlignment = boxAlign,
        ) {
            RichSpanText(
                spans = spans,
                rowKey = "$rowKeyPrefix:${if (isHeader) "h" else "r$rowIdx"}:c$colIndex",
                blockVersion = spans.hashCode(),
                textColor = if (isHeader) colors.fgPrimary else textColor,
                style = if (isHeader) typography.subheadSemiBold else typography.subhead,
                onOpenLink = onOpenLink,
                onOpenMath = onOpenMath,
            )
        }
    }

    Box(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.code, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .drawWithContent {
                drawContent()
                val fadeWidthPx = 20.dp.toPx()
                if (scrollState.canScrollBackward) {
                    drawRect(
                        brush = Brush.horizontalGradient(
                            colors = listOf(edgeFadeColor.copy(alpha = 0.92f), Color.Transparent),
                            startX = 0f,
                            endX = fadeWidthPx,
                        ),
                        topLeft = Offset.Zero,
                        size = Size(fadeWidthPx, size.height),
                    )
                }
                if (scrollState.canScrollForward) {
                    drawRect(
                        brush = Brush.horizontalGradient(
                            colors = listOf(Color.Transparent, edgeFadeColor.copy(alpha = 0.92f)),
                            startX = size.width - fadeWidthPx,
                            endX = size.width,
                        ),
                        topLeft = Offset(size.width - fadeWidthPx, 0f),
                        size = Size(fadeWidthPx, size.height),
                    )
                }
            },
    ) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(scrollState),
        ) {
            Column(
                modifier = Modifier.width(IntrinsicSize.Max),
            ) {
                if (block.headers.isNotEmpty()) {
                    Row(
                        modifier = Modifier
                            .background(colors.subtleFill)
                            .height(IntrinsicSize.Min),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        for (colIdx in 0 until colCount) {
                            if (colIdx > 0) {
                                Box(
                                    modifier = Modifier
                                        .width(OrbitSpacing.hairline)
                                        .fillMaxHeight()
                                        .background(colors.hairline)
                                )
                            }
                            TableCellBox(
                                cell = block.headers.getOrNull(colIdx),
                                isHeader = true,
                                rowIdx = -1,
                                colIndex = colIdx,
                            )
                        }
                    }
                }
                block.rows.forEachIndexed { rowIdx, row ->
                    HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                    Row(
                        modifier = Modifier
                            .background(if (rowIdx % 2 == 1) colors.subtleFill.copy(alpha = 0.45f) else Color.Transparent)
                            .height(IntrinsicSize.Min),
                        verticalAlignment = Alignment.Top,
                    ) {
                        for (colIdx in 0 until colCount) {
                            if (colIdx > 0) {
                                Box(
                                    modifier = Modifier
                                        .width(OrbitSpacing.hairline)
                                        .fillMaxHeight()
                                        .background(colors.hairline)
                                )
                            }
                            TableCellBox(
                                cell = row.cells.getOrNull(colIdx),
                                isHeader = false,
                                rowIdx = rowIdx,
                                colIndex = colIdx,
                            )
                        }
                    }
                }
            }
        }
    }
}

internal fun buildHighlightedLine(line: FfiHighlightedLine, fallbackFg: Color): AnnotatedString =
    buildAnnotatedString {
        line.tokens.forEach { tok ->
            pushStyle(
                SpanStyle(
                    color = parseHexColor(tok.fgHex, fallbackFg),
                    fontWeight = if (tok.bold) FontWeight.SemiBold else FontWeight.Normal,
                    fontStyle = if (tok.italic) FontStyle.Italic else FontStyle.Normal,
                )
            )
            append(tok.text)
            pop()
        }
    }
