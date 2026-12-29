package dev.orbit.android.ui.stage

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.util.LruCache
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.DisableSelection
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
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
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextIndent
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.orbit.android.R
import dev.orbit.android.ffi.OrbitDecodedOvdl
import dev.orbit.android.ffi.OrbitFastJniBridge
import dev.orbit.android.ui.theme.OrbitColors
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.OrbitTypographyScale
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiDiagramKind
import uniffi.orbit_ffi_uniffi.FfiHighlightedLine
import uniffi.orbit_ffi_uniffi.FfiHighlightedToken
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
    val contentLength: Int,
    val headingLevel: Int,
    val isDark: Boolean,
    val colorArgb: Int,
    val primaryArgb: Int,
    val subtleFillArgb: Int,
)

private data class CodeBlockCacheKey(
    val contentKey: String,
    val codeLength: Int,
    val language: String,
    val lineCount: Int,
    val tokenDigest: Int,
    val isDark: Boolean,
    val defaultFgArgb: Int,
)

private const val INVALID_HEX_SENTINEL = Long.MIN_VALUE

private fun estimateAnnotatedWeight(text: AnnotatedString): Int =
    (text.length + text.spanStyles.size * 24 + text.paragraphStyles.size * 16).coerceAtLeast(1)

private fun computeTokenDigest(lines: List<FfiHighlightedLine>): Int {
    if (lines.isEmpty()) return 0
    var hash = lines.size
    val firstTokens = lines.first().tokens
    hash = hash * 31 + firstTokens.size
    firstTokens.firstOrNull()?.let { tok ->
        hash = hash * 31 + if (tok.fgRgb != 0u) tok.fgRgb.toInt() else tok.fgHex.hashCode()
        hash = hash * 31 + if (tok.lightFgRgb != 0u) tok.lightFgRgb.toInt() else (tok.lightFgHex?.hashCode() ?: 0)
        hash = hash * 31 + tok.text.length
    }
    val lastTokens = lines.last().tokens
    hash = hash * 31 + lastTokens.size
    lastTokens.lastOrNull()?.let { tok ->
        hash = hash * 31 + if (tok.fgRgb != 0u) tok.fgRgb.toInt() else tok.fgHex.hashCode()
        hash = hash * 31 + if (tok.lightFgRgb != 0u) tok.lightFgRgb.toInt() else (tok.lightFgHex?.hashCode() ?: 0)
        hash = hash * 31 + tok.text.hashCode()
    }
    if (lines.size > 2) {
        val midTokens = lines[lines.size ushr 1].tokens
        hash = hash * 31 + midTokens.size
        midTokens.firstOrNull()?.let { tok ->
            hash = hash * 31 + if (tok.fgRgb != 0u) tok.fgRgb.toInt() else tok.fgHex.hashCode()
            hash = hash * 31 + if (tok.lightFgRgb != 0u) tok.lightFgRgb.toInt() else (tok.lightFgHex?.hashCode() ?: 0)
        }
    }
    return hash
}

private fun countSpansChars(spans: List<FfiInlineSpan>): Int {
    var total = 0
    for (i in spans.indices) {
        val sp = spans[i]
        total += sp.mathUnicode?.takeIf { it.isNotBlank() }?.length ?: sp.text.length
    }
    return total
}

private fun countBlockChars(block: FfiRichBlock): Int = when (block) {
    is FfiRichBlock.Heading -> countSpansChars(block.spans)
    is FfiRichBlock.Paragraph -> countSpansChars(block.spans)
    is FfiRichBlock.ListItem -> countSpansChars(block.spans)
    is FfiRichBlock.BlockQuote -> countSpansChars(block.spans)
    is FfiRichBlock.CodeBlock -> block.rawCode.length
    is FfiRichBlock.MathBlock -> block.tex.length
    is FfiRichBlock.Media -> block.url.length + block.alt.length
    is FfiRichBlock.Table,
    FfiRichBlock.HorizontalRule -> 0
}

internal fun countCodeLines(block: FfiRichBlock.CodeBlock): Int {
    if (block.lines.isNotEmpty()) return block.lines.size
    val raw = block.rawCode
    var count = 1
    for (i in 0 until raw.length) {
        if (raw[i] == '\n') count += 1
    }
    return count
}

/**
 * Bounded weighted LRU `AnnotatedString` cache (`H-21`) keyed by content identity and active
 * theme palette tokens for zero-reparse scrolling across long conversations and code blocks.
 */
internal object OrbitStyledTextCache {
    private const val MAX_PROSE_WEIGHT = 256 * 1024
    private const val MAX_CODE_WEIGHT = 512 * 1024
    private const val MAX_SINGLE_PROSE_WEIGHT = MAX_PROSE_WEIGHT / 4
    private const val MAX_SINGLE_CODE_WEIGHT = MAX_CODE_WEIGHT / 4
    private const val MAX_HEX_CACHE_ENTRIES = 256

    private val lock = Any()
    private val proseCache = object : LruCache<StyledTextCacheKey, AnnotatedString>(MAX_PROSE_WEIGHT) {
        override fun sizeOf(key: StyledTextCacheKey, value: AnnotatedString): Int =
            estimateAnnotatedWeight(value)
    }
    private val codeCache = object : LruCache<CodeBlockCacheKey, AnnotatedString>(MAX_CODE_WEIGHT) {
        override fun sizeOf(key: CodeBlockCacheKey, value: AnnotatedString): Int =
            estimateAnnotatedWeight(value)
    }
    private val hexColorCache = LruCache<String, Long>(MAX_HEX_CACHE_ENTRIES)

    fun parseHexColorCached(hex: String?, fallback: Color): Color {
        if (hex.isNullOrBlank()) return fallback
        val cached = synchronized(lock) { hexColorCache.get(hex) }
        if (cached != null) {
            return if (cached == INVALID_HEX_SENTINEL) fallback else Color(cached)
        }
        val clean = hex.trim().removePrefix("#")
        val parsed = if (clean.length == 6 || clean.length == 8) {
            clean.toLongOrNull(16)?.let { raw ->
                if (clean.length == 6) raw or 0xFF000000L else raw
            } ?: INVALID_HEX_SENTINEL
        } else {
            INVALID_HEX_SENTINEL
        }
        synchronized(lock) { hexColorCache.put(hex, parsed) }
        return if (parsed == INVALID_HEX_SENTINEL) fallback else Color(parsed)
    }

    fun getOrBuildProse(
        rowKey: String,
        blockVersion: Int,
        contentLength: Int,
        headingLevel: Int,
        isDark: Boolean,
        color: Color,
        colors: OrbitColors,
        skipCache: Boolean = false,
        builder: () -> AnnotatedString,
    ): AnnotatedString {
        if (skipCache) return builder()
        val key = StyledTextCacheKey(
            rowKey = rowKey,
            blockVersion = blockVersion,
            contentLength = contentLength,
            headingLevel = headingLevel,
            isDark = isDark,
            colorArgb = color.toArgb(),
            primaryArgb = colors.primary.toArgb(),
            subtleFillArgb = colors.subtleFill.toArgb(),
        )
        synchronized(lock) {
            proseCache.get(key)?.let { return it }
        }
        val built = builder()
        if (estimateAnnotatedWeight(built) <= MAX_SINGLE_PROSE_WEIGHT) {
            synchronized(lock) {
                proseCache.put(key, built)
            }
        }
        return built
    }

    fun getOrBuildCode(
        block: FfiRichBlock.CodeBlock,
        isDark: Boolean,
        defaultFg: Color,
        tokenDigest: Int = computeTokenDigest(block.lines),
        skipCache: Boolean = false,
    ): AnnotatedString {
        if (skipCache) {
            return buildCodeBlockAnnotatedString(
                block = block,
                isDark = isDark,
                defaultFg = defaultFg,
            )
        }
        val contentKey = block.contentHash.takeIf { it.isNotEmpty() } ?: block.rawCode
        val key = CodeBlockCacheKey(
            contentKey = contentKey,
            codeLength = block.rawCode.length,
            language = block.language,
            lineCount = block.lines.size,
            tokenDigest = tokenDigest,
            isDark = isDark,
            defaultFgArgb = defaultFg.toArgb(),
        )
        synchronized(lock) {
            codeCache.get(key)?.let { return it }
        }
        val built = buildCodeBlockAnnotatedString(
            block = block,
            isDark = isDark,
            defaultFg = defaultFg,
        )
        if (estimateAnnotatedWeight(built) <= MAX_SINGLE_CODE_WEIGHT) {
            synchronized(lock) {
                codeCache.put(key, built)
            }
        }
        return built
    }
}

internal fun packedRgbToComposeColor(rgb: UInt): Color =
    Color(0xFF000000L or (rgb.toLong() and 0x00FFFFFFL))

internal fun resolveHighlightTokenColor(
    token: FfiHighlightedToken,
    fallbackFg: Color,
    isDark: Boolean,
): Color {
    if (isDark) {
        if (token.fgRgb != 0u) {
            return packedRgbToComposeColor(token.fgRgb)
        }
        return OrbitStyledTextCache.parseHexColorCached(token.fgHex, fallbackFg)
    }
    if (token.lightFgRgb != 0u) {
        return packedRgbToComposeColor(token.lightFgRgb)
    }
    val lightHex = token.lightFgHex?.takeIf { it.isNotBlank() }
    if (lightHex != null) {
        return OrbitStyledTextCache.parseHexColorCached(lightHex, fallbackFg)
    }
    val darkColor = if (token.fgRgb != 0u) {
        packedRgbToComposeColor(token.fgRgb)
    } else {
        OrbitStyledTextCache.parseHexColorCached(token.fgHex, fallbackFg)
    }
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

private val OrbitBlockButtonRipple = ripple(bounded = true)

/**
 * Shared compact Material 3 icon/toggle button for Stage Markdown, Math, Code, and Diagram headers.
 * Keeps a sleek `32.dp` visual circular surface centered inside a full `48.dp` hit target with
 * bounded circular ripple and proper [Role.Button] / [Role.Switch] TalkBack semantics.
 */
@Composable
internal fun OrbitBlockHeaderIconButton(
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    active: Boolean = false,
    isToggle: Boolean = false,
    visualSize: Dp = 32.dp,
    content: @Composable () -> Unit,
) {
    val colors = OrbitTheme.colors
    val interactionSource = remember { MutableInteractionSource() }
    val bgColor = if (active) colors.tonalContainer else Color.Transparent
    val interactionModifier = if (isToggle) {
        Modifier.toggleable(
            value = active,
            interactionSource = interactionSource,
            indication = null,
            role = Role.Switch,
            onValueChange = { onClick() },
        )
    } else {
        Modifier.clickable(
            interactionSource = interactionSource,
            indication = null,
            role = Role.Button,
            onClick = onClick,
        )
    }
    Box(
        modifier = modifier
            .sizeIn(minWidth = OrbitSpacing.touchTarget, minHeight = OrbitSpacing.touchTarget)
            .semantics(mergeDescendants = true) {
                this.contentDescription = contentDescription
            }
            .then(interactionModifier),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .defaultMinSize(minWidth = visualSize, minHeight = visualSize)
                .clip(CircleShape)
                .background(bgColor, CircleShape)
                .indication(interactionSource, OrbitBlockButtonRipple)
                .padding(horizontal = OrbitSpacing.xs),
            contentAlignment = Alignment.Center,
        ) {
            content()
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
    is FfiRichBlock.Media,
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
    val latestOpenLink by rememberUpdatedState(openLink)
    val latestOpenMath by rememberUpdatedState(openMath)
    val hasMathHandler = openMath != null
    val formulaFallbackLabel = stringResource(R.string.stage_w1_math_formula_pill)
    val stableLinkCallback: (String) -> Unit = remember { { url: String -> latestOpenLink(url) } }
    val stableMathCallback: ((String, String) -> Unit)? = remember(hasMathHandler) {
        if (hasMathHandler) {
            { tex: String, ml: String -> latestOpenMath?.invoke(tex, ml) ?: Unit }
        } else {
            null
        }
    }

    when (block) {
        is FfiRichBlock.Heading -> {
            val level = block.level.toInt()
            val interactive = remember(block.spans) { hasInteractiveSpans(block.spans) }
            val contentLength = remember(block.spans) { countSpansChars(block.spans) }
            val styled = remember(
                row.stableKey,
                row.blockVersion,
                contentLength,
                level,
                colors.isDark,
                colors.primary,
                colors.subtleFill,
                textColor,
                interactive,
                hasMathHandler,
                formulaFallbackLabel,
                row.isTurnActive,
            ) {
                if (!interactive) {
                    OrbitStyledTextCache.getOrBuildProse(
                        rowKey = row.stableKey,
                        blockVersion = row.blockVersion,
                        contentLength = contentLength,
                        headingLevel = level,
                        isDark = colors.isDark,
                        color = textColor,
                        colors = colors,
                        skipCache = row.isTurnActive,
                    ) {
                        buildSingleProseBlockAnnotatedString(
                            block = block,
                            baseColor = textColor,
                            colors = colors,
                            typography = typography,
                            formulaFallbackLabel = formulaFallbackLabel,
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
                        formulaFallbackLabel = formulaFallbackLabel,
                        onOpenLink = stableLinkCallback,
                        onOpenMath = stableMathCallback,
                    )
                }
            }
            SelectionContainer(modifier = modifier.fillMaxWidth()) {
                Text(
                    text = styled,
                    style = typography.body,
                    color = textColor,
                    modifier = Modifier
                        .fillMaxWidth()
                        .semantics { heading() },
                )
            }
        }

        is FfiRichBlock.Paragraph -> {
            val interactive = remember(block.spans) { hasInteractiveSpans(block.spans) }
            val contentLength = remember(block.spans) { countSpansChars(block.spans) }
            val styled = remember(
                row.stableKey,
                row.blockVersion,
                contentLength,
                colors.isDark,
                colors.primary,
                colors.subtleFill,
                textColor,
                interactive,
                hasMathHandler,
                formulaFallbackLabel,
                row.isTurnActive,
            ) {
                if (!interactive) {
                    OrbitStyledTextCache.getOrBuildProse(
                        rowKey = row.stableKey,
                        blockVersion = row.blockVersion,
                        contentLength = contentLength,
                        headingLevel = 0,
                        isDark = colors.isDark,
                        color = textColor,
                        colors = colors,
                        skipCache = row.isTurnActive,
                    ) {
                        buildSingleProseBlockAnnotatedString(
                            block = block,
                            baseColor = textColor,
                            colors = colors,
                            typography = typography,
                            formulaFallbackLabel = formulaFallbackLabel,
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
                        formulaFallbackLabel = formulaFallbackLabel,
                        onOpenLink = stableLinkCallback,
                        onOpenMath = stableMathCallback,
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
                        onOpenLink = stableLinkCallback,
                        onOpenMath = stableMathCallback,
                        formulaFallbackLabel = formulaFallbackLabel,
                        isStreaming = row.isTurnActive,
                    )
                }
            } else {
                val interactive = remember(block.spans) { hasInteractiveSpans(block.spans) }
                val contentLength = remember(block.spans) { countSpansChars(block.spans) }
                val styled = remember(
                    row.stableKey,
                    row.blockVersion,
                    contentLength,
                    colors.isDark,
                    colors.primary,
                    colors.subtleFill,
                    textColor,
                    interactive,
                    hasMathHandler,
                    formulaFallbackLabel,
                    row.isTurnActive,
                ) {
                    if (!interactive) {
                        OrbitStyledTextCache.getOrBuildProse(
                            rowKey = row.stableKey,
                            blockVersion = row.blockVersion,
                            contentLength = contentLength,
                            headingLevel = -1,
                            isDark = colors.isDark,
                            color = textColor,
                            colors = colors,
                            skipCache = row.isTurnActive,
                        ) {
                            buildSingleProseBlockAnnotatedString(
                                block = block,
                                baseColor = textColor,
                                colors = colors,
                                typography = typography,
                                formulaFallbackLabel = formulaFallbackLabel,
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
                            formulaFallbackLabel = formulaFallbackLabel,
                            onOpenLink = stableLinkCallback,
                            onOpenMath = stableMathCallback,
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
                    onOpenLink = stableLinkCallback,
                    onOpenMath = stableMathCallback,
                    formulaFallbackLabel = formulaFallbackLabel,
                    isStreaming = row.isTurnActive,
                )
            }
        }

        is FfiRichBlock.CodeBlock -> {
            val diagramKind = remember(block.diagramKind, block.language, block.rawCode, block.contentHash) {
                resolveCodeBlockDiagramKind(block)
            }
            if (diagramKind != null && LocalDiagramRenderer.current != null) {
                DiagramBlockSurface(
                    kind = diagramKind,
                    block = block,
                    modifier = modifier,
                    isStreaming = row.isTurnActive,
                    enableSelection = true,
                    stateKey = row.stableKey,
                )
            } else {
                CodeBlockSurface(
                    block = block,
                    modifier = modifier,
                    enableSelection = true,
                    isStreaming = row.isTurnActive,
                    stateKey = row.stableKey,
                )
            }
        }

        is FfiRichBlock.Table -> {
            SelectionContainer(modifier = modifier.fillMaxWidth()) {
                MarkdownTableSurface(
                    block = block,
                    rowKeyPrefix = row.stableKey,
                    textColor = textColor,
                    onOpenLink = stableLinkCallback,
                    onOpenMath = stableMathCallback,
                    formulaFallbackLabel = formulaFallbackLabel,
                    isStreaming = row.isTurnActive,
                )
            }
        }

        is FfiRichBlock.MathBlock -> {
            MathBlockSurface(
                block = block,
                textColor = textColor,
                onExpand = openMath?.let { { latestOpenMath?.invoke(block.tex, block.mathMl) } },
                modifier = modifier,
                enableSelection = true,
                stateKey = row.stableKey,
            )
        }

        is FfiRichBlock.Media -> {
            OrbitInlineMediaBlock(
                url = block.url,
                alt = block.alt,
                mediaKind = block.mediaKind,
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
    data class Media(val block: FfiRichBlock.Media) : MarkdownRenderSegment()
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
    is FfiRichBlock.Media,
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
                is FfiRichBlock.Media -> result += MarkdownRenderSegment.Media(block)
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
    cacheKeyPrefix: String = "",
    isStreaming: Boolean = false,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val openLink = rememberEffectiveLinkOpener()
    val openMath = LocalMathLightboxHandler.current
    val latestOpenLink by rememberUpdatedState(openLink)
    val latestOpenMath by rememberUpdatedState(openMath)
    val hasMathHandler = openMath != null
    val formulaFallbackLabel = stringResource(R.string.stage_w1_math_formula_pill)
    val stableLinkCallback: (String) -> Unit = remember { { url: String -> latestOpenLink(url) } }
    val stableMathCallback: ((String, String) -> Unit)? = remember(hasMathHandler) {
        if (hasMathHandler) {
            { tex: String, ml: String -> latestOpenMath?.invoke(tex, ml) ?: Unit }
        } else {
            null
        }
    }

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
    val keyPrefix = if (cacheKeyPrefix.isNotEmpty()) "$cacheKeyPrefix:" else ""

    SelectionContainer {
        Column(
            modifier = modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            segments.forEachIndexed { segIdx, seg ->
                key(segIdx, seg::class) {
                    when (seg) {
                        is MarkdownRenderSegment.ProseRun -> {
                            val interactive = remember(seg.blocks) { seg.blocks.any(::blockHasInteractiveSpans) }
                            val version = remember(seg.blocks) { seg.blocks.hashCode() }
                            val contentLength = remember(seg.blocks) { seg.blocks.sumOf(::countBlockChars) }
                            val singleHeading = if (seg.blocks.size == 1) {
                                seg.blocks[0] as? FfiRichBlock.Heading
                            } else {
                                null
                            }
                            val combined = remember(
                                keyPrefix,
                                segIdx,
                                seg.blocks,
                                version,
                                contentLength,
                                textColor,
                                colors.isDark,
                                colors.primary,
                                colors.subtleFill,
                                interactive,
                                hasMathHandler,
                                formulaFallbackLabel,
                                isStreaming,
                            ) {
                                if (!interactive) {
                                    OrbitStyledTextCache.getOrBuildProse(
                                        rowKey = "${keyPrefix}prose-run:$segIdx:${seg.blocks.size}",
                                        blockVersion = version,
                                        contentLength = contentLength,
                                        headingLevel = singleHeading?.level?.toInt() ?: 0,
                                        isDark = colors.isDark,
                                        color = textColor,
                                        colors = colors,
                                        skipCache = isStreaming,
                                    ) {
                                        buildCombinedProseAnnotatedString(
                                            blocks = seg.blocks,
                                            baseColor = textColor,
                                            colors = colors,
                                            typography = typography,
                                            formulaFallbackLabel = formulaFallbackLabel,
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
                                        formulaFallbackLabel = formulaFallbackLabel,
                                        onOpenLink = stableLinkCallback,
                                        onOpenMath = stableMathCallback,
                                    )
                                }
                            }
                            Text(
                                text = combined,
                                style = typography.body,
                                color = textColor,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .then(
                                        if (singleHeading != null) Modifier.semantics { heading() } else Modifier
                                    ),
                            )
                        }

                        is MarkdownRenderSegment.TaskListItem -> {
                            val blockVersion = remember(seg.block) { seg.block.hashCode() }
                            TaskListItemRow(
                                item = seg.block,
                                rowKey = "${keyPrefix}task:$segIdx",
                                blockVersion = blockVersion,
                                textColor = textColor,
                                onOpenLink = stableLinkCallback,
                                onOpenMath = stableMathCallback,
                                formulaFallbackLabel = formulaFallbackLabel,
                                isStreaming = isStreaming,
                            )
                        }

                        is MarkdownRenderSegment.BlockQuote -> {
                            val blockVersion = remember(seg.block) { seg.block.hashCode() }
                            BlockQuoteRow(
                                block = seg.block,
                                rowKey = "${keyPrefix}bq:$segIdx",
                                blockVersion = blockVersion,
                                onOpenLink = stableLinkCallback,
                                onOpenMath = stableMathCallback,
                                formulaFallbackLabel = formulaFallbackLabel,
                                isStreaming = isStreaming,
                            )
                        }

                        is MarkdownRenderSegment.CodeBlock -> {
                            val diagramKind = remember(
                                seg.block.diagramKind,
                                seg.block.language,
                                seg.block.rawCode,
                                seg.block.contentHash,
                            ) {
                                resolveCodeBlockDiagramKind(seg.block)
                            }
                            val segStateKey = "${keyPrefix}code:$segIdx"
                            if (diagramKind != null && LocalDiagramRenderer.current != null) {
                                DiagramBlockSurface(
                                    kind = diagramKind,
                                    block = seg.block,
                                    isStreaming = isStreaming,
                                    enableSelection = false,
                                    stateKey = segStateKey,
                                )
                            } else {
                                CodeBlockSurface(
                                    block = seg.block,
                                    enableSelection = false,
                                    isStreaming = isStreaming,
                                    stateKey = segStateKey,
                                )
                            }
                        }

                        is MarkdownRenderSegment.Table -> {
                            MarkdownTableSurface(
                                block = seg.block,
                                rowKeyPrefix = "${keyPrefix}tbl:$segIdx",
                                textColor = textColor,
                                onOpenLink = stableLinkCallback,
                                onOpenMath = stableMathCallback,
                                formulaFallbackLabel = formulaFallbackLabel,
                                isStreaming = isStreaming,
                            )
                        }

                        is MarkdownRenderSegment.MathBlock -> {
                            MathBlockSurface(
                                block = seg.block,
                                textColor = textColor,
                                onExpand = openMath?.let {
                                    { latestOpenMath?.invoke(seg.block.tex, seg.block.mathMl) }
                                },
                                enableSelection = false,
                                stateKey = "${keyPrefix}math:$segIdx",
                            )
                        }

                        is MarkdownRenderSegment.Media -> {
                            OrbitInlineMediaBlock(
                                url = seg.block.url,
                                alt = seg.block.alt,
                                mediaKind = seg.block.mediaKind,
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
}

@Composable
private fun TaskListItemRow(
    item: FfiRichBlock.ListItem,
    rowKey: String,
    blockVersion: Int,
    textColor: Color,
    onOpenLink: (String) -> Unit,
    onOpenMath: ((String, String) -> Unit)?,
    formulaFallbackLabel: String,
    isStreaming: Boolean = false,
) {
    val colors = OrbitTheme.colors
    val checked = item.checked == true
    val nestedIndentDp = (item.depth.toInt().coerceAtMost(6) * 16).dp
    val stateLabel = stringResource(
        if (checked) R.string.w2_auto_status_completed else R.string.w2_auto_status_pending
    )
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = nestedIndentDp)
            .semantics { stateDescription = stateLabel },
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        verticalAlignment = Alignment.Top,
    ) {
        DisableSelection {
            val boxShape = RoundedCornerShape(OrbitRadius.xs)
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
        }
        RichSpanText(
            spans = item.spans,
            rowKey = rowKey,
            blockVersion = blockVersion,
            textColor = if (checked) colors.fgMuted else textColor,
            onOpenLink = onOpenLink,
            onOpenMath = onOpenMath,
            formulaFallbackLabel = formulaFallbackLabel,
            isStreaming = isStreaming,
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
    formulaFallbackLabel: String,
    isStreaming: Boolean = false,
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
            formulaFallbackLabel = formulaFallbackLabel,
            isStreaming = isStreaming,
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
    enableSelection: Boolean = true,
    stateKey: Any = Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val scrollState = rememberScrollState()
    var copied by remember(stateKey) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val mathShape = RoundedCornerShape(OrbitRadius.lg)
    val expandLabel = stringResource(R.string.stage_w1_math_expand)
    val copyLabel = stringResource(if (copied) R.string.nav_copied else R.string.nav_copy)
    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(mathShape)
            .background(colors.code, mathShape)
            .border(OrbitSpacing.hairline, colors.hairline, mathShape),
    ) {
        DisableSelection {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.stage_w1_math_label),
                    style = typography.metaMedium,
                    color = colors.fgSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier
                        .weight(1f)
                        .padding(end = OrbitSpacing.xs),
                )
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (onExpand != null) {
                        OrbitBlockHeaderIconButton(
                            contentDescription = expandLabel,
                            onClick = {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                onExpand()
                            },
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Maximize2,
                                contentDescription = null,
                                tint = colors.fgSecondary,
                                size = 14.dp,
                            )
                        }
                    }
                    OrbitBlockHeaderIconButton(
                        contentDescription = copyLabel,
                        onClick = {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                            cm?.setPrimaryClip(ClipData.newPlainText("LaTeX", block.tex))
                            copied = true
                        },
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = null,
                            tint = if (copied) colors.directAdded else colors.fgSecondary,
                            size = 14.dp,
                        )
                    }
                }
            }
        }
        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
        val displayMath = remember(block.unicodeFallback, block.tex) {
            block.unicodeFallback?.trim()?.takeIf { it.isNotEmpty() } ?: block.tex.trim()
        }
        val mathArgb = textColor.toArgb()
        // Collision-free cache key using full LaTeX source (no 32-bit hashCode() collisions).
        val mathOvdlKey = remember(block.tex, mathArgb) {
            "math|$mathArgb|${block.tex}"
        }
        var mathOvdl by remember(stateKey, mathOvdlKey) {
            mutableStateOf<OrbitDecodedOvdl?>(OrbitOvdlDisplayCache.get(mathOvdlKey))
        }
        LaunchedEffect(mathOvdlKey) {
            if (mathOvdl != null) return@LaunchedEffect
            OrbitOvdlDisplayCache.get(mathOvdlKey)?.let { cached ->
                mathOvdl = cached
                return@LaunchedEffect
            }
            val compiled = withContext(Dispatchers.Default) {
                OrbitFastJniBridge.compileMathToOvdl(
                    latex = block.tex,
                    displayMode = true,
                    baseFontPt = 16f,
                    argbColor = mathArgb,
                )
            }
            if (compiled != null && compiled.commands.isNotEmpty()) {
                OrbitOvdlDisplayCache.put(mathOvdlKey, compiled)
                mathOvdl = compiled
            }
        }
        val readyMathOvdl = mathOvdl
        val mathBodyStyle = if (!block.unicodeFallback.isNullOrBlank()) typography.body else typography.code
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .then(
                    if (onExpand != null) {
                        Modifier.clickable(
                            role = Role.Button,
                            onClickLabel = expandLabel,
                            onClick = onExpand,
                        )
                    } else {
                        Modifier
                    }
                )
                .orbitHorizontalScrollDrawerArbitration(scrollState)
                .horizontalScroll(scrollState)
                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
        ) {
            if (readyMathOvdl != null && readyMathOvdl.commands.isNotEmpty()) {
                OrbitOvdlComposeCanvas(
                    displayList = readyMathOvdl,
                    contentDescriptionText = displayMath,
                    modifier = Modifier
                        .width(readyMathOvdl.widthPt.coerceIn(48f, 2400f).dp)
                        .height(readyMathOvdl.heightPt.coerceIn(24f, 640f).dp),
                )
            } else if (enableSelection) {
                SelectionContainer {
                    Text(
                        text = displayMath,
                        style = mathBodyStyle,
                        color = textColor,
                    )
                }
            } else {
                Text(
                    text = displayMath,
                    style = mathBodyStyle,
                    color = textColor,
                )
            }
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
    formulaFallbackLabel: String,
    onOpenLink: ((String) -> Unit)?,
    onOpenMath: ((String, String) -> Unit)?,
): AnnotatedString = buildAnnotatedString {
    appendProseBlock(
        block = block,
        baseColor = baseColor,
        colors = colors,
        typography = typography,
        formulaFallbackLabel = formulaFallbackLabel,
        onOpenLink = onOpenLink,
        onOpenMath = onOpenMath,
    )
}

private fun buildCombinedProseAnnotatedString(
    blocks: List<FfiRichBlock>,
    baseColor: Color,
    colors: OrbitColors,
    typography: OrbitTypographyScale,
    formulaFallbackLabel: String,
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
            formulaFallbackLabel = formulaFallbackLabel,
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
    formulaFallbackLabel: String,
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
                        formulaFallbackLabel = formulaFallbackLabel,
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
                    formulaFallbackLabel = formulaFallbackLabel,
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
                withStyle(
                    SpanStyle(
                        color = colors.fgSecondary,
                        fontWeight = FontWeight.Medium,
                        fontFeatureSettings = if (block.ordered) "tnum" else null,
                    )
                ) {
                    append(prefix)
                }
                appendStyledSpans(
                    spans = block.spans,
                    baseColor = baseColor,
                    colors = colors,
                    formulaFallbackLabel = formulaFallbackLabel,
                    onOpenLink = onOpenLink,
                    onOpenMath = onOpenMath,
                )
            }
        }

        is FfiRichBlock.BlockQuote,
        is FfiRichBlock.CodeBlock,
        is FfiRichBlock.Table,
        is FfiRichBlock.MathBlock,
        is FfiRichBlock.Media,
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
    formulaFallbackLabel: String,
    modifier: Modifier = Modifier,
    style: TextStyle = OrbitTheme.typography.body,
    isStreaming: Boolean = false,
) {
    val colors = OrbitTheme.colors
    val latestOpenLink by rememberUpdatedState(onOpenLink)
    val latestOpenMath by rememberUpdatedState(onOpenMath)
    val hasMathHandler = onOpenMath != null
    val stableLinkCallback: (String) -> Unit = remember { { url: String -> latestOpenLink(url) } }
    val stableMathCallback: ((String, String) -> Unit)? = remember(hasMathHandler) {
        if (hasMathHandler) {
            { tex: String, ml: String -> latestOpenMath?.invoke(tex, ml) ?: Unit }
        } else {
            null
        }
    }
    val interactive = remember(spans) { hasInteractiveSpans(spans) }
    val contentLength = remember(spans) { countSpansChars(spans) }
    val styled = remember(
        rowKey,
        blockVersion,
        contentLength,
        spans,
        textColor,
        colors.isDark,
        colors.primary,
        colors.subtleFill,
        interactive,
        hasMathHandler,
        formulaFallbackLabel,
        isStreaming,
    ) {
        if (!interactive) {
            OrbitStyledTextCache.getOrBuildProse(
                rowKey = rowKey,
                blockVersion = blockVersion,
                contentLength = contentLength,
                headingLevel = -2,
                isDark = colors.isDark,
                color = textColor,
                colors = colors,
                skipCache = isStreaming,
            ) {
                buildAnnotatedString {
                    appendStyledSpans(
                        spans = spans,
                        baseColor = textColor,
                        colors = colors,
                        formulaFallbackLabel = formulaFallbackLabel,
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
                    formulaFallbackLabel = formulaFallbackLabel,
                    onOpenLink = stableLinkCallback,
                    onOpenMath = stableMathCallback,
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
    formulaFallbackLabel: String,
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
            val label = mathUnicodeText ?: tex.ifBlank { formulaFallbackLabel }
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
    isDark: Boolean,
    defaultFg: Color,
): AnnotatedString = buildAnnotatedString {
    if (block.lines.isEmpty()) {
        withStyle(SpanStyle(color = defaultFg)) {
            append(block.rawCode)
        }
        return@buildAnnotatedString
    }

    block.lines.forEachIndexed { idx, line ->
        if (idx > 0) append('\n')
        line.tokens.forEach { tok ->
            pushStyle(
                SpanStyle(
                    color = resolveHighlightTokenColor(tok, defaultFg, isDark),
                    fontWeight = if (tok.bold) FontWeight.SemiBold else FontWeight.Normal,
                    fontStyle = if (tok.italic) FontStyle.Italic else FontStyle.Normal,
                )
            )
            append(tok.text)
            pop()
        }
    }
}

private fun buildLineNumberGutterText(lineCount: Int): String {
    if (lineCount <= 0) return ""
    val digits = lineCount.toString().length.coerceAtLeast(2)
    val sb = StringBuilder(lineCount * (digits + 1))
    for (lineNo in 1..lineCount) {
        if (lineNo > 1) sb.append('\n')
        val label = lineNo.toString()
        for (pad in label.length until digits) {
            sb.append(' ')
        }
        sb.append(label)
    }
    return sb.toString()
}

/**
 * Borderless, headerless code well with pinned non-selectable tabular line-number gutter and
 * Parity-2 drawer-safe horizontal scrolling. Shared by [CodeBlockSurface] and [DiagramBlockSurface]
 * (in Code / fallback mode) to avoid double-nested bordered cards.
 */
@Composable
internal fun CodeBlockBody(
    block: FfiRichBlock.CodeBlock,
    showLineNumbers: Boolean,
    modifier: Modifier = Modifier,
    enableSelection: Boolean = true,
    isStreaming: Boolean = false,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val scrollState = rememberScrollState()
    val defaultCodeFg = colors.fgPrimary
    val lineCount = remember(block.lines.size, block.rawCode) { countCodeLines(block) }
    val tokenDigest = remember(block.lines) { computeTokenDigest(block.lines) }
    val contentIdentity = if (block.contentHash.isNotEmpty()) block.contentHash else block.rawCode
    val highlighted = remember(
        contentIdentity,
        block.rawCode.length,
        block.language,
        block.lines.size,
        tokenDigest,
        colors.isDark,
        defaultCodeFg,
        isStreaming,
    ) {
        OrbitStyledTextCache.getOrBuildCode(
            block = block,
            isDark = colors.isDark,
            defaultFg = defaultCodeFg,
            tokenDigest = tokenDigest,
            skipCache = isStreaming,
        )
    }
    val gutterText = remember(showLineNumbers, lineCount) {
        if (!showLineNumbers) "" else buildLineNumberGutterText(lineCount)
    }
    val codeStyle = remember(typography.code) {
        typography.code.copy(
            lineHeight = 19.sp,
            fontFamily = FontFamily.Monospace,
            fontFeatureSettings = "tnum",
        )
    }
    val hairlineColor = colors.hairline

    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(vertical = OrbitSpacing.md),
        verticalAlignment = Alignment.Top,
    ) {
        if (showLineNumbers && gutterText.isNotEmpty()) {
            DisableSelection {
                Text(
                    text = gutterText,
                    style = codeStyle,
                    color = colors.fgTertiary,
                    softWrap = false,
                    modifier = Modifier
                        .clearAndSetSemantics {}
                        .drawBehind {
                            val strokePx = OrbitSpacing.hairline.toPx()
                            val x = if (layoutDirection == LayoutDirection.Rtl) {
                                strokePx * 0.5f
                            } else {
                                size.width - strokePx * 0.5f
                            }
                            drawLine(
                                color = hairlineColor,
                                start = Offset(x, 0f),
                                end = Offset(x, size.height),
                                strokeWidth = strokePx,
                            )
                        }
                        .padding(start = OrbitSpacing.md, end = OrbitSpacing.sm),
                )
            }
        }
        val startPad = if (showLineNumbers && gutterText.isNotEmpty()) OrbitSpacing.sm else OrbitSpacing.md
        if (enableSelection) {
            SelectionContainer(modifier = Modifier.weight(1f)) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .orbitHorizontalScrollDrawerArbitration(scrollState)
                        .horizontalScroll(scrollState)
                        .padding(start = startPad, end = OrbitSpacing.md),
                ) {
                    Text(
                        text = highlighted,
                        style = codeStyle,
                        softWrap = false,
                    )
                }
            }
        } else {
            Box(
                modifier = Modifier
                    .weight(1f)
                    .orbitHorizontalScrollDrawerArbitration(scrollState)
                    .horizontalScroll(scrollState)
                    .padding(start = startPad, end = OrbitSpacing.md),
            ) {
                Text(
                    text = highlighted,
                    style = codeStyle,
                    softWrap = false,
                )
            }
        }
    }
}

@Composable
internal fun CodeBlockSurface(
    block: FfiRichBlock.CodeBlock,
    modifier: Modifier = Modifier,
    enableSelection: Boolean = true,
    isStreaming: Boolean = false,
    embedded: Boolean = false,
    showLineNumbersOverride: Boolean? = null,
    stateKey: Any = Unit,
) {
    if (embedded) {
        CodeBlockBody(
            block = block,
            showLineNumbers = showLineNumbersOverride ?: false,
            modifier = modifier,
            enableSelection = enableSelection,
            isStreaming = isStreaming,
        )
        return
    }

    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    var copied by remember(stateKey) { mutableStateOf(false) }
    var showLineNumbers by remember(stateKey) { mutableStateOf(false) }
    val effectiveLineNumbers = showLineNumbersOverride ?: showLineNumbers

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val shape = RoundedCornerShape(OrbitRadius.lg)
    val lineCount = remember(block.lines.size, block.rawCode) { countCodeLines(block) }
    val languageLabel = block.language.trim().ifEmpty {
        stringResource(R.string.stage_w1_diagram_tab_code)
    }
    val toggleLinesDesc = stringResource(R.string.stage_w1_code_toggle_line_numbers)
    val copyDesc = stringResource(if (copied) R.string.nav_copied else R.string.nav_copy)

    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.code, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape),
    ) {
        DisableSelection {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .padding(end = OrbitSpacing.xs),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    Text(
                        text = languageLabel,
                        style = typography.metaMedium,
                        color = colors.fgSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    if (lineCount > 1) {
                        Text(
                            text = "· ${stringResource(R.string.stage_w1_code_lines_count, lineCount)}",
                            style = typography.meta.copy(fontFeatureSettings = "tnum"),
                            color = colors.fgTertiary,
                            maxLines = 1,
                            softWrap = false,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (lineCount > 1 && showLineNumbersOverride == null) {
                        OrbitBlockHeaderIconButton(
                            contentDescription = toggleLinesDesc,
                            active = showLineNumbers,
                            isToggle = true,
                            onClick = {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                showLineNumbers = !showLineNumbers
                            },
                        ) {
                            Text(
                                text = "#",
                                style = typography.codeMedium.copy(fontFeatureSettings = "tnum"),
                                color = if (showLineNumbers) colors.fgPrimary else colors.fgSecondary,
                                softWrap = false,
                                maxLines = 1,
                                modifier = Modifier.clearAndSetSemantics {},
                            )
                        }
                    }
                    OrbitBlockHeaderIconButton(
                        contentDescription = copyDesc,
                        onClick = {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                            cm?.setPrimaryClip(ClipData.newPlainText("Code block", block.rawCode))
                            copied = true
                        },
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = null,
                            tint = if (copied) colors.directAdded else colors.fgSecondary,
                            size = 14.dp,
                        )
                    }
                }
            }
        }
        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
        CodeBlockBody(
            block = block,
            showLineNumbers = effectiveLineNumbers,
            enableSelection = enableSelection,
            isStreaming = isStreaming,
        )
    }
}

private fun isWideDisplayCodePoint(cp: Int): Boolean =
    cp in 0x1100..0x115F ||
        cp in 0x2600..0x27BF ||
        cp in 0x2E80..0x33FF ||
        cp in 0x3400..0x4DBF ||
        cp in 0x4E00..0x9FFF ||
        cp in 0xAC00..0xD7AF ||
        cp in 0xF900..0xFAFF ||
        cp in 0xFE30..0xFE4F ||
        cp in 0xFF01..0xFF60 ||
        cp in 0xFFE0..0xFFE6 ||
        cp in 0x1F300..0x1FAFF ||
        cp in 0x20000..0x2FA1F

private fun measureCellDisplayUnits(spans: List<FfiInlineSpan>): Float {
    var maxLine = 0f
    var currentLine = 0f
    for (sIdx in spans.indices) {
        val sp = spans[sIdx]
        val text = sp.mathUnicode?.takeIf { it.isNotBlank() } ?: sp.text
        val weight = when {
            sp.inlineCode -> 1.08f
            sp.bold -> 1.05f
            else -> 1f
        }
        var i = 0
        while (i < text.length) {
            val cp = Character.codePointAt(text, i)
            i += Character.charCount(cp)
            if (cp == '\n'.code) {
                if (currentLine > maxLine) maxLine = currentLine
                currentLine = 0f
            } else {
                currentLine += if (isWideDisplayCodePoint(cp)) 1.8f else weight
            }
        }
    }
    return if (currentLine > maxLine) currentLine else maxLine
}

private fun estimateTableColumnWidthsDp(
    block: FfiRichBlock.Table,
    colCount: Int,
    fontScale: Float,
    availableWidthDp: Float,
): List<Dp> {
    if (colCount <= 1) return listOf(availableWidthDp.dp)
    val safeScale = fontScale.coerceAtLeast(1f)
    val minCol = (84f * safeScale).coerceAtMost(availableWidthDp * 0.65f)
    val maxCol = (256f * safeScale).coerceAtMost(availableWidthDp * 0.85f).coerceAtLeast(minCol)
    val rawWidths = FloatArray(colCount) { colIdx ->
        var maxUnits = block.headers.getOrNull(colIdx)?.spans?.let(::measureCellDisplayUnits) ?: 0f
        for (rIdx in block.rows.indices) {
            val units = block.rows[rIdx].cells.getOrNull(colIdx)?.spans?.let(::measureCellDisplayUnits) ?: 0f
            if (units > maxUnits) maxUnits = units
        }
        (maxUnits.coerceAtLeast(5f) * 8f * safeScale + 28f).coerceIn(minCol, maxCol)
    }
    var sum = 0f
    for (w in rawWidths) sum += w
    if (sum in 1f..availableWidthDp) {
        val extra = availableWidthDp - sum
        var allocated = 0f
        return List(colCount) { idx ->
            val width = if (idx == colCount - 1) {
                (availableWidthDp - allocated).coerceAtLeast(rawWidths[idx])
            } else {
                val expanded = rawWidths[idx] + extra * (rawWidths[idx] / sum)
                allocated += expanded
                expanded
            }
            width.dp
        }
    }
    return List(colCount) { idx -> rawWidths[idx].dp }
}

@Composable
private fun MarkdownTableCellBox(
    cell: FfiTableCell?,
    alignment: FfiTableAlignment,
    widthDp: Dp,
    isHeader: Boolean,
    rowKeyPrefix: String,
    rowIdx: Int,
    colIndex: Int,
    textColor: Color,
    formulaFallbackLabel: String,
    onOpenLink: (String) -> Unit,
    onOpenMath: ((String, String) -> Unit)?,
    isStreaming: Boolean,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val boxAlign = when (alignment) {
        FfiTableAlignment.CENTER -> Alignment.Center
        FfiTableAlignment.RIGHT -> Alignment.CenterEnd
        else -> Alignment.CenterStart
    }
    val textAlign = when (alignment) {
        FfiTableAlignment.CENTER -> TextAlign.Center
        FfiTableAlignment.RIGHT -> TextAlign.End
        else -> TextAlign.Start
    }
    val spans = cell?.spans.orEmpty()
    val blockVersion = remember(spans) { spans.hashCode() }
    val baseStyle = if (isHeader) typography.subheadSemiBold else typography.subhead
    val cellStyle = remember(baseStyle, textAlign) {
        baseStyle.copy(
            textAlign = textAlign,
            fontFeatureSettings = "tnum",
        )
    }
    Box(
        modifier = Modifier
            .width(widthDp)
            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
        contentAlignment = boxAlign,
    ) {
        RichSpanText(
            spans = spans,
            rowKey = "$rowKeyPrefix:${if (isHeader) "h" else "r$rowIdx"}:c$colIndex",
            blockVersion = blockVersion,
            textColor = if (isHeader) colors.fgPrimary else textColor,
            style = cellStyle,
            formulaFallbackLabel = formulaFallbackLabel,
            onOpenLink = onOpenLink,
            onOpenMath = onOpenMath,
            isStreaming = isStreaming,
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

@Composable
private fun MarkdownTableSurface(
    block: FfiRichBlock.Table,
    rowKeyPrefix: String,
    textColor: Color,
    onOpenLink: (String) -> Unit,
    onOpenMath: ((String, String) -> Unit)?,
    formulaFallbackLabel: String,
    isStreaming: Boolean = false,
) {
    val colors = OrbitTheme.colors
    val density = LocalDensity.current
    val fontScale = density.fontScale.coerceAtLeast(1f)
    val scrollState = rememberScrollState()
    val colCount = remember(block) {
        maxOf(
            block.headers.size,
            block.rows.maxOfOrNull { it.cells.size } ?: 0,
            1,
        )
    }
    val shape = RoundedCornerShape(OrbitRadius.lg)
    val edgeFadeColor = colors.code
    val hairlineColor = colors.hairline

    BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
        val availableWidthDp = maxWidth.value.takeIf { it.isFinite() && it > 0f } ?: 320f
        val colWidths = remember(block, colCount, fontScale, availableWidthDp) {
            estimateTableColumnWidthsDp(
                block = block,
                colCount = colCount,
                fontScale = fontScale,
                availableWidthDp = availableWidthDp,
            )
        }
        val totalWidthDp = remember(colWidths) {
            var acc = 0f
            for (i in colWidths.indices) acc += colWidths[i].value
            acc.dp
        }
        val dividerOffsetsDp = remember(colWidths) {
            if (colWidths.size <= 1) {
                emptyList()
            } else {
                var running = 0f
                List(colWidths.size - 1) { idx ->
                    running += colWidths[idx].value
                    running.dp
                }
            }
        }

        Box(
            modifier = Modifier
                .fillMaxWidth()
                .clip(shape)
                .background(colors.code, shape)
                .border(OrbitSpacing.hairline, hairlineColor, shape)
                .drawWithCache {
                    val fadeWidthPx = 20.dp.toPx().coerceAtMost(size.width * 0.25f)
                    val leftBrush = Brush.horizontalGradient(
                        colors = listOf(edgeFadeColor.copy(alpha = 0.94f), Color.Transparent),
                        startX = 0f,
                        endX = fadeWidthPx,
                    )
                    val rightBrush = Brush.horizontalGradient(
                        colors = listOf(Color.Transparent, edgeFadeColor.copy(alpha = 0.94f)),
                        startX = size.width - fadeWidthPx,
                        endX = size.width,
                    )
                    onDrawWithContent {
                        drawContent()
                        if (fadeWidthPx > 0f) {
                            if (scrollState.canScrollBackward) {
                                drawRect(
                                    brush = leftBrush,
                                    topLeft = Offset.Zero,
                                    size = Size(fadeWidthPx, size.height),
                                )
                            }
                            if (scrollState.canScrollForward) {
                                drawRect(
                                    brush = rightBrush,
                                    topLeft = Offset(size.width - fadeWidthPx, 0f),
                                    size = Size(fadeWidthPx, size.height),
                                )
                            }
                        }
                    }
                },
        ) {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .orbitHorizontalScrollDrawerArbitration(scrollState)
                    .horizontalScroll(scrollState),
            ) {
                Column(
                    modifier = Modifier
                        .width(totalWidthDp)
                        .drawBehind {
                            if (dividerOffsetsDp.isNotEmpty()) {
                                val strokePx = OrbitSpacing.hairline.toPx()
                                val isRtl = layoutDirection == LayoutDirection.Rtl
                                for (i in dividerOffsetsDp.indices) {
                                    val offsetPx = dividerOffsetsDp[i].toPx()
                                    val x = if (isRtl) size.width - offsetPx else offsetPx
                                    drawLine(
                                        color = hairlineColor,
                                        start = Offset(x, 0f),
                                        end = Offset(x, size.height),
                                        strokeWidth = strokePx,
                                    )
                                }
                            }
                        },
                ) {
                    if (block.headers.isNotEmpty()) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .background(colors.subtleFill),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            for (colIdx in 0 until colCount) {
                                MarkdownTableCellBox(
                                    cell = block.headers.getOrNull(colIdx),
                                    alignment = block.alignments.getOrNull(colIdx) ?: FfiTableAlignment.NONE,
                                    widthDp = colWidths[colIdx],
                                    isHeader = true,
                                    rowKeyPrefix = rowKeyPrefix,
                                    rowIdx = -1,
                                    colIndex = colIdx,
                                    textColor = textColor,
                                    formulaFallbackLabel = formulaFallbackLabel,
                                    onOpenLink = onOpenLink,
                                    onOpenMath = onOpenMath,
                                    isStreaming = isStreaming,
                                )
                            }
                        }
                    }
                    block.rows.forEachIndexed { rowIdx, row ->
                        if (rowIdx > 0 || block.headers.isNotEmpty()) {
                            HorizontalDivider(
                                thickness = OrbitSpacing.hairline,
                                color = hairlineColor,
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.Top,
                        ) {
                            for (colIdx in 0 until colCount) {
                                MarkdownTableCellBox(
                                    cell = row.cells.getOrNull(colIdx),
                                    alignment = block.alignments.getOrNull(colIdx) ?: FfiTableAlignment.NONE,
                                    widthDp = colWidths[colIdx],
                                    isHeader = false,
                                    rowKeyPrefix = rowKeyPrefix,
                                    rowIdx = rowIdx,
                                    colIndex = colIdx,
                                    textColor = textColor,
                                    formulaFallbackLabel = formulaFallbackLabel,
                                    onOpenLink = onOpenLink,
                                    onOpenMath = onOpenMath,
                                    isStreaming = isStreaming,
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}
