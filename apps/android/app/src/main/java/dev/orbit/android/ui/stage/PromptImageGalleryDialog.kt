package dev.orbit.android.ui.stage

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.util.Base64
import android.util.LruCache
import android.widget.MediaController
import android.widget.VideoView
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.readWorkspaceFileChunk
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitPalette
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.abs
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.withContext
import uniffi.orbit_ffi_uniffi.FfiPromptBadge

enum class PromptImageStatus {
    LOADING,
    READY,
    ERROR,
}

@Immutable
data class OrbitPromptImageEntry(
    val status: PromptImageStatus,
    val bitmap: ImageBitmap? = null,
    val resolvedPath: String = "",
    val byteCount: Int = 0,
)

@Immutable
data class PromptGalleryItem(
    val label: String,
    val path: String,
)

@Immutable
data class PromptGalleryRequest(
    val hostId: String,
    val cwd: String,
    val items: List<PromptGalleryItem>,
    val initialIndex: Int,
)

/**
 * Semantic dark-lightbox tokens mapped onto [OrbitPalette] (OKLCH 258° cool-slate neutral axis)
 * so the fullscreen photographic scrim stays high-contrast in both Light and Dark themes without
 * hardcoded `Color.Black` / `Color.White` literals.
 */
private object LightboxChromeTokens {
    val Scrim: Color = OrbitPalette.DarkScrim.copy(alpha = 0.94f)
    val OnScrim: Color = OrbitPalette.DarkInkPrimary
    val OnScrimCaption: Color = OrbitPalette.DarkInkPrimary.copy(alpha = 0.92f)
    val OnScrimMuted: Color = OrbitPalette.DarkInkSecondary
    val ControlContainer: Color = OrbitPalette.DarkSurfaceOverlay.copy(alpha = 0.80f)
    val CounterContainer: Color = OrbitPalette.DarkSurfaceOverlay.copy(alpha = 0.72f)
    val TopFeatherVeil: Brush = Brush.verticalGradient(
        0.00f to OrbitPalette.DarkScrim.copy(alpha = 0.82f),
        0.55f to OrbitPalette.DarkScrim.copy(alpha = 0.50f),
        0.82f to OrbitPalette.DarkScrim.copy(alpha = 0.18f),
        1.00f to Color.Transparent,
    )
}

/**
 * Bounded LRU decoded bitmap cache for prompt image thumbnails & fullscreen gallery (`H-16`).
 * Uses two decode tiers (`256px` thumbnails vs `2048px` fullscreen gallery), keys relative paths
 * by normalized `cwd`, decodes on `Dispatchers.IO` via [ImageDecoder] (preserving EXIF rotation),
 * and deduplicates concurrent loads so scrolling across image-heavy conversations never thrashes.
 */
object OrbitPromptImageCache {
    private const val MAX_CACHE_KIB = 32 * 1024 // 32 MiB byte-budgeted bitmap cache (`P1-7`)
    private const val THUMB_DECODE_DIMENSION_PX = 256
    private const val PREVIEW_DECODE_DIMENSION_PX = 1280
    private const val MAX_DECODE_DIMENSION_PX = 2048
    private val LOOPBACK_MEDIA_URL_REGEX = Regex("^http://127\\.0\\.0\\.1:\\d+/m/", RegexOption.IGNORE_CASE)

    internal fun appendLoopbackMediaVariantQuery(url: String, query: String): String {
        if (!LOOPBACK_MEDIA_URL_REGEX.containsMatchIn(url)) return url
        val separator = if (url.contains('?')) '&' else '?'
        return "$url$separator$query"
    }

    private val cacheScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val lock = Any()
    private val cache = object : LruCache<String, OrbitPromptImageEntry>(MAX_CACHE_KIB) {
        override fun sizeOf(key: String, value: OrbitPromptImageEntry): Int {
            val bytes = if (value.byteCount > 0) {
                value.byteCount
            } else {
                value.bitmap?.let { it.width * it.height * 4 } ?: 0
            }
            return (bytes / 1024).coerceAtLeast(1)
        }
    }
    private val inFlight = ConcurrentHashMap<String, Deferred<OrbitPromptImageEntry>>()

    internal fun isRelativePath(path: String): Boolean {
        val clean = path.trim()
        return clean.isNotEmpty() && !clean.startsWith("/") && !clean.startsWith("~")
    }

    internal fun normalizeCwdForKey(path: String, cwd: String): String {
        if (!isRelativePath(path)) return ""
        val trimmed = cwd.trim().ifEmpty { "~" }
        return trimmed.trimEnd('/').ifEmpty { "/" }
    }

    private fun buildKey(
        hostId: String,
        path: String,
        cwd: String = "",
        thumbnail: Boolean = false,
        preview: Boolean = false,
    ): String {
        val cleanHost = hostId.trim()
        val cleanPath = path.trim()
        val tier = when {
            thumbnail -> "thumb"
            preview -> "preview"
            else -> "full"
        }
        val normalizedCwd = normalizeCwdForKey(cleanPath, cwd)
        return if (normalizedCwd.isNotEmpty()) {
            "$cleanHost::$normalizedCwd::$cleanPath::$tier"
        } else {
            "$cleanHost::$cleanPath::$tier"
        }
    }

    fun getCached(
        hostId: String,
        path: String,
        cwd: String = "",
        thumbnail: Boolean = false,
        preview: Boolean = false,
    ): OrbitPromptImageEntry? {
        if (hostId.isBlank() || path.isBlank()) return null
        val primaryKey = buildKey(hostId, path, cwd, thumbnail = thumbnail, preview = preview)
        val fallbackFullKey = if (thumbnail || preview) buildKey(hostId, path, cwd, thumbnail = false, preview = false) else null
        return synchronized(lock) {
            cache.get(primaryKey) ?: fallbackFullKey?.let { cache.get(it) }
        }
    }

    fun seedFromBytes(
        hostId: String,
        path: String,
        bytes: ByteArray,
        cwd: String = "",
    ) {
        if (hostId.isBlank() || path.isBlank() || bytes.isEmpty()) return
        val fullDecoded = decodeSampledBitmap(bytes, MAX_DECODE_DIMENSION_PX)
        val thumbDecoded = decodeSampledBitmap(bytes, THUMB_DECODE_DIMENSION_PX)
        val resolved = path.trim()
        synchronized(lock) {
            if (thumbDecoded != null) {
                cache.put(
                    buildKey(hostId, path, cwd, thumbnail = true),
                    OrbitPromptImageEntry(
                        status = PromptImageStatus.READY,
                        bitmap = thumbDecoded.first,
                        resolvedPath = resolved,
                        byteCount = thumbDecoded.second,
                    ),
                )
            }
            if (fullDecoded != null) {
                cache.put(
                    buildKey(hostId, path, cwd, thumbnail = false),
                    OrbitPromptImageEntry(
                        status = PromptImageStatus.READY,
                        bitmap = fullDecoded.first,
                        resolvedPath = resolved,
                        byteCount = fullDecoded.second,
                    ),
                )
            }
        }
    }

    fun invalidate(
        hostId: String,
        path: String,
        cwd: String = "",
    ) {
        if (hostId.isBlank() || path.isBlank()) return
        synchronized(lock) {
            cache.remove(buildKey(hostId, path, cwd, thumbnail = true))
            cache.remove(buildKey(hostId, path, cwd, preview = true))
            cache.remove(buildKey(hostId, path, cwd, thumbnail = false, preview = false))
        }
    }

    suspend fun load(
        store: OrbitAndroidStore,
        hostId: String,
        cwd: String,
        path: String,
        thumbnail: Boolean = false,
        preview: Boolean = false,
        forceRefresh: Boolean = false,
    ): OrbitPromptImageEntry {
        val cleanHost = hostId.trim()
        val cleanPath = path.trim()
        val cleanCwd = cwd.trim().ifEmpty { "~" }
        if (cleanHost.isEmpty() || cleanPath.isEmpty()) {
            return OrbitPromptImageEntry(status = PromptImageStatus.ERROR, resolvedPath = cleanPath)
        }

        if (forceRefresh) {
            invalidate(cleanHost, cleanPath, cleanCwd)
        } else {
            getCached(cleanHost, cleanPath, cleanCwd, thumbnail = thumbnail, preview = preview)?.let { return it }
        }

        val maxDim = when {
            thumbnail -> THUMB_DECODE_DIMENSION_PX
            preview -> PREVIEW_DECODE_DIMENSION_PX
            else -> MAX_DECODE_DIMENSION_PX
        }
        val key = buildKey(cleanHost, cleanPath, cleanCwd, thumbnail = thumbnail, preview = preview)
        val existing = inFlight[key]
        val deferred = if (existing != null) {
            existing
        } else {
            // Launch shared fetch on cache-owned SupervisorJob+IO scope so cancelling one thumbnail
            // observer never cancels the Deferred awaited by the fullscreen gallery (`P1-7`).
            val created = cacheScope.async(start = CoroutineStart.LAZY) {
                try {
                    // Ultra-fast zero-Base64 loopback HTTP Range URL (backed by Rust disk cache -> zero double-fetch).
                    val directUrl = if (
                        cleanPath.startsWith("http://", ignoreCase = true) ||
                        cleanPath.startsWith("https://", ignoreCase = true)
                    ) {
                        cleanPath
                    } else {
                        store.resolveMediaUrl(cleanHost, cleanCwd, cleanPath)?.url
                    }
                    if (!directUrl.isNullOrBlank()) {
                        val requestUrl = when {
                            thumbnail -> appendLoopbackMediaVariantQuery(directUrl, "preview=1&w=320&q=78")
                            preview -> appendLoopbackMediaVariantQuery(directUrl, "preview=1&w=1280&q=82")
                            else -> directUrl
                        }
                        val directBytes = runCatching {
                            val conn = (URL(requestUrl).openConnection() as HttpURLConnection).apply {
                                connectTimeout = 10_000
                                readTimeout = 25_000
                                requestMethod = "GET"
                            }
                            try {
                                if (conn.responseCode in 200..299) {
                                    conn.inputStream.use { it.readBytes() }
                                } else {
                                    null
                                }
                            } finally {
                                conn.disconnect()
                            }
                        }.getOrNull()
                        if (directBytes != null && directBytes.isNotEmpty()) {
                            val decoded = runCatching { decodeSampledBitmap(directBytes, maxDim) }.getOrNull()
                            if (decoded != null) {
                                val fastEntry = OrbitPromptImageEntry(
                                    status = PromptImageStatus.READY,
                                    bitmap = decoded.first,
                                    resolvedPath = cleanPath,
                                    byteCount = decoded.second,
                                )
                                synchronized(lock) { cache.put(key, fastEntry) }
                                return@async fastEntry
                            }
                        }
                    }

                    val outcome = store.readWorkspaceFileChunk(
                        hostId = cleanHost,
                        cwd = cleanCwd,
                        path = cleanPath,
                    )
                    val entry = when (outcome) {
                        is OrbitScopedOutcome.Success -> {
                            val file = outcome.value
                            val decoded = if (
                                file.contentKind.equals("image", ignoreCase = true) &&
                                !file.truncated &&
                                file.content.isNotBlank()
                            ) {
                                runCatching {
                                    val bytes = Base64.decode(file.content, Base64.DEFAULT)
                                    decodeSampledBitmap(bytes, maxDim)
                                }.getOrNull()
                            } else {
                                null
                            }
                            if (decoded != null) {
                                OrbitPromptImageEntry(
                                    status = PromptImageStatus.READY,
                                    bitmap = decoded.first,
                                    resolvedPath = file.resolvedPath.ifBlank { cleanPath },
                                    byteCount = decoded.second,
                                )
                            } else {
                                OrbitPromptImageEntry(
                                    status = PromptImageStatus.ERROR,
                                    resolvedPath = cleanPath,
                                )
                            }
                        }
                        is OrbitScopedOutcome.Stale,
                        is OrbitScopedOutcome.Failure -> OrbitPromptImageEntry(
                            status = PromptImageStatus.ERROR,
                            resolvedPath = cleanPath,
                        )
                    }
                    // Only cache successful READY bitmaps; never permanently cache transient errors (`P1-7`).
                    if (entry.status == PromptImageStatus.READY && entry.bitmap != null) {
                        synchronized(lock) { cache.put(key, entry) }
                    }
                    entry
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Throwable) {
                    OrbitPromptImageEntry(status = PromptImageStatus.ERROR, resolvedPath = cleanPath)
                }
            }
            val raced = inFlight.putIfAbsent(key, created)
            if (raced != null) {
                created.cancel()
                raced
            } else {
                created.invokeOnCompletion {
                    inFlight.remove(key, created)
                }
                created.start()
                created
            }
        }
        return deferred.await()
    }

    private fun decodeSampledBitmap(
        bytes: ByteArray,
        maxDimensionPx: Int,
    ): Pair<ImageBitmap, Int>? = runCatching {
        // ByteBuffer overload is API 28+ (minSdk = 29) and automatically applies EXIF orientation.
        val source = ImageDecoder.createSource(ByteBuffer.wrap(bytes))
        val raw = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            val srcW = info.size.width
            val srcH = info.size.height
            if (srcW > 0 && srcH > 0) {
                val maxSide = maxOf(srcW, srcH)
                if (maxSide > maxDimensionPx) {
                    val ratio = maxDimensionPx.toFloat() / maxSide.toFloat()
                    val targetW = (srcW * ratio).toInt().coerceAtLeast(1)
                    val targetH = (srcH * ratio).toInt().coerceAtLeast(1)
                    decoder.setTargetSize(targetW, targetH)
                }
            }
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            decoder.isMutableRequired = false
        }
        raw.asImageBitmap() to raw.allocationByteCount
    }.getOrNull()
}

private val PROMPT_THUMB_SIZE = 56.dp

/**
 * Crisp 56x56dp rounded thumbnail above user prompt bubbles backed by `OrbitPromptImageCache`
 * using the dedicated `256px` thumbnail decode tier.
 */
@Composable
internal fun OrbitPromptImageThumb(
    badge: FfiPromptBadge,
    hostId: String,
    cwd: String,
    store: OrbitAndroidStore?,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val haptics = rememberOrbitHaptics()
    val effectivePath = badge.path?.trim().orEmpty()
    val cwdKey = OrbitPromptImageCache.normalizeCwdForKey(effectivePath, cwd)
    val previewA11y = stringResource(R.string.stage_w1_preview_image, badge.label)
    val loadingA11y = stringResource(R.string.stage_w1_gallery_loading)
    val canRetry = store != null && hostId.isNotBlank() && effectivePath.isNotBlank()
    var retryNonce by remember(hostId, cwdKey, effectivePath) { mutableIntStateOf(0) }

    var entry by remember(hostId, cwdKey, effectivePath) {
        mutableStateOf(
            if (hostId.isNotBlank() && effectivePath.isNotBlank()) {
                OrbitPromptImageCache.getCached(hostId, effectivePath, cwd, thumbnail = true)
                    ?: OrbitPromptImageEntry(status = PromptImageStatus.LOADING, resolvedPath = effectivePath)
            } else {
                OrbitPromptImageEntry(status = PromptImageStatus.ERROR, resolvedPath = effectivePath)
            }
        )
    }

    LaunchedEffect(hostId, cwdKey, effectivePath, store, retryNonce) {
        if (store == null || hostId.isBlank() || effectivePath.isBlank()) {
            entry = OrbitPromptImageEntry(status = PromptImageStatus.ERROR, resolvedPath = effectivePath)
            return@LaunchedEffect
        }
        val force = retryNonce > 0
        if (!force) {
            val cached = OrbitPromptImageCache.getCached(hostId, effectivePath, cwd, thumbnail = true)
            if (cached != null) {
                entry = cached
                return@LaunchedEffect
            }
        }
        entry = OrbitPromptImageEntry(status = PromptImageStatus.LOADING, resolvedPath = effectivePath)
        entry = OrbitPromptImageCache.load(
            store = store,
            hostId = hostId,
            cwd = cwd,
            path = effectivePath,
            thumbnail = true,
            forceRefresh = force,
        )
    }

    val shape = RoundedCornerShape(12.dp)
    when (entry.status) {
        PromptImageStatus.LOADING -> {
            Box(
                modifier = modifier
                    .size(PROMPT_THUMB_SIZE)
                    .clip(shape)
                    .background(colors.code, shape)
                    .border(OrbitSpacing.hairline, colors.hairline, shape)
                    .semantics(mergeDescendants = true) {
                        contentDescription = "$loadingA11y ${badge.label}"
                    },
                contentAlignment = Alignment.Center,
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.Image,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 18.dp,
                )
            }
        }
        PromptImageStatus.READY -> {
            val bmp = entry.bitmap
            if (bmp != null) {
                Box(
                    modifier = modifier
                        .size(PROMPT_THUMB_SIZE)
                        .clip(shape)
                        .background(colors.code, shape)
                        .border(OrbitSpacing.hairline, colors.hairline, shape)
                        .semantics(mergeDescendants = true) {
                            contentDescription = previewA11y
                        }
                        .clickable(role = Role.Button) {
                            haptics.perform(OrbitHapticTier.ACTION)
                            onClick()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    Image(
                        bitmap = bmp,
                        contentDescription = null,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier.fillMaxSize(),
                    )
                }
            } else {
                PromptImageFallbackPill(
                    label = badge.label,
                    onRetry = if (canRetry) {
                        {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            retryNonce += 1
                        }
                    } else {
                        null
                    },
                    modifier = modifier,
                )
            }
        }
        PromptImageStatus.ERROR -> {
            PromptImageFallbackPill(
                label = badge.label,
                onRetry = if (canRetry) {
                    {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        retryNonce += 1
                    }
                } else {
                    null
                },
                modifier = modifier,
            )
        }
    }
}

@Composable
private fun PromptImageFallbackPill(
    label: String,
    onRetry: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val retryLabel = stringResource(R.string.stage_w1_diagram_retry)
    val failedLabel = stringResource(R.string.stage_w1_gallery_failed)
    val pillShape = RoundedCornerShape(10.dp)
    Row(
        modifier = modifier
            .then(if (onRetry != null) Modifier.minimumInteractiveComponentSize() else Modifier)
            .clip(pillShape)
            .background(colors.code, pillShape)
            .border(OrbitSpacing.hairline, colors.hairline, pillShape)
            .semantics(mergeDescendants = true) {
                contentDescription = "$failedLabel: $label"
            }
            .then(
                if (onRetry != null) {
                    Modifier
                        .clickable(
                            role = Role.Button,
                            onClickLabel = retryLabel,
                            onClick = onRetry,
                        )
                        .heightIn(min = 36.dp)
                        .padding(horizontal = OrbitSpacing.sm, vertical = 6.dp)
                } else {
                    Modifier.padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.xs)
                }
            ),
        horizontalArrangement = Arrangement.spacedBy(5.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        OrbitLucideIcon(
            iconRes = OrbitLucideIcons.FileImage,
            contentDescription = null,
            tint = colors.fgSecondary,
            size = 12.dp,
        )
        Text(
            text = label,
            style = typography.metaMedium,
            color = colors.fgSecondary,
            maxLines = 1,
            overflow = TextOverflow.MiddleEllipsis,
            modifier = Modifier.widthIn(max = 160.dp),
        )
        if (onRetry != null) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.RefreshCw,
                contentDescription = null,
                tint = colors.fgMuted,
                size = 11.dp,
            )
        }
    }
}

/**
 * Computes maximum horizontal & vertical pan offsets from actual [ContentScale.Fit] bitmap bounds
 * so zoomed panning never drifts into empty letterbox void and edge swipes hand off cleanly.
 */
private fun computeFitZoomPanBounds(
    viewportWidth: Float,
    viewportHeight: Float,
    bitmapWidth: Float,
    bitmapHeight: Float,
    scale: Float,
): Offset {
    if (viewportWidth <= 0f || viewportHeight <= 0f || bitmapWidth <= 0f || bitmapHeight <= 0f || scale <= 1f) {
        return Offset.Zero
    }
    val fitScale = minOf(viewportWidth / bitmapWidth, viewportHeight / bitmapHeight)
    val displayedW = bitmapWidth * fitScale
    val displayedH = bitmapHeight * fitScale
    val maxX = ((displayedW * scale - viewportWidth) * 0.5f).coerceAtLeast(0f)
    val maxY = ((displayedH * scale - viewportHeight) * 0.5f).coerceAtLeast(0f)
    return Offset(maxX, maxY)
}

/**
 * Fullscreen edge-to-edge swipeable image gallery lightbox (`H-16`):
 * - Swipe between multi-image attachments via `HorizontalPager`
 * - `1 / N` tabular counter badge with polite TalkBack live-region announcements when `items.size > 1`
 * - Centroid-anchored pinch-to-zoom (`1x..4x`), `ContentScale.Fit`-bounded pan with edge handoff to
 *   `HorizontalPager`, and touch-slop-safe double-tap zoom toggle (`1x <-> 2.5x`)
 * - Native Material 3 `FilledTonalIconButton` (`40.dp` visual circle / `48.dp` hit target)
 */
@Composable
fun PromptImageGalleryDialog(
    request: PromptGalleryRequest,
    store: OrbitAndroidStore,
    onDismiss: () -> Unit,
) {
    if (request.items.isEmpty()) return
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val safeInitial = request.initialIndex.coerceIn(0, request.items.lastIndex)
    val pagerState = rememberPagerState(initialPage = safeInitial) { request.items.size }
    val activeItem = request.items.getOrNull(pagerState.currentPage) ?: request.items.first()

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        val view = LocalView.current
        if (!view.isInEditMode) {
            SideEffect {
                val window = (view.parent as? DialogWindowProvider)?.window
                if (window != null) {
                    val controller = WindowCompat.getInsetsController(window, view)
                    controller.isAppearanceLightStatusBars = false
                    controller.isAppearanceLightNavigationBars = false
                }
            }
        }

        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(LightboxChromeTokens.Scrim),
        ) {
            HorizontalPager(
                state = pagerState,
                modifier = Modifier.fillMaxSize(),
                key = { idx -> "${request.items[idx].path}#$idx" },
            ) { page ->
                val item = request.items[page]
                GalleryZoomableImagePage(
                    hostId = request.hostId,
                    cwd = request.cwd,
                    item = item,
                    store = store,
                    isCurrentPage = pagerState.currentPage == page,
                )
            }

            // Floating frameless top bar with vertical feathered scrim, status + display-cutout
            // insets, middle-ellipsized filename, polite live-region `1 / N` badge, and M3 close.
            Row(
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .background(LightboxChromeTokens.TopFeatherVeil)
                    .windowInsetsPadding(
                        WindowInsets.statusBars
                            .union(WindowInsets.displayCutout)
                            .only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal)
                    )
                    .padding(start = OrbitSpacing.lg, end = OrbitSpacing.sm, top = OrbitSpacing.sm, bottom = OrbitSpacing.lg),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = activeItem.label,
                    style = typography.subheadMedium,
                    color = LightboxChromeTokens.OnScrimCaption,
                    maxLines = 1,
                    overflow = TextOverflow.MiddleEllipsis,
                    modifier = Modifier
                        .weight(1f)
                        .padding(end = OrbitSpacing.sm),
                )

                if (request.items.size > 1) {
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(LightboxChromeTokens.CounterContainer, CircleShape)
                            .semantics(mergeDescendants = true) {
                                liveRegion = LiveRegionMode.Polite
                            }
                            .padding(horizontal = 10.dp, vertical = 4.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = stringResource(
                                R.string.stage_w1_gallery_counter,
                                pagerState.currentPage + 1,
                                request.items.size,
                            ),
                            style = typography.metaMedium,
                            color = LightboxChromeTokens.OnScrim,
                        )
                    }
                }

                FilledTonalIconButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.ACTION)
                        onDismiss()
                    },
                    modifier = Modifier.padding(start = OrbitSpacing.xs),
                    shape = CircleShape,
                    colors = IconButtonDefaults.filledTonalIconButtonColors(
                        containerColor = LightboxChromeTokens.ControlContainer,
                        contentColor = LightboxChromeTokens.OnScrim,
                    ),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.nav_close),
                        tint = LightboxChromeTokens.OnScrim,
                        size = 18.dp,
                    )
                }
            }
        }
    }
}

@Composable
private fun GalleryZoomableImagePage(
    hostId: String,
    cwd: String,
    item: PromptGalleryItem,
    store: OrbitAndroidStore,
    isCurrentPage: Boolean,
) {
    val haptics = rememberOrbitHaptics()
    val loadingA11y = stringResource(R.string.stage_w1_gallery_loading)
    val cwdKey = OrbitPromptImageCache.normalizeCwdForKey(item.path, cwd)
    var retryNonce by remember(hostId, cwdKey, item.path) { mutableIntStateOf(0) }

    val cachedThumbPreview = remember(hostId, cwdKey, item.path) {
        OrbitPromptImageCache.getCached(hostId, item.path, cwd, thumbnail = true)?.bitmap
    }
    var entry by remember(hostId, cwdKey, item.path) {
        mutableStateOf(
            OrbitPromptImageCache.getCached(hostId, item.path, cwd, thumbnail = false)
                ?: OrbitPromptImageEntry(status = PromptImageStatus.LOADING, resolvedPath = item.path)
        )
    }

    LaunchedEffect(hostId, cwdKey, item.path, retryNonce) {
        val force = retryNonce > 0
        if (!force) {
            val cached = OrbitPromptImageCache.getCached(hostId, item.path, cwd, thumbnail = false)
            if (cached != null) {
                entry = cached
                return@LaunchedEffect
            }
        }
        entry = OrbitPromptImageEntry(status = PromptImageStatus.LOADING, resolvedPath = item.path)
        entry = OrbitPromptImageCache.load(
            store = store,
            hostId = hostId,
            cwd = cwd,
            path = item.path,
            thumbnail = false,
            forceRefresh = force,
        )
    }

    var scale by remember(item.path, cwdKey) { mutableFloatStateOf(1f) }
    var offset by remember(item.path, cwdKey) { mutableStateOf(Offset.Zero) }
    val latestBitmap by rememberUpdatedState(entry.bitmap)

    LaunchedEffect(isCurrentPage) {
        if (!isCurrentPage && scale > 1f) {
            scale = 1f
            offset = Offset.Zero
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .pointerInput(item.path, cwdKey) {
                detectTapGestures(
                    onDoubleTap = { tapOffset ->
                        val bmp = latestBitmap ?: return@detectTapGestures
                        haptics.perform(OrbitHapticTier.SELECTION)
                        if (scale > 1.05f) {
                            scale = 1f
                            offset = Offset.Zero
                        } else {
                            val targetScale = 2.5f
                            val center = Offset(size.width * 0.5f, size.height * 0.5f)
                            val bounds = computeFitZoomPanBounds(
                                viewportWidth = size.width.toFloat(),
                                viewportHeight = size.height.toFloat(),
                                bitmapWidth = bmp.width.toFloat(),
                                bitmapHeight = bmp.height.toFloat(),
                                scale = targetScale,
                            )
                            val rawOffset = (center - tapOffset) * (targetScale - 1f)
                            scale = targetScale
                            offset = Offset(
                                x = rawOffset.x.coerceIn(-bounds.x, bounds.x),
                                y = rawOffset.y.coerceIn(-bounds.y, bounds.y),
                            )
                        }
                    },
                )
            }
            .pointerInput(item.path, cwdKey) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    var panPastSlop = false
                    var cumulativePan = Offset.Zero
                    val touchSlop = viewConfiguration.touchSlop
                    do {
                        val event = awaitPointerEvent()
                        val bmp = latestBitmap
                        if (bmp == null) continue
                        val pressedCount = event.changes.count { it.pressed }
                        val multiTouch = pressedCount > 1
                        if (multiTouch) {
                            panPastSlop = true
                            val zoomChange = event.calculateZoom()
                            val panChange = event.calculatePan()
                            val centroid = event.calculateCentroid(useCurrent = true)
                            val prevScale = scale
                            val nextScale = (prevScale * zoomChange).coerceIn(1f, 4f)
                            if (nextScale <= 1.01f) {
                                scale = 1f
                                offset = Offset.Zero
                            } else {
                                val center = Offset(size.width * 0.5f, size.height * 0.5f)
                                val zoomRatio = if (prevScale > 0f) nextScale / prevScale else 1f
                                val anchored = if (centroid != Offset.Unspecified) {
                                    (centroid - center) * (1f - zoomRatio) + offset * zoomRatio + panChange
                                } else {
                                    offset * zoomRatio + panChange
                                }
                                val bounds = computeFitZoomPanBounds(
                                    viewportWidth = size.width.toFloat(),
                                    viewportHeight = size.height.toFloat(),
                                    bitmapWidth = bmp.width.toFloat(),
                                    bitmapHeight = bmp.height.toFloat(),
                                    scale = nextScale,
                                )
                                scale = nextScale
                                offset = Offset(
                                    x = anchored.x.coerceIn(-bounds.x, bounds.x),
                                    y = anchored.y.coerceIn(-bounds.y, bounds.y),
                                )
                            }
                            event.changes.forEach { change ->
                                if (change.positionChanged()) change.consume()
                            }
                        } else if (scale > 1.01f && pressedCount == 1) {
                            val panChange = event.calculatePan()
                            val effectivePan = if (!panPastSlop) {
                                cumulativePan += panChange
                                if (cumulativePan.getDistance() < touchSlop) {
                                    // Leave sub-slop movements unconsumed so double-tap zoom-out always registers.
                                    continue
                                }
                                panPastSlop = true
                                cumulativePan
                            } else {
                                panChange
                            }
                            val bounds = computeFitZoomPanBounds(
                                viewportWidth = size.width.toFloat(),
                                viewportHeight = size.height.toFloat(),
                                bitmapWidth = bmp.width.toFloat(),
                                bitmapHeight = bmp.height.toFloat(),
                                scale = scale,
                            )
                            val targetX = (offset.x + effectivePan.x).coerceIn(-bounds.x, bounds.x)
                            val targetY = (offset.y + effectivePan.y).coerceIn(-bounds.y, bounds.y)
                            val consumedX = abs(targetX - offset.x) > 0.5f
                            val consumedY = abs(targetY - offset.y) > 0.5f
                            val mostlyHorizontal = abs(effectivePan.x) > abs(effectivePan.y) * 1.15f
                            if (consumedX || consumedY) {
                                offset = Offset(targetX, targetY)
                            }
                            // Only consume horizontal drags that actually pan inside bounds so edge swipes
                            // pass straight through to HorizontalPager.
                            if (consumedX || (consumedY && !mostlyHorizontal)) {
                                event.changes.forEach { change ->
                                    if (change.positionChanged()) change.consume()
                                }
                            }
                        }
                    } while (event.changes.any { it.pressed })
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        when (entry.status) {
            PromptImageStatus.LOADING -> {
                if (cachedThumbPreview != null) {
                    Image(
                        bitmap = cachedThumbPreview,
                        contentDescription = null,
                        contentScale = ContentScale.Fit,
                        modifier = Modifier
                            .fillMaxSize()
                            .graphicsLayer { alpha = 0.45f },
                    )
                }
                CircularProgressIndicator(
                    modifier = Modifier
                        .size(28.dp)
                        .semantics { contentDescription = loadingA11y },
                    strokeWidth = 2.dp,
                    color = LightboxChromeTokens.OnScrim,
                )
            }
            PromptImageStatus.READY -> {
                val bmp = entry.bitmap
                if (bmp != null) {
                    Image(
                        bitmap = bmp,
                        contentDescription = item.label,
                        contentScale = ContentScale.Fit,
                        modifier = Modifier
                            .fillMaxSize()
                            .graphicsLayer {
                                scaleX = scale
                                scaleY = scale
                                translationX = offset.x
                                translationY = offset.y
                            },
                    )
                } else {
                    GalleryImageErrorState(
                        onRetry = {
                            haptics.perform(OrbitHapticTier.ACTION)
                            retryNonce += 1
                        },
                    )
                }
            }
            PromptImageStatus.ERROR -> {
                GalleryImageErrorState(
                    onRetry = {
                        haptics.perform(OrbitHapticTier.ACTION)
                        retryNonce += 1
                    },
                )
            }
        }
    }
}

@Composable
private fun GalleryImageErrorState(
    onRetry: () -> Unit,
) {
    val typography = OrbitTheme.typography
    Column(
        modifier = Modifier
            .navigationBarsPadding()
            .padding(horizontal = OrbitSpacing.xl),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
    ) {
        Text(
            text = stringResource(R.string.stage_w1_gallery_failed),
            style = typography.subhead,
            color = LightboxChromeTokens.OnScrimMuted,
        )
        FilledTonalButton(
            onClick = onRetry,
            modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
            colors = ButtonDefaults.filledTonalButtonColors(
                containerColor = LightboxChromeTokens.ControlContainer,
                contentColor = LightboxChromeTokens.OnScrim,
            ),
        ) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.RefreshCw,
                contentDescription = null,
                tint = LightboxChromeTokens.OnScrim,
                size = 15.dp,
            )
            Spacer(modifier = Modifier.width(OrbitSpacing.xs))
            Text(
                text = stringResource(R.string.stage_w1_diagram_retry),
                style = typography.subheadMedium,
            )
        }
    }
}

enum class OrbitNativeMediaKind {
    IMAGE,
    VIDEO,
    AUDIO,
    PDF;

    companion object {
        fun inferFromPath(rawPath: String): OrbitNativeMediaKind? {
            val clean = rawPath.trim().substringBefore('#').substringBefore('?')
            val dot = clean.lastIndexOf('.')
            if (dot < 0 || dot == clean.lastIndex) return null
            return when (clean.substring(dot + 1).lowercase(Locale.ROOT)) {
                "png", "jpg", "jpeg", "webp", "gif", "bmp", "ico", "avif", "heic", "heif" -> IMAGE
                "mp4", "m4v", "mov", "webm", "mkv", "ogv", "3gp" -> VIDEO
                "mp3", "m4a", "wav", "ogg", "oga", "opus", "flac", "aac" -> AUDIO
                "pdf" -> PDF
                else -> null
            }
        }
    }
}

@Immutable
data class OrbitNativeMediaRequest(
    val kind: OrbitNativeMediaKind,
    val hostId: String,
    val cwd: String,
    val path: String,
    val title: String,
    val streamUrl: String,
)

@Immutable
data class OrbitInlineMediaContext(
    val store: OrbitAndroidStore,
    val hostId: String,
    val cwd: String,
    val onOpenImage: (PromptGalleryRequest) -> Unit,
    val onOpenMedia: (OrbitNativeMediaRequest) -> Unit,
)

val LocalInlineMediaContext = staticCompositionLocalOf<OrbitInlineMediaContext?> { null }

/**
 * Fullscreen native Android video/audio player (streaming HTTP 206 Range via `VideoView` + `MediaController`)
 * and native `PdfRenderer` vertical page viewer. Zero Base64, zero WebView overhead.
 */
@Composable
fun OrbitNativeMediaDialog(
    request: OrbitNativeMediaRequest,
    onDismiss: () -> Unit,
) {
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val context = LocalContext.current

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        val dialogWindow = (LocalView.current.parent as? DialogWindowProvider)?.window
        SideEffect {
            dialogWindow?.let { win ->
                WindowCompat.setDecorFitsSystemWindows(win, false)
                WindowCompat.getInsetsController(win, win.decorView).apply {
                    isAppearanceLightStatusBars = false
                    isAppearanceLightNavigationBars = false
                }
            }
        }

        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(LightboxChromeTokens.Scrim),
        ) {
            when (request.kind) {
                OrbitNativeMediaKind.VIDEO,
                OrbitNativeMediaKind.AUDIO,
                -> {
                    var isPrepared by remember(request.streamUrl) { mutableStateOf(false) }
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .navigationBarsPadding(),
                        contentAlignment = Alignment.Center,
                    ) {
                        AndroidView(
                            factory = { ctx ->
                                VideoView(ctx).apply {
                                    val controller = MediaController(ctx)
                                    controller.setAnchorView(this)
                                    setMediaController(controller)
                                    setVideoURI(Uri.parse(request.streamUrl))
                                    setOnPreparedListener { mp ->
                                        isPrepared = true
                                        mp.isLooping = false
                                        start()
                                    }
                                }
                            },
                            update = { view ->
                                val targetUri = Uri.parse(request.streamUrl)
                                if (view.tag != request.streamUrl) {
                                    view.tag = request.streamUrl
                                    view.setVideoURI(targetUri)
                                }
                            },
                            onRelease = { view ->
                                runCatching { view.stopPlayback() }
                            },
                            modifier = Modifier.fillMaxWidth(),
                        )
                        if (!isPrepared) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(28.dp),
                                strokeWidth = 2.5.dp,
                                color = LightboxChromeTokens.OnScrim,
                            )
                        }
                    }
                }

                OrbitNativeMediaKind.PDF -> {
                    var pdfPages by remember(request.streamUrl) { mutableStateOf<List<ImageBitmap>>(emptyList()) }
                    var pdfLoading by remember(request.streamUrl) { mutableStateOf(true) }
                    var pdfFailed by remember(request.streamUrl) { mutableStateOf(false) }

                    LaunchedEffect(request.streamUrl) {
                        pdfLoading = true
                        pdfFailed = false
                        val rendered = withContext(Dispatchers.IO) {
                            val tmpFile = File.createTempFile("orbit-pdf-", ".pdf", context.cacheDir)
                            try {
                                val conn = (URL(request.streamUrl).openConnection() as HttpURLConnection).apply {
                                    connectTimeout = 10_000
                                    readTimeout = 25_000
                                    requestMethod = "GET"
                                }
                                try {
                                    if (conn.responseCode !in 200..299) return@withContext null
                                    conn.inputStream.use { input ->
                                        tmpFile.outputStream().use { output -> input.copyTo(output) }
                                    }
                                } finally {
                                    conn.disconnect()
                                }
                                val pfd = ParcelFileDescriptor.open(tmpFile, ParcelFileDescriptor.MODE_READ_ONLY)
                                pfd.use { fd ->
                                    PdfRenderer(fd).use { renderer ->
                                        val count = minOf(renderer.pageCount, 48)
                                        val out = ArrayList<ImageBitmap>(count)
                                        for (idx in 0 until count) {
                                            renderer.openPage(idx).use { page ->
                                                val scale = (1440f / page.width.coerceAtLeast(1)).coerceIn(1f, 2.5f)
                                                val w = (page.width * scale).toInt().coerceAtLeast(1)
                                                val h = (page.height * scale).toInt().coerceAtLeast(1)
                                                val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                                                bmp.eraseColor(android.graphics.Color.WHITE)
                                                page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                                out.add(bmp.asImageBitmap())
                                            }
                                        }
                                        out
                                    }
                                }
                            } catch (_: Throwable) {
                                null
                            } finally {
                                runCatching { tmpFile.delete() }
                            }
                        }
                        pdfLoading = false
                        if (rendered != null && rendered.isNotEmpty()) {
                            pdfPages = rendered
                        } else {
                            pdfFailed = true
                        }
                    }

                    when {
                        pdfLoading -> {
                            CircularProgressIndicator(
                                modifier = Modifier
                                    .size(28.dp)
                                    .align(Alignment.Center),
                                strokeWidth = 2.5.dp,
                                color = LightboxChromeTokens.OnScrim,
                            )
                        }
                        pdfFailed -> {
                            Text(
                                text = stringResource(R.string.stage_media_pdf_error),
                                style = typography.subhead,
                                color = LightboxChromeTokens.OnScrimMuted,
                                modifier = Modifier
                                    .align(Alignment.Center)
                                    .padding(OrbitSpacing.xl),
                            )
                        }
                        else -> {
                            LazyColumn(
                                modifier = Modifier
                                    .fillMaxSize()
                                    .windowInsetsPadding(
                                        WindowInsets.statusBars.union(WindowInsets.displayCutout)
                                            .only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal),
                                    )
                                    .padding(top = 60.dp)
                                    .navigationBarsPadding(),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                itemsIndexed(pdfPages) { idx, pageBitmap ->
                                    Image(
                                        bitmap = pageBitmap,
                                        contentDescription = "${request.title} #${idx + 1}",
                                        contentScale = ContentScale.FillWidth,
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = OrbitSpacing.sm)
                                            .clip(RoundedCornerShape(8.dp)),
                                    )
                                }
                            }
                        }
                    }
                }

                OrbitNativeMediaKind.IMAGE -> Unit
            }

            // Floating translucent top chrome matching PromptImageGalleryDialog
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(LightboxChromeTokens.TopFeatherVeil)
                    .windowInsetsPadding(
                        WindowInsets.statusBars.union(WindowInsets.displayCutout)
                            .only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal),
                    )
                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Text(
                    text = request.title,
                    style = typography.subheadMedium,
                    color = LightboxChromeTokens.OnScrimCaption,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                FilledTonalIconButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onDismiss()
                    },
                    modifier = Modifier.minimumInteractiveComponentSize(),
                    colors = IconButtonDefaults.filledTonalIconButtonColors(
                        containerColor = LightboxChromeTokens.ControlContainer,
                        contentColor = LightboxChromeTokens.OnScrim,
                    ),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = stringResource(R.string.nav_close),
                        tint = LightboxChromeTokens.OnScrim,
                        size = 18.dp,
                    )
                }
            }
        }
    }
}

/**
 * Inline conversation media block (`FfiRichBlock.Media`) supporting zero-Base64 images, videos,
 * audio, and PDFs with 1-tap fullscreen lightbox / native HTTP 206 Range playback.
 */
@Composable
fun OrbitInlineMediaBlock(
    url: String,
    alt: String,
    mediaKind: String,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val mediaCtx = LocalInlineMediaContext.current

    val cleanUrl = url.trim()
    val displayTitle = alt.trim().ifEmpty { cleanUrl.substringAfterLast('/').ifEmpty { cleanUrl } }
    val normalizedKind = remember(mediaKind, cleanUrl) {
        when (mediaKind.trim().lowercase(Locale.ROOT)) {
            "video" -> OrbitNativeMediaKind.VIDEO
            "audio" -> OrbitNativeMediaKind.AUDIO
            "pdf" -> OrbitNativeMediaKind.PDF
            else -> OrbitNativeMediaKind.inferFromPath(cleanUrl) ?: OrbitNativeMediaKind.IMAGE
        }
    }

    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        when (normalizedKind) {
            OrbitNativeMediaKind.IMAGE -> {
                var imageEntry by remember(mediaCtx?.hostId, mediaCtx?.cwd, cleanUrl) {
                    mutableStateOf(
                        mediaCtx?.let {
                            OrbitPromptImageCache.getCached(it.hostId, cleanUrl, it.cwd, preview = true)
                        },
                    )
                }
                LaunchedEffect(mediaCtx?.hostId, mediaCtx?.cwd, cleanUrl) {
                    val ctx = mediaCtx ?: return@LaunchedEffect
                    if (imageEntry?.status == PromptImageStatus.READY && imageEntry?.bitmap != null) return@LaunchedEffect
                    imageEntry = OrbitPromptImageCache.load(
                        store = ctx.store,
                        hostId = ctx.hostId,
                        cwd = ctx.cwd,
                        path = cleanUrl,
                        preview = true,
                    )
                }

                val shape = RoundedCornerShape(12.dp)
                val readyBitmap = imageEntry?.bitmap
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(shape)
                        .border(OrbitSpacing.hairline, colors.hairline, shape)
                        .clickable(enabled = mediaCtx != null, role = Role.Image) {
                            val ctx = mediaCtx ?: return@clickable
                            haptics.perform(OrbitHapticTier.SELECTION)
                            ctx.onOpenImage(
                                PromptGalleryRequest(
                                    hostId = ctx.hostId,
                                    cwd = ctx.cwd,
                                    items = listOf(PromptGalleryItem(label = displayTitle, path = cleanUrl)),
                                    initialIndex = 0,
                                ),
                            )
                        },
                ) {
                    when {
                        readyBitmap != null -> {
                            Image(
                                bitmap = readyBitmap,
                                contentDescription = displayTitle,
                                contentScale = ContentScale.Fit,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(max = 300.dp),
                            )
                        }
                        imageEntry?.status == PromptImageStatus.ERROR -> {
                            InlineMediaCardRow(
                                iconRes = OrbitLucideIcons.Image,
                                title = displayTitle,
                                subtitle = stringResource(R.string.stage_media_tap_preview),
                            )
                        }
                        else -> {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .height(140.dp)
                                    .background(colors.subtleFill),
                                contentAlignment = Alignment.Center,
                            ) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(20.dp),
                                    strokeWidth = 2.dp,
                                    color = colors.fgMuted,
                                )
                            }
                        }
                    }
                }
                if (alt.trim().isNotEmpty()) {
                    Text(
                        text = alt.trim(),
                        style = typography.meta,
                        color = colors.fgMuted,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            OrbitNativeMediaKind.VIDEO,
            OrbitNativeMediaKind.AUDIO,
            OrbitNativeMediaKind.PDF,
            -> {
                val shape = RoundedCornerShape(12.dp)
                val iconRes = when (normalizedKind) {
                    OrbitNativeMediaKind.VIDEO -> OrbitLucideIcons.Play
                    OrbitNativeMediaKind.AUDIO -> OrbitLucideIcons.Music
                    else -> OrbitLucideIcons.FileText
                }
                val subtitle = when (normalizedKind) {
                    OrbitNativeMediaKind.VIDEO -> stringResource(R.string.stage_media_tap_play_video)
                    OrbitNativeMediaKind.AUDIO -> stringResource(R.string.stage_media_tap_play_audio)
                    else -> stringResource(R.string.stage_media_tap_view_pdf)
                }
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(shape)
                        .background(colors.subtleFill)
                        .border(OrbitSpacing.hairline, colors.hairline, shape)
                        .clickable(enabled = mediaCtx != null, role = Role.Button) {
                            val ctx = mediaCtx ?: return@clickable
                            haptics.perform(OrbitHapticTier.SELECTION)
                            val openResolvedUrl: (String?) -> Unit = { rawStreamUrl ->
                                val streamUrl = if (rawStreamUrl != null && normalizedKind == OrbitNativeMediaKind.VIDEO) {
                                    OrbitPromptImageCache.appendLoopbackMediaVariantQuery(rawStreamUrl, "stream=preview")
                                } else {
                                    rawStreamUrl
                                }
                                if (!streamUrl.isNullOrBlank()) {
                                    ctx.onOpenMedia(
                                        OrbitNativeMediaRequest(
                                            kind = normalizedKind,
                                            hostId = ctx.hostId,
                                            cwd = ctx.cwd,
                                            path = cleanUrl,
                                            title = displayTitle,
                                            streamUrl = streamUrl,
                                        ),
                                    )
                                }
                            }
                            if (
                                cleanUrl.startsWith("http://", ignoreCase = true) ||
                                cleanUrl.startsWith("https://", ignoreCase = true)
                            ) {
                                openResolvedUrl(cleanUrl)
                            } else {
                                ctx.store.resolveMediaUrlAsync(ctx.hostId, ctx.cwd, cleanUrl, openResolvedUrl)
                            }
                        },
                ) {
                    InlineMediaCardRow(
                        iconRes = iconRes,
                        title = displayTitle,
                        subtitle = subtitle,
                        accentDarkThumb = normalizedKind == OrbitNativeMediaKind.VIDEO,
                    )
                }
            }
        }
    }
}

@Composable
private fun InlineMediaCardRow(
    iconRes: Int,
    title: String,
    subtitle: String,
    accentDarkThumb: Boolean = false,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(OrbitSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        Box(
            modifier = Modifier
                .size(width = if (accentDarkThumb) 48.dp else 34.dp, height = 36.dp)
                .clip(RoundedCornerShape(8.dp))
                .background(if (accentDarkThumb) OrbitPalette.DarkScrim.copy(alpha = 0.85f) else colors.elevated),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = iconRes,
                contentDescription = null,
                tint = if (accentDarkThumb) OrbitPalette.DarkInkPrimary else colors.fgSecondary,
                size = 16.dp,
            )
        }
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = typography.subheadMedium,
                color = colors.fgPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = subtitle,
                style = typography.meta,
                color = colors.fgMuted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        OrbitLucideIcon(
            iconRes = OrbitLucideIcons.ChevronRight,
            contentDescription = null,
            tint = colors.fgMuted,
            size = 14.dp,
        )
    }
}
