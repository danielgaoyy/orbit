package dev.orbit.android.ui.stage

import android.graphics.BitmapFactory
import android.util.Base64
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.readWorkspaceFileChunk
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import uniffi.orbit_ffi_uniffi.FfiPromptBadge
import java.util.concurrent.ConcurrentHashMap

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
 * Bounded LRU decoded bitmap cache for prompt image thumbnails & fullscreen gallery (`H-16`).
 * Downsamples oversized images cleanly on `Dispatchers.IO` and deduplicates concurrent loads
 * so scrolling across image-heavy conversations never flickers or causes OOM.
 */
object OrbitPromptImageCache {
    private const val MAX_CACHE_KIB = 32 * 1024 // 32 MiB byte-budgeted bitmap cache (`P1-7`)
    private const val MAX_DECODE_DIMENSION_PX = 2048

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

    private fun buildKey(hostId: String, path: String): String =
        "${hostId.trim()}::${path.trim()}"

    fun getCached(hostId: String, path: String): OrbitPromptImageEntry? {
        val key = buildKey(hostId, path)
        if (hostId.isBlank() || path.isBlank()) return null
        return synchronized(lock) { cache.get(key) }
    }

    fun seedFromBytes(hostId: String, path: String, bytes: ByteArray) {
        if (hostId.isBlank() || path.isBlank() || bytes.isEmpty()) return
        val decoded = decodeSampledBitmap(bytes) ?: return
        val key = buildKey(hostId, path)
        synchronized(lock) {
            cache.put(
                key,
                OrbitPromptImageEntry(
                    status = PromptImageStatus.READY,
                    bitmap = decoded.first,
                    resolvedPath = path.trim(),
                    byteCount = decoded.second,
                ),
            )
        }
    }

    fun invalidate(hostId: String, path: String) {
        if (hostId.isBlank() || path.isBlank()) return
        synchronized(lock) { cache.remove(buildKey(hostId, path)) }
    }

    suspend fun load(
        store: OrbitAndroidStore,
        hostId: String,
        cwd: String,
        path: String,
    ): OrbitPromptImageEntry {
        val cleanHost = hostId.trim()
        val cleanPath = path.trim()
        val cleanCwd = cwd.trim().ifEmpty { "~" }
        if (cleanHost.isEmpty() || cleanPath.isEmpty()) {
            return OrbitPromptImageEntry(status = PromptImageStatus.ERROR, resolvedPath = cleanPath)
        }

        getCached(cleanHost, cleanPath)?.let { return it }

        val key = buildKey(cleanHost, cleanPath)
        val existing = inFlight[key]
        val deferred = if (existing != null) {
            existing
        } else {
            // Launch shared fetch on cache-owned SupervisorJob+IO scope so cancelling one thumbnail
            // observer never cancels the Deferred awaited by the fullscreen gallery (`P1-7`).
            val created = cacheScope.async(start = CoroutineStart.LAZY) {
                try {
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
                                    decodeSampledBitmap(bytes)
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

    private fun decodeSampledBitmap(bytes: ByteArray): Pair<ImageBitmap, Int>? {
        val boundsOpts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, boundsOpts)
        if (boundsOpts.outWidth <= 0 || boundsOpts.outHeight <= 0) return null

        var sampleSize = 1
        val maxSide = maxOf(boundsOpts.outWidth, boundsOpts.outHeight)
        while (maxSide / sampleSize > MAX_DECODE_DIMENSION_PX) {
            sampleSize *= 2
        }
        val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
        val raw = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, decodeOpts) ?: return null
        return raw.asImageBitmap() to raw.allocationByteCount
    }
}

private val PROMPT_THUMB_SIZE = 56.dp

/**
 * Crisp 56x56dp rounded thumbnail above user prompt bubbles backed by `OrbitPromptImageCache`.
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
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current
    val effectivePath = badge.path?.trim().orEmpty()
    val previewA11y = stringResource(R.string.stage_w1_preview_image, badge.label)

    var entry by remember(hostId, effectivePath) {
        mutableStateOf(
            if (hostId.isNotBlank() && effectivePath.isNotBlank()) {
                OrbitPromptImageCache.getCached(hostId, effectivePath)
                    ?: OrbitPromptImageEntry(status = PromptImageStatus.LOADING, resolvedPath = effectivePath)
            } else {
                OrbitPromptImageEntry(status = PromptImageStatus.ERROR, resolvedPath = effectivePath)
            }
        )
    }

    LaunchedEffect(hostId, cwd, effectivePath, store) {
        if (store == null || hostId.isBlank() || effectivePath.isBlank()) {
            entry = OrbitPromptImageEntry(status = PromptImageStatus.ERROR, resolvedPath = effectivePath)
            return@LaunchedEffect
        }
        val cached = OrbitPromptImageCache.getCached(hostId, effectivePath)
        if (cached != null) {
            entry = cached
            return@LaunchedEffect
        }
        entry = OrbitPromptImageEntry(status = PromptImageStatus.LOADING, resolvedPath = effectivePath)
        entry = OrbitPromptImageCache.load(store, hostId, cwd, effectivePath)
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
                    .semantics { contentDescription = badge.label },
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
                        .semantics { contentDescription = previewA11y }
                        .clickable {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            onClick()
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    Image(
                        bitmap = bmp,
                        contentDescription = previewA11y,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier.fillMaxSize(),
                    )
                }
            } else {
                PromptImageFallbackPill(label = badge.label, modifier = modifier)
            }
        }
        PromptImageStatus.ERROR -> {
            PromptImageFallbackPill(label = badge.label, modifier = modifier)
        }
    }
}

@Composable
private fun PromptImageFallbackPill(
    label: String,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val pillShape = RoundedCornerShape(10.dp)
    Row(
        modifier = modifier
            .clip(pillShape)
            .background(colors.code, pillShape)
            .border(OrbitSpacing.hairline, colors.hairline, pillShape)
            .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.xs),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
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
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.widthIn(max = 160.dp),
        )
    }
}

/**
 * Fullscreen edge-to-edge swipeable image gallery lightbox (`H-16`):
 * - Swipe between multi-image attachments via `HorizontalPager`
 * - `1 / N` tabular counter badge when `items.size > 1`
 * - Pinch-to-zoom (`1x..4x`), pan when zoomed, and double-tap zoom toggle (`1x <-> 2.5x`)
 *   without fighting `HorizontalPager` swiping at `1x` scale
 * - `48.dp` circular close target (`OrbitLucideIcons.X`)
 */
@Composable
fun PromptImageGalleryDialog(
    request: PromptGalleryRequest,
    store: OrbitAndroidStore,
    onDismiss: () -> Unit,
) {
    if (request.items.isEmpty()) return
    val typography = OrbitTheme.typography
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
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black.copy(alpha = 0.94f)),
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

            // Floating frameless top bar: caption + `1 / N` counter + 48dp Close button
            Row(
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .statusBarsPadding()
                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = activeItem.label,
                    style = typography.subheadMedium,
                    color = Color.White.copy(alpha = 0.9f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier
                        .weight(1f)
                        .padding(end = OrbitSpacing.sm),
                )

                if (request.items.size > 1) {
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(Color.White.copy(alpha = 0.14f), CircleShape)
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
                            color = Color.White,
                        )
                    }
                }

                Box(
                    modifier = Modifier
                        .padding(start = OrbitSpacing.xs)
                        .size(OrbitSpacing.touchTarget)
                        .clip(CircleShape)
                        .clickable(onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .clip(CircleShape)
                            .background(Color.White.copy(alpha = 0.16f), CircleShape),
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = stringResource(R.string.nav_close),
                            tint = Color.White,
                            size = 18.dp,
                        )
                    }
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
    val typography = OrbitTheme.typography
    var entry by remember(hostId, item.path) {
        mutableStateOf(
            OrbitPromptImageCache.getCached(hostId, item.path)
                ?: OrbitPromptImageEntry(status = PromptImageStatus.LOADING, resolvedPath = item.path)
        )
    }

    LaunchedEffect(hostId, cwd, item.path) {
        val cached = OrbitPromptImageCache.getCached(hostId, item.path)
        if (cached != null) {
            entry = cached
        } else {
            entry = OrbitPromptImageEntry(status = PromptImageStatus.LOADING, resolvedPath = item.path)
            entry = OrbitPromptImageCache.load(store, hostId, cwd, item.path)
        }
    }

    var scale by remember(item.path) { mutableFloatStateOf(1f) }
    var offset by remember(item.path) { mutableStateOf(Offset.Zero) }

    LaunchedEffect(isCurrentPage) {
        if (!isCurrentPage && scale > 1f) {
            scale = 1f
            offset = Offset.Zero
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .pointerInput(item.path) {
                detectTapGestures(
                    onDoubleTap = {
                        if (scale > 1.05f) {
                            scale = 1f
                            offset = Offset.Zero
                        } else {
                            scale = 2.5f
                            offset = Offset.Zero
                        }
                    },
                )
            }
            .pointerInput(item.path) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    do {
                        val event = awaitPointerEvent()
                        val zoomChange = event.calculateZoom()
                        val panChange = event.calculatePan()
                        val multiTouch = event.changes.count { it.pressed } > 1
                        if (multiTouch || scale > 1.01f) {
                            val nextScale = (scale * zoomChange).coerceIn(1f, 4f)
                            scale = nextScale
                            if (nextScale <= 1.01f) {
                                scale = 1f
                                offset = Offset.Zero
                            } else {
                                val maxX = (size.width * (nextScale - 1f)) / 2f
                                val maxY = (size.height * (nextScale - 1f)) / 2f
                                offset = Offset(
                                    x = (offset.x + panChange.x).coerceIn(-maxX, maxX),
                                    y = (offset.y + panChange.y).coerceIn(-maxY, maxY),
                                )
                            }
                            event.changes.forEach { change ->
                                if (change.positionChanged()) change.consume()
                            }
                        }
                    } while (event.changes.any { it.pressed })
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        when (entry.status) {
            PromptImageStatus.LOADING -> {
                CircularProgressIndicator(
                    modifier = Modifier.size(26.dp),
                    strokeWidth = 2.dp,
                    color = Color.White,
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
                    Text(
                        text = stringResource(R.string.stage_w1_gallery_failed),
                        style = typography.subhead,
                        color = Color.White.copy(alpha = 0.72f),
                    )
                }
            }
            PromptImageStatus.ERROR -> {
                Text(
                    text = stringResource(R.string.stage_w1_gallery_failed),
                    style = typography.subhead,
                    color = Color.White.copy(alpha = 0.72f),
                )
            }
        }
    }
}
