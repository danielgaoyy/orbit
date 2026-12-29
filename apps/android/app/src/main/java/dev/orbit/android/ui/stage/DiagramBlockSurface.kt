package dev.orbit.android.ui.stage

import android.annotation.SuppressLint
import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.ContextWrapper
import android.content.MutableContextWrapper
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas as AndroidCanvas
import android.graphics.Color as AndroidColor
import android.util.LruCache
import android.view.View
import android.view.ViewGroup
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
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
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.DisableSelection
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import dev.orbit.android.R
import dev.orbit.android.ffi.OrbitDecodedOvdl
import dev.orbit.android.ffi.OrbitFastJniBridge
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitPalette
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import uniffi.orbit_ffi_uniffi.FfiDiagramKind
import uniffi.orbit_ffi_uniffi.FfiDiagramTheme
import uniffi.orbit_ffi_uniffi.FfiRenderDiagramView
import uniffi.orbit_ffi_uniffi.FfiRichBlock
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileOutputStream
import java.lang.ref.WeakReference
import java.security.MessageDigest
import kotlin.math.roundToInt

val LocalDiagramRenderer =
    staticCompositionLocalOf<(suspend (FfiDiagramKind, String, Boolean) -> FfiRenderDiagramView?)?> {
        null
    }

private const val SYNTHETIC_DIAGRAM_ORIGIN = "https://diagram.orbit.invalid/"
private const val STALE_TEMP_FILE_AGE_MS = 60_000L

private val DIAGRAM_HEX_DIGITS = charArrayOf(
    '0', '1', '2', '3', '4', '5', '6', '7',
    '8', '9', 'a', 'b', 'c', 'd', 'e', 'f',
)

private val DiagramTabRipple = ripple(bounded = true)

private fun Color.toCssHexRgb(): String {
    val rgb = toArgb() and 0x00FFFFFF
    val chars = CharArray(7)
    chars[0] = '#'
    chars[1] = DIAGRAM_HEX_DIGITS[(rgb ushr 20) and 0xF]
    chars[2] = DIAGRAM_HEX_DIGITS[(rgb ushr 16) and 0xF]
    chars[3] = DIAGRAM_HEX_DIGITS[(rgb ushr 12) and 0xF]
    chars[4] = DIAGRAM_HEX_DIGITS[(rgb ushr 8) and 0xF]
    chars[5] = DIAGRAM_HEX_DIGITS[(rgb ushr 4) and 0xF]
    chars[6] = DIAGRAM_HEX_DIGITS[rgb and 0xF]
    return String(chars)
}

private fun defaultDiagramFgHex(isDark: Boolean): String =
    (if (isDark) OrbitPalette.DarkInkPrimary else OrbitPalette.LightInkPrimary).toCssHexRgb()

private fun writeUtf8FileAtomically(target: File, content: String) {
    val parent = target.parentFile ?: return
    val tmp = File(parent, "${target.name}.${System.nanoTime()}.tmp")
    try {
        tmp.writeText(content, Charsets.UTF_8)
        if (!tmp.renameTo(target)) {
            tmp.copyTo(target, overwrite = true)
            tmp.delete()
        }
    } catch (t: Throwable) {
        tmp.delete()
        throw t
    }
}

private fun sweepStaleTempFiles(dir: File) {
    val cutoff = System.currentTimeMillis() - STALE_TEMP_FILE_AGE_MS
    val tempFiles = dir.listFiles { f -> f.isFile && f.name.endsWith(".tmp") } ?: return
    for (tmp in tempFiles) {
        if (tmp.lastModified() in 1L..cutoff) {
            tmp.delete()
        }
    }
}

/**
 * Bounded two-tier (byte-sized in-memory LRU `6 MiB` + bounded atomic disk cache under
 * `<cacheDir>/orbit_diagrams/`) SVG diagram render cache (`H-18`) so recycled LazyColumn rows
 * and reopened conversations avoid redundant Rust diagram renderer invocations.
 */
internal object OrbitDiagramCache {
    private const val MAX_MEMORY_KB = 6 * 1024 // 6 MiB UTF-16 SVG cache
    private const val MAX_SINGLE_ENTRY_KB = MAX_MEMORY_KB / 2
    private const val MAX_DISK_ENTRIES = 48
    private const val MAX_DISK_BYTES = 8L * 1024L * 1024L

    private val lock = Any()
    private val memory = object : LruCache<String, FfiRenderDiagramView>(MAX_MEMORY_KB) {
        override fun sizeOf(key: String, value: FfiRenderDiagramView): Int =
            estimateEntryKb(value)
    }

    private fun estimateEntryKb(view: FfiRenderDiagramView): Int {
        val svgBytes = (view.svg?.length ?: 0) * 2
        val labelBytes = (view.diagramTypeLabel?.length ?: 0) * 2
        return ((svgBytes + labelBytes + 1023) / 1024).coerceAtLeast(1)
    }

    fun buildKey(
        kind: FfiDiagramKind,
        isDark: Boolean,
        rawCode: String,
        contentHash: String = "",
    ): String {
        val prefix = "${kind.name.lowercase()}_${if (isDark) "d" else "l"}"
        val trimmedHash = contentHash.trim()
        if (trimmedHash.isNotEmpty()) {
            val safe = StringBuilder(trimmedHash.length.coerceAtMost(32))
            for (i in 0 until trimmedHash.length) {
                val ch = trimmedHash[i]
                if (ch in '0'..'9' || ch in 'a'..'z' || ch in 'A'..'Z' || ch == '_' || ch == '-') {
                    safe.append(ch.lowercaseChar())
                    if (safe.length == 32) break
                }
            }
            if (safe.length >= 8) {
                return "${prefix}_h_$safe"
            }
        }
        val digest = MessageDigest.getInstance("SHA-256")
            .digest("${kind.name}|${if (isDark) "dark" else "light"}|$rawCode".toByteArray(Charsets.UTF_8))
        val hex = CharArray(24)
        for (i in 0 until 12) {
            val v = digest[i].toInt() and 0xFF
            hex[i * 2] = DIAGRAM_HEX_DIGITS[v ushr 4]
            hex[i * 2 + 1] = DIAGRAM_HEX_DIGITS[v and 0x0F]
        }
        return "${prefix}_${String(hex)}"
    }

    fun getMemory(key: String): FfiRenderDiagramView? = synchronized(lock) { memory.get(key) }

    fun putMemory(key: String, view: FfiRenderDiagramView) {
        if (view.svg.isNullOrBlank() || view.error != null) return
        if (estimateEntryKb(view) > MAX_SINGLE_ENTRY_KB) return
        synchronized(lock) { memory.put(key, view) }
    }

    suspend fun getFromDisk(
        context: Context,
        key: String,
        kind: FfiDiagramKind,
        isDark: Boolean,
    ): FfiRenderDiagramView? = withContext(Dispatchers.IO) {
        runCatching {
            val dir = File(context.cacheDir, "orbit_diagrams")
            val svgFile = File(dir, "$key.svg")
            val metaFile = File(dir, "$key.meta")
            if (!svgFile.isFile || !metaFile.isFile) return@withContext null
            val svg = svgFile.readText(Charsets.UTF_8)
            if (svg.isBlank()) return@withContext null
            val metaParts = metaFile.readText(Charsets.UTF_8).split('\n')
            val width = metaParts.getOrNull(0)?.toFloatOrNull()?.takeIf { it > 0f } ?: 480f
            val height = metaParts.getOrNull(1)?.toFloatOrNull()?.takeIf { it > 0f } ?: 260f
            val label = metaParts.getOrNull(2)?.takeIf { it.isNotBlank() }
            val now = System.currentTimeMillis()
            svgFile.setLastModified(now)
            metaFile.setLastModified(now)
            val view = FfiRenderDiagramView(
                kind = kind,
                theme = if (isDark) FfiDiagramTheme.DARK else FfiDiagramTheme.LIGHT,
                svg = svg,
                width = width,
                height = height,
                error = null,
                diagramTypeLabel = label,
            )
            putMemory(key, view)
            view
        }.getOrNull()
    }

    suspend fun putToDisk(
        context: Context,
        key: String,
        view: FfiRenderDiagramView,
    ) = withContext(Dispatchers.IO) {
        val svg = view.svg?.takeIf { it.isNotBlank() && view.error == null } ?: return@withContext
        runCatching {
            val dir = File(context.cacheDir, "orbit_diagrams")
            if (!dir.exists()) dir.mkdirs()
            val svgFile = File(dir, "$key.svg")
            val metaFile = File(dir, "$key.meta")
            // Write SVG payload before metadata so a partial crash never exposes orphan metadata.
            writeUtf8FileAtomically(svgFile, svg)
            val meta = "${view.width}\n${view.height}\n${view.diagramTypeLabel.orEmpty()}"
            writeUtf8FileAtomically(metaFile, meta)
            evictDiskIfNeeded(dir)
        }
    }

    private fun evictDiskIfNeeded(dir: File) {
        sweepStaleTempFiles(dir)
        val svgFiles = dir.listFiles { f -> f.isFile && f.name.endsWith(".svg") } ?: return
        var totalBytes = svgFiles.sumOf { it.length() }
        if (svgFiles.size <= MAX_DISK_ENTRIES && totalBytes <= MAX_DISK_BYTES) return
        val sorted = svgFiles.sortedBy { it.lastModified() }
        var remaining = sorted.size
        for (file in sorted) {
            if (remaining <= MAX_DISK_ENTRIES && totalBytes <= MAX_DISK_BYTES) break
            totalBytes -= file.length()
            remaining -= 1
            file.delete()
            File(dir, file.name.removeSuffix(".svg") + ".meta").delete()
        }
    }
}

/**
 * Bounded byte-sized in-memory LRU (`16 MiB`) + bounded PNG disk cache (`<= 48` files, `<= 8 MiB`)
 * under `<cacheDir>/orbit_diagrams/` for offscreen-rasterized Stage diagrams (`H-18`).
 * Guarantees Stage `LazyColumn` cells render pure native Compose `Image` bitmaps with zero live `WebView`s.
 */
internal object OrbitDiagramBitmapCache {
    private const val MAX_MEMORY_KB = 16 * 1024 // 16 MiB
    private const val MAX_DISK_PNG_FILES = 48
    private const val MAX_DISK_PNG_BYTES = 8L * 1024L * 1024L

    private data class CachedBitmapEntry(
        val image: ImageBitmap,
        val byteCount: Int,
    )

    private val lock = Any()
    private val memory = object : LruCache<String, CachedBitmapEntry>(MAX_MEMORY_KB) {
        override fun sizeOf(key: String, value: CachedBitmapEntry): Int =
            (value.byteCount / 1024).coerceAtLeast(1)
    }

    fun buildBitmapKey(svgKey: String, widthPx: Int, heightPx: Int): String {
        val bucketW = ((widthPx.coerceIn(240, 1440) + 31) / 32) * 32
        val bucketH = ((heightPx.coerceIn(135, 1080) + 31) / 32) * 32
        return "${svgKey}_${bucketW}x${bucketH}"
    }

    fun getMemory(bitmapKey: String): ImageBitmap? = synchronized(lock) {
        memory.get(bitmapKey)?.image
    }

    fun putMemory(bitmapKey: String, image: ImageBitmap, byteCount: Int) {
        if (byteCount <= 0 || image.width <= 0 || image.height <= 0) return
        synchronized(lock) {
            memory.put(bitmapKey, CachedBitmapEntry(image = image, byteCount = byteCount))
        }
    }

    suspend fun getFromDisk(
        context: Context,
        bitmapKey: String,
    ): ImageBitmap? = withContext(Dispatchers.IO) {
        runCatching {
            val dir = File(context.cacheDir, "orbit_diagrams")
            val pngFile = File(dir, "$bitmapKey.png")
            if (!pngFile.isFile || pngFile.length() <= 0L) return@withContext null
            val bmp = BitmapFactory.decodeFile(pngFile.absolutePath) ?: return@withContext null
            if (bmp.width <= 0 || bmp.height <= 0) {
                bmp.recycle()
                pngFile.delete()
                return@withContext null
            }
            pngFile.setLastModified(System.currentTimeMillis())
            val image = bmp.asImageBitmap()
            putMemory(bitmapKey, image, bmp.byteCount)
            image
        }.getOrNull()
    }

    suspend fun putToDisk(
        context: Context,
        bitmapKey: String,
        bitmap: Bitmap,
    ) = withContext(Dispatchers.IO) {
        if (bitmap.isRecycled || bitmap.width <= 0 || bitmap.height <= 0) return@withContext
        runCatching {
            val dir = File(context.cacheDir, "orbit_diagrams")
            if (!dir.exists()) dir.mkdirs()
            val target = File(dir, "$bitmapKey.png")
            val tmp = File(dir, "$bitmapKey.png.${System.nanoTime()}.tmp")
            try {
                val compressed = FileOutputStream(tmp).use { out ->
                    bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
                }
                if (compressed && tmp.length() > 0L) {
                    if (!tmp.renameTo(target)) {
                        tmp.copyTo(target, overwrite = true)
                        tmp.delete()
                    }
                    evictDiskIfNeeded(dir)
                } else {
                    tmp.delete()
                }
            } catch (t: Throwable) {
                tmp.delete()
                throw t
            }
        }
    }

    private fun evictDiskIfNeeded(dir: File) {
        sweepStaleTempFiles(dir)
        val pngFiles = dir.listFiles { f -> f.isFile && f.name.endsWith(".png") } ?: return
        var totalBytes = pngFiles.sumOf { it.length() }
        if (pngFiles.size <= MAX_DISK_PNG_FILES && totalBytes <= MAX_DISK_PNG_BYTES) return
        val sorted = pngFiles.sortedBy { it.lastModified() }
        var remaining = sorted.size
        for (file in sorted) {
            if (remaining <= MAX_DISK_PNG_FILES && totalBytes <= MAX_DISK_PNG_BYTES) break
            totalBytes -= file.length()
            remaining -= 1
            file.delete()
        }
    }
}

private tailrec fun Context.findHostingActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findHostingActivity()
    else -> null
}

private fun buildHardenedStaticWebViewClient(
    onMainFrameFinished: ((WebView, String?) -> Unit)? = null,
    onMainFrameError: ((WebView, String?) -> Unit)? = null,
    onRendererGone: ((WebView) -> Boolean)? = null,
): WebViewClient = object : WebViewClient() {
    override fun shouldOverrideUrlLoading(
        view: WebView?,
        request: WebResourceRequest?,
    ): Boolean = true

    override fun shouldInterceptRequest(
        view: WebView?,
        request: WebResourceRequest?,
    ): WebResourceResponse? {
        val scheme = request?.url?.scheme?.lowercase()
        if (scheme == "about" || scheme == "data") {
            return null
        }
        return WebResourceResponse(
            "text/plain",
            "UTF-8",
            ByteArrayInputStream(ByteArray(0)),
        )
    }

    override fun onPageFinished(view: WebView?, url: String?) {
        super.onPageFinished(view, url)
        if (view != null && !url.isNullOrBlank() && url != "about:blank") {
            onMainFrameFinished?.invoke(view, url)
        }
    }

    override fun onReceivedError(
        view: WebView?,
        request: WebResourceRequest?,
        error: WebResourceError?,
    ) {
        super.onReceivedError(view, request, error)
        if (view != null && request?.isForMainFrame == true) {
            onMainFrameError?.invoke(view, request.url?.toString())
        }
    }

    override fun onRenderProcessGone(
        view: WebView?,
        detail: RenderProcessGoneDetail?,
    ): Boolean {
        if (view != null && onRendererGone != null) {
            return onRendererGone.invoke(view)
        }
        return true
    }
}

/**
 * Single shared offscreen hardened `WebView` rasterizer (`H-18`), mirroring iOS
 * `OrbitDiagramOffscreenRasterizer`.
 *
 * - Strictly `javaScriptEnabled = false`, `blockNetworkLoads = true`, `blockNetworkImage = true`,
 *   `allowFileAccess = false`, `allowContentAccess = false`, and navigation-blocking `WebViewClient`.
 * - Each raster job loads under a unique non-network synthetic URL
 *   (`https://diagram.orbit.invalid/job/<generation>/`) so Android WebView never collapses `baseUrl`
 *   to `"about:blank"` and stale `onPageFinished` / `onReceivedError` callbacks can never poison a
 *   subsequent job's bitmap cache entry.
 * - Attached transiently behind the Activity root content view (`alpha = 0.01f`, zero touch/focus/a11y)
 *   only while jobs are actively rasterizing, and immediately detached with `MutableContextWrapper`
 *   reset to `applicationContext` when idle so zero Activity references leak.
 * - Uses LIFO prioritization with eager cancellation cleanup so fast scrolling rasterizes newly
 *   visible diagrams first and never wastes work on offscreen rows.
 */
internal object OrbitDiagramOffscreenRasterizer {
    private const val RASTER_TIMEOUT_MS = 3_500L

    private class PendingJob(
        val appContext: Context,
        val activityRef: WeakReference<Activity?>,
        val bitmapKey: String,
        val svg: String,
        val widthPx: Int,
        val heightPx: Int,
        val fgHex: String,
        val waiters: MutableList<CompletableDeferred<ImageBitmap?>>,
    )

    private val mainScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private var appContextRef: Context? = null
    private var mutableContext: MutableContextWrapper? = null
    private var hostContainer: FrameLayout? = null
    private var webView: WebView? = null

    private val queue = ArrayDeque<PendingJob>()
    private var activeJob: PendingJob? = null
    private var activeGeneration: Long = 0L
    private var activeJobUrl: String? = null
    private var activeTimeoutJob: Job? = null
    private var activeCaptureJob: Job? = null

    private fun normalizeJobUrl(url: String): String =
        url.substringBefore('#').substringBefore('?').trimEnd('/')

    private fun matchesActiveJobUrl(url: String?): Boolean {
        val expected = activeJobUrl ?: return false
        if (url.isNullOrBlank() || url == "about:blank") return false
        return normalizeJobUrl(url) == normalizeJobUrl(expected)
    }

    suspend fun rasterize(
        context: Context,
        bitmapKey: String,
        svg: String,
        widthPx: Int,
        heightPx: Int,
        isDark: Boolean,
        skipDiskLookup: Boolean = false,
        fgHex: String = defaultDiagramFgHex(isDark),
    ): ImageBitmap? {
        OrbitDiagramBitmapCache.getMemory(bitmapKey)?.let { return it }
        if (!skipDiskLookup) {
            OrbitDiagramBitmapCache.getFromDisk(context, bitmapKey)?.let { return it }
        }

        val waiter = CompletableDeferred<ImageBitmap?>()
        val appCtx = context.applicationContext
        val activityRef = WeakReference(context.findHostingActivity())
        val clampedW = widthPx.coerceIn(240, 1440)
        val clampedH = heightPx.coerceIn(135, 1080)

        return try {
            withContext(Dispatchers.Main.immediate) {
                OrbitDiagramBitmapCache.getMemory(bitmapKey)?.let { hit ->
                    waiter.complete(hit)
                    return@withContext
                }
                val current = activeJob
                if (current != null && current.bitmapKey == bitmapKey) {
                    current.waiters.add(waiter)
                    return@withContext
                }
                val queuedIdx = queue.indexOfFirst { it.bitmapKey == bitmapKey }
                if (queuedIdx >= 0) {
                    val queued = queue.removeAt(queuedIdx)
                    queued.waiters.add(waiter)
                    queue.addLast(queued)
                    return@withContext
                }
                queue.addLast(
                    PendingJob(
                        appContext = appCtx,
                        activityRef = activityRef,
                        bitmapKey = bitmapKey,
                        svg = svg,
                        widthPx = clampedW,
                        heightPx = clampedH,
                        fgHex = fgHex,
                        waiters = mutableListOf(waiter),
                    ),
                )
                pumpNextIfIdle()
            }
            waiter.await()
        } catch (ce: CancellationException) {
            withContext(NonCancellable + Dispatchers.Main.immediate) {
                cancelWaiter(bitmapKey, waiter)
            }
            throw ce
        }
    }

    private fun cancelWaiter(bitmapKey: String, waiter: CompletableDeferred<ImageBitmap?>) {
        val current = activeJob
        if (current != null && current.bitmapKey == bitmapKey) {
            current.waiters.remove(waiter)
            current.waiters.removeAll { it.isCancelled }
            if (current.waiters.isEmpty()) {
                runCatching { webView?.stopLoading() }
                finishActiveJob(null, expectedGeneration = activeGeneration)
            }
            return
        }
        val queuedIdx = queue.indexOfFirst { it.bitmapKey == bitmapKey }
        if (queuedIdx >= 0) {
            val pending = queue[queuedIdx]
            pending.waiters.remove(waiter)
            pending.waiters.removeAll { it.isCancelled }
            if (pending.waiters.isEmpty()) {
                queue.removeAt(queuedIdx)
            }
        }
        detachHostContainerIfIdle()
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun ensureAttachedWebView(job: PendingJob): WebView? {
        val appCtx = job.appContext
        appContextRef = appCtx
        val activity = job.activityRef.get()?.takeIf { !it.isFinishing && !it.isDestroyed }
        val ctxWrapper = mutableContext ?: MutableContextWrapper(appCtx).also { mutableContext = it }
        ctxWrapper.baseContext = activity ?: appCtx

        val container = hostContainer ?: FrameLayout(ctxWrapper).apply {
            setBackgroundColor(AndroidColor.TRANSPARENT)
            alpha = 0.01f
            isClickable = false
            isFocusable = false
            isFocusableInTouchMode = false
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            setOnTouchListener { _, _ -> false }
        }.also { hostContainer = it }

        val wv = webView ?: runCatching {
            WebView(ctxWrapper).apply {
                setBackgroundColor(AndroidColor.TRANSPARENT)
                setLayerType(View.LAYER_TYPE_SOFTWARE, null)
                settings.javaScriptEnabled = false
                settings.allowFileAccess = false
                settings.allowContentAccess = false
                settings.blockNetworkLoads = true
                settings.blockNetworkImage = true
                settings.setSupportZoom(false)
                settings.builtInZoomControls = false
                settings.displayZoomControls = false
                settings.loadWithOverviewMode = false
                settings.useWideViewPort = false
                isVerticalScrollBarEnabled = false
                isHorizontalScrollBarEnabled = false
                isClickable = false
                isFocusable = false
                isFocusableInTouchMode = false
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
                setOnTouchListener { _, _ -> false }
                webViewClient = buildHardenedStaticWebViewClient(
                    onMainFrameFinished = { view, url ->
                        if (view === webView && matchesActiveJobUrl(url)) {
                            scheduleBitmapCapture(view, activeGeneration, activeJobUrl)
                        }
                    },
                    onMainFrameError = { view, failingUrl ->
                        if (view === webView && matchesActiveJobUrl(failingUrl)) {
                            finishActiveJob(null, expectedGeneration = activeGeneration)
                        }
                    },
                    onRendererGone = { broken ->
                        val wasActive = broken === webView
                        val gen = activeGeneration
                        destroyWebViewInstance(broken)
                        if (wasActive) {
                            finishActiveJob(null, expectedGeneration = gen)
                        }
                        true
                    },
                )
            }
        }.getOrNull()?.also { webView = it } ?: return null

        container.layoutParams = FrameLayout.LayoutParams(job.widthPx, job.heightPx)
        wv.layoutParams = FrameLayout.LayoutParams(job.widthPx, job.heightPx)
        if (wv.parent !== container) {
            (wv.parent as? ViewGroup)?.removeView(wv)
            container.addView(wv)
        }

        val rootContent = activity?.findViewById<ViewGroup>(android.R.id.content)
        if (rootContent != null && container.parent !== rootContent) {
            (container.parent as? ViewGroup)?.removeView(container)
            rootContent.addView(container, 0)
        }

        val wSpec = View.MeasureSpec.makeMeasureSpec(job.widthPx, View.MeasureSpec.EXACTLY)
        val hSpec = View.MeasureSpec.makeMeasureSpec(job.heightPx, View.MeasureSpec.EXACTLY)
        container.measure(wSpec, hSpec)
        container.layout(0, 0, job.widthPx, job.heightPx)
        wv.measure(wSpec, hSpec)
        wv.layout(0, 0, job.widthPx, job.heightPx)
        return wv
    }

    private fun detachHostContainerIfIdle(clearBlank: Boolean = true) {
        if (activeJob != null || queue.isNotEmpty()) return
        if (clearBlank) {
            webView?.let { wv ->
                runCatching {
                    wv.stopLoading()
                    wv.loadUrl("about:blank")
                }
            }
        }
        hostContainer?.let { container ->
            (container.parent as? ViewGroup)?.removeView(container)
        }
        appContextRef?.let { appCtx ->
            mutableContext?.baseContext = appCtx
        }
    }

    private fun destroyWebViewInstance(target: WebView) {
        runCatching {
            target.stopLoading()
            (target.parent as? ViewGroup)?.removeView(target)
            target.removeAllViews()
            target.destroy()
        }
        if (webView === target) {
            webView = null
        }
    }

    private fun popNextLiveJob(): PendingJob? {
        while (queue.isNotEmpty()) {
            // LIFO prioritizes newly visible diagrams during fast LazyColumn scrolling.
            val candidate = queue.removeLast()
            candidate.waiters.removeAll { it.isCancelled }
            if (candidate.waiters.isEmpty()) continue
            val cached = OrbitDiagramBitmapCache.getMemory(candidate.bitmapKey)
            if (cached != null) {
                candidate.waiters.forEach { it.complete(cached) }
                continue
            }
            return candidate
        }
        return null
    }

    private fun pumpNextIfIdle() {
        if (activeJob != null) return
        val next = popNextLiveJob()
        if (next == null) {
            detachHostContainerIfIdle()
            return
        }

        activeJob = next
        activeGeneration += 1L
        val generation = activeGeneration
        val jobUrl = "${SYNTHETIC_DIAGRAM_ORIGIN}job/$generation/"
        activeJobUrl = jobUrl

        val wv = ensureAttachedWebView(next)
        if (wv == null) {
            finishActiveJob(null, expectedGeneration = generation)
            return
        }

        val html = buildDiagramHtml(svg = next.svg, fgHex = next.fgHex, zoomable = false)
        runCatching {
            wv.stopLoading()
            wv.loadDataWithBaseURL(jobUrl, html, "text/html", "UTF-8", jobUrl)
        }.onFailure {
            finishActiveJob(null, expectedGeneration = generation)
            return
        }

        activeTimeoutJob?.cancel()
        activeTimeoutJob = mainScope.launch {
            delay(RASTER_TIMEOUT_MS)
            if (activeGeneration == generation && activeJob === next && activeJobUrl == jobUrl) {
                runCatching { webView?.stopLoading() }
                finishActiveJob(null, expectedGeneration = generation)
            }
        }
    }

    private fun scheduleBitmapCapture(view: WebView, generation: Long, expectedUrl: String?) {
        val job = activeJob ?: return
        if (generation != activeGeneration || expectedUrl == null || expectedUrl != activeJobUrl) return

        activeCaptureJob?.cancel()
        activeCaptureJob = mainScope.launch {
            val visualCommitted = CompletableDeferred<Unit>()
            runCatching {
                view.postVisualStateCallback(
                    generation,
                    object : WebView.VisualStateCallback() {
                        override fun onComplete(requestId: Long) {
                            visualCommitted.complete(Unit)
                        }
                    },
                )
            }.onFailure {
                visualCommitted.complete(Unit)
            }
            withTimeoutOrNull(260L) { visualCommitted.await() }
            delay(45L)
            if (
                generation != activeGeneration ||
                activeJob !== job ||
                expectedUrl != activeJobUrl ||
                view !== webView
            ) {
                return@launch
            }

            var unownedBitmap: Bitmap? = null
            try {
                val first = drawWebViewToBitmap(view, job.widthPx, job.heightPx)
                unownedBitmap = first
                val firstVisible = first != null &&
                    first.width == job.widthPx &&
                    first.height == job.heightPx &&
                    hasVisiblePixelsAsync(first)

                val candidate: Bitmap? = if (firstVisible) {
                    first
                } else {
                    first?.takeIf { !it.isRecycled }?.recycle()
                    unownedBitmap = null
                    delay(150L)
                    if (
                        generation != activeGeneration ||
                        activeJob !== job ||
                        expectedUrl != activeJobUrl ||
                        view !== webView
                    ) {
                        return@launch
                    }
                    val retry = drawWebViewToBitmap(view, job.widthPx, job.heightPx)
                    unownedBitmap = retry
                    val retryVisible = retry != null &&
                        retry.width == job.widthPx &&
                        retry.height == job.heightPx &&
                        hasVisiblePixelsAsync(retry)
                    if (retryVisible) retry else null
                }

                if (candidate == null) {
                    unownedBitmap?.takeIf { !it.isRecycled }?.recycle()
                    unownedBitmap = null
                    finishActiveJob(null, expectedGeneration = generation)
                    return@launch
                }

                if (
                    generation != activeGeneration ||
                    activeJob !== job ||
                    expectedUrl != activeJobUrl ||
                    view !== webView ||
                    candidate.isRecycled ||
                    candidate.width != job.widthPx ||
                    candidate.height != job.heightPx ||
                    job.waiters.none { !it.isCancelled }
                ) {
                    candidate.takeIf { !it.isRecycled }?.recycle()
                    unownedBitmap = null
                    if (generation == activeGeneration && activeJob === job) {
                        finishActiveJob(null, expectedGeneration = generation)
                    }
                    return@launch
                }

                // Ownership transfers to the immutable ImageBitmap cached in LRU; never recycle it afterward.
                unownedBitmap = null
                val imageBitmap = candidate.asImageBitmap()
                OrbitDiagramBitmapCache.putMemory(job.bitmapKey, imageBitmap, candidate.byteCount)
                val appCtx = job.appContext
                val key = job.bitmapKey
                ioScope.launch {
                    OrbitDiagramBitmapCache.putToDisk(appCtx, key, candidate)
                }
                finishActiveJob(imageBitmap, expectedGeneration = generation)
            } catch (ce: CancellationException) {
                unownedBitmap?.takeIf { !it.isRecycled }?.recycle()
                unownedBitmap = null
                throw ce
            }
        }
    }

    private fun drawWebViewToBitmap(view: WebView, targetW: Int, targetH: Int): Bitmap? =
        runCatching {
            val w = targetW.takeIf { it > 0 } ?: view.width
            val h = targetH.takeIf { it > 0 } ?: view.height
            if (w <= 0 || h <= 0) return@runCatching null
            if (view.width != w || view.height != h) {
                val wSpec = View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY)
                val hSpec = View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY)
                view.measure(wSpec, hSpec)
                view.layout(0, 0, w, h)
            }
            val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            val canvas = AndroidCanvas(bitmap)
            view.draw(canvas)
            bitmap
        }.getOrNull()

    private suspend fun hasVisiblePixelsAsync(bitmap: Bitmap): Boolean =
        withContext(Dispatchers.Default) {
            if (bitmap.isRecycled) return@withContext false
            val w = bitmap.width
            val h = bitmap.height
            if (w <= 0 || h <= 0) return@withContext false
            val stepsX = 24.coerceAtMost(w)
            val stepsY = 24.coerceAtMost(h)
            val rowBuffer = IntArray(w)
            for (iy in 0 until stepsY) {
                if (bitmap.isRecycled) return@withContext false
                val y = ((iy + 0.5f) * h / stepsY).toInt().coerceIn(0, h - 1)
                bitmap.getPixels(rowBuffer, 0, w, 0, y, w, 1)
                for (ix in 0 until stepsX) {
                    val x = ((ix + 0.5f) * w / stepsX).toInt().coerceIn(0, w - 1)
                    if ((rowBuffer[x] ushr 24) != 0) {
                        return@withContext true
                    }
                }
            }
            false
        }

    private fun finishActiveJob(result: ImageBitmap?, expectedGeneration: Long? = null) {
        if (expectedGeneration != null && expectedGeneration != activeGeneration) return
        activeGeneration += 1L
        activeJobUrl = null
        activeTimeoutJob?.cancel()
        activeTimeoutJob = null
        activeCaptureJob?.cancel()
        activeCaptureJob = null
        val finished = activeJob
        activeJob = null
        finished?.waiters?.forEach { waiter ->
            if (!waiter.isCancelled) {
                waiter.complete(result)
            }
        }
        pumpNextIfIdle()
    }
}

private fun buildDiagramHtml(svg: String, fgHex: String, zoomable: Boolean): String {
    val viewport = if (zoomable) {
        """<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">"""
    } else {
        """<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">"""
    }
    return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        $viewport
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: transparent;
            color: $fgHex;
            font-family: sans-serif;
            overflow: ${if (zoomable) "auto" else "hidden"};
          }
          .wrap {
            width: 100%;
            height: 100%;
            display: flex;
            align-items: center;
            justify-content: center;
            box-sizing: border-box;
            padding: ${if (zoomable) "16px" else "8px"};
          }
          svg {
            display: block;
            max-width: 100%;
            max-height: 100%;
            width: auto;
            height: auto;
          }
        </style>
        </head>
        <body><div class="wrap">$svg</div></body>
        </html>
    """.trimIndent()
}

private fun buildMathLightboxHtml(mathMl: String, tex: String, fgHex: String): String {
    val safeContent = if (mathMl.isNotBlank()) {
        mathMl
    } else {
        val escaped = tex
            .replace("&", "&amp;")
            .replace("<", "&lt;")
            .replace(">", "&gt;")
        "<pre class=\"tex-fallback\">$escaped</pre>"
    }
    return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: transparent;
            color: $fgHex;
            font-family: serif;
          }
          .wrap {
            width: 100%;
            min-height: 100%;
            display: flex;
            align-items: center;
            justify-content: center;
            box-sizing: border-box;
            padding: 24px 20px;
          }
          math {
            font-size: 24px;
            line-height: 1.5;
          }
          .tex-fallback {
            font-family: monospace;
            font-size: 16px;
            line-height: 1.6;
            white-space: pre-wrap;
            word-break: break-word;
            margin: 0;
          }
        </style>
        </head>
        <body><div class="wrap">$safeContent</div></body>
        </html>
    """.trimIndent()
}

/**
 * Sole hardened static `WebView` host, strictly reserved for fullscreen [OrbitMediaLightboxDialog]
 * inspection (`H-18`). NEVER mount this inside scrollable Stage `LazyColumn` cells!
 */
@SuppressLint("ClickableViewAccessibility")
@Composable
private fun HtmlStaticWebCanvas(
    htmlTag: String,
    zoomable: Boolean,
    modifier: Modifier = Modifier,
    onRendererGone: (() -> Unit)? = null,
) {
    val latestOnRendererGone by rememberUpdatedState(onRendererGone)
    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            val docUrl = "${SYNTHETIC_DIAGRAM_ORIGIN}lightbox/${htmlTag.hashCode().toUInt()}/"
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
                webViewClient = buildHardenedStaticWebViewClient(
                    onRendererGone = { broken ->
                        runCatching {
                            broken.stopLoading()
                            (broken.parent as? ViewGroup)?.removeView(broken)
                            broken.removeAllViews()
                            broken.destroy()
                        }
                        latestOnRendererGone?.invoke()
                        true
                    },
                )
                settings.setSupportZoom(zoomable)
                settings.builtInZoomControls = zoomable
                settings.displayZoomControls = false
                settings.loadWithOverviewMode = zoomable
                settings.useWideViewPort = zoomable
                isVerticalScrollBarEnabled = zoomable
                isHorizontalScrollBarEnabled = zoomable
                if (!zoomable) {
                    isClickable = false
                    isFocusable = false
                    isFocusableInTouchMode = false
                    setOnTouchListener { _, _ -> false }
                }
                tag = htmlTag
                loadDataWithBaseURL(docUrl, htmlTag, "text/html", "UTF-8", docUrl)
            }
        },
        update = { web ->
            if (web.tag != htmlTag) {
                val docUrl = "${SYNTHETIC_DIAGRAM_ORIGIN}lightbox/${htmlTag.hashCode().toUInt()}/"
                web.tag = htmlTag
                web.loadDataWithBaseURL(docUrl, htmlTag, "text/html", "UTF-8", docUrl)
            }
        },
        onRelease = { web ->
            runCatching {
                web.stopLoading()
                web.loadUrl("about:blank")
                web.removeAllViews()
                web.destroy()
            }
        },
    )
}

@Composable
internal fun DiagramBlockSurface(
    kind: FfiDiagramKind,
    block: FfiRichBlock.CodeBlock,
    modifier: Modifier = Modifier,
    isStreaming: Boolean = false,
    enableSelection: Boolean = true,
    stateKey: Any = Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val density = LocalDensity.current
    val haptics = LocalHapticFeedback.current
    val renderer = LocalDiagramRenderer.current
    val fgHex = remember(colors.fgPrimary) { colors.fgPrimary.toCssHexRgb() }

    val rawCodeKey = if (block.contentHash.trim().length >= 8) "" else block.rawCode
    val cacheKey = remember(kind, colors.isDark, block.contentHash, rawCodeKey) {
        OrbitDiagramCache.buildKey(
            kind = kind,
            isDark = colors.isDark,
            rawCode = block.rawCode,
            contentHash = block.contentHash,
        )
    }
    var retryNonce by remember(cacheKey) { mutableIntStateOf(0) }
    var rendered by remember(stateKey, kind, colors.isDark) {
        mutableStateOf(OrbitDiagramCache.getMemory(cacheKey))
    }
    var renderedForKey by remember(stateKey, kind, colors.isDark) {
        mutableStateOf(if (rendered != null) cacheKey else null)
    }
    var isLoading by remember(stateKey, kind, colors.isDark) {
        mutableStateOf(rendered == null && renderer != null)
    }
    var showCode by remember(stateKey) { mutableStateOf(false) }
    var showLineNumbers by remember(stateKey) { mutableStateOf(false) }
    var showFullscreen by remember(stateKey) { mutableStateOf(false) }
    var copied by remember(stateKey) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    LaunchedEffect(cacheKey, renderer, retryNonce, isStreaming) {
        if (renderer == null) {
            isLoading = false
            return@LaunchedEffect
        }
        val currentRendered = rendered
        if (
            retryNonce == 0 &&
            renderedForKey == cacheKey &&
            currentRendered != null &&
            currentRendered.error == null &&
            !currentRendered.svg.isNullOrBlank()
        ) {
            isLoading = false
            return@LaunchedEffect
        }
        if (retryNonce == 0) {
            OrbitDiagramCache.getMemory(cacheKey)?.let { cached ->
                rendered = cached
                renderedForKey = cacheKey
                isLoading = false
                return@LaunchedEffect
            }
            val diskHit = OrbitDiagramCache.getFromDisk(context, cacheKey, kind, colors.isDark)
            if (diskHit != null) {
                rendered = diskHit
                renderedForKey = cacheKey
                isLoading = false
                return@LaunchedEffect
            }
        }
        val hadGoodSvg = currentRendered != null &&
            currentRendered.error == null &&
            !currentRendered.svg.isNullOrBlank()
        isLoading = true
        if ((hadGoodSvg || isStreaming) && retryNonce == 0) {
            delay(if (isStreaming) 320L else 160L)
        }
        val result = renderer(kind, block.rawCode, colors.isDark)
        if (result != null && result.error == null && !result.svg.isNullOrBlank()) {
            rendered = result
            renderedForKey = cacheKey
            isLoading = false
            OrbitDiagramCache.putMemory(cacheKey, result)
            if (!isStreaming) {
                OrbitDiagramCache.putToDisk(context, cacheKey, result)
            }
        } else if (isStreaming && hadGoodSvg) {
            // Preserve the last good preview while streaming incomplete diagram source.
            isLoading = false
        } else {
            rendered = result
            renderedForKey = cacheKey
            isLoading = false
        }
    }

    val (baseTitle, headerIconRes) = when (kind) {
        FfiDiagramKind.MERMAID -> "Mermaid" to OrbitLucideIcons.Workflow
        FfiDiagramKind.GRAPHVIZ -> "Graphviz" to OrbitLucideIcons.GitFork
        FfiDiagramKind.SVG -> "SVG" to OrbitLucideIcons.Image
    }
    val headerTitle = rendered?.diagramTypeLabel
        ?.takeIf { it.isNotBlank() && it != baseTitle }
        ?.let { "$baseTitle · $it" }
        ?: baseTitle
    val svg = rendered?.svg?.takeIf { rendered?.error == null && it.isNotBlank() }
    val errorMsg = rendered?.error?.takeIf { it.isNotBlank() }
    val showingCodeBody = showCode || (svg == null && !isLoading)
    val lineCount = remember(block.lines.size, block.rawCode) { countCodeLines(block) }
    val showLineToggle = showingCodeBody && lineCount > 1

    val previewTabLabel = stringResource(R.string.stage_w1_diagram_tab_preview)
    val codeTabLabel = stringResource(R.string.stage_w1_diagram_tab_code)
    val expandLabel = stringResource(R.string.stage_w1_math_expand)
    val copyLabel = stringResource(if (copied) R.string.nav_copied else R.string.nav_copy)
    val toggleLinesLabel = stringResource(R.string.stage_w1_code_toggle_line_numbers)
    val loadingLabel = stringResource(R.string.w2_settings_loading)

    val shape = RoundedCornerShape(OrbitRadius.lg)
    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.code, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape),
    ) {
        DisableSelection {
            BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
                val stackedTabs = svg != null && (
                    density.fontScale >= 1.35f ||
                        (showLineToggle && maxWidth < 368.dp) ||
                        maxWidth < 300.dp
                    )
                Column(modifier = Modifier.fillMaxWidth()) {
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
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            OrbitLucideIcon(
                                iconRes = headerIconRes,
                                contentDescription = null,
                                tint = colors.fgSecondary,
                                size = 14.dp,
                            )
                            Text(
                                text = headerTitle,
                                style = typography.metaMedium,
                                color = colors.fgSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }

                        Row(verticalAlignment = Alignment.CenterVertically) {
                            if (svg != null && !stackedTabs) {
                                Row(
                                    modifier = Modifier
                                        .selectableGroup()
                                        .padding(end = OrbitSpacing.xs),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    DiagramModeTab(
                                        label = previewTabLabel,
                                        active = !showCode,
                                        isStart = true,
                                        onClick = { showCode = false },
                                    )
                                    DiagramModeTab(
                                        label = codeTabLabel,
                                        active = showCode,
                                        isStart = false,
                                        onClick = { showCode = true },
                                    )
                                }
                            }
                            if (showLineToggle) {
                                OrbitBlockHeaderIconButton(
                                    contentDescription = toggleLinesLabel,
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
                            if (svg != null) {
                                OrbitBlockHeaderIconButton(
                                    contentDescription = expandLabel,
                                    onClick = {
                                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                        showFullscreen = true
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
                                    cm?.setPrimaryClip(ClipData.newPlainText("Diagram source", block.rawCode))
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

                    if (svg != null && stackedTabs) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(start = OrbitSpacing.md, end = OrbitSpacing.md, bottom = OrbitSpacing.xs)
                                .selectableGroup(),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            DiagramModeTab(
                                label = previewTabLabel,
                                active = !showCode,
                                isStart = true,
                                onClick = { showCode = false },
                            )
                            DiagramModeTab(
                                label = codeTabLabel,
                                active = showCode,
                                isStart = false,
                                onClick = { showCode = true },
                            )
                        }
                    }
                }
            }
        }
        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

        val currentRendered = rendered
        if (!showCode && svg != null && currentRendered != null) {
            val aspectRatio = (currentRendered.width / currentRendered.height.coerceAtLeast(1f)).coerceIn(0.35f, 3.0f)
            BoxWithConstraints(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(OrbitSpacing.xs),
            ) {
                val targetHeight = (maxWidth / aspectRatio).coerceIn(130.dp, 400.dp)
                val targetWidthPx = with(density) { maxWidth.toPx().roundToInt().coerceIn(240, 1440) }
                val targetHeightPx = with(density) { targetHeight.toPx().roundToInt().coerceIn(135, 1080) }
                val ovdlKey = remember(cacheKey, colors.isDark) {
                    "$cacheKey|ovdl|${if (colors.isDark) 1 else 0}"
                }
                var ovdlDisplayList by remember(stateKey, kind, colors.isDark) {
                    mutableStateOf<OrbitDecodedOvdl?>(OrbitOvdlDisplayCache.get(ovdlKey))
                }
                var ovdlForKey by remember(stateKey, kind, colors.isDark) {
                    mutableStateOf(if (ovdlDisplayList != null) ovdlKey else null)
                }
                val bitmapKey = remember(cacheKey, targetWidthPx, targetHeightPx) {
                    OrbitDiagramBitmapCache.buildBitmapKey(cacheKey, targetWidthPx, targetHeightPx)
                }
                var rasterRetryNonce by remember(bitmapKey) { mutableIntStateOf(0) }
                var rasterBitmap by remember(stateKey, kind, colors.isDark) {
                    mutableStateOf(OrbitDiagramBitmapCache.getMemory(bitmapKey))
                }
                var rasterForKey by remember(stateKey, kind, colors.isDark) {
                    mutableStateOf(if (rasterBitmap != null) bitmapKey else null)
                }
                var isRasterizing by remember(stateKey, kind, colors.isDark) {
                    mutableStateOf(ovdlDisplayList == null && rasterBitmap == null)
                }
                var rasterFailed by remember(bitmapKey) {
                    mutableStateOf(false)
                }

                LaunchedEffect(bitmapKey, ovdlKey, svg, colors.isDark, fgHex, rasterRetryNonce) {
                    if (rasterRetryNonce == 0) {
                        OrbitOvdlDisplayCache.get(ovdlKey)?.let { hit ->
                            ovdlDisplayList = hit
                            ovdlForKey = ovdlKey
                            isRasterizing = false
                            rasterFailed = false
                            return@LaunchedEffect
                        }
                    } else {
                        ovdlDisplayList = null
                        ovdlForKey = null
                    }
                    if (!isStreaming || (ovdlDisplayList == null && rasterBitmap == null)) {
                        isRasterizing = true
                    }
                    rasterFailed = false
                    // Fast path (Native v3): Off-main-thread lazy JNI load + Zero-WebView `OVDL` v1 compile.
                    val compiledOvdl = withContext(Dispatchers.Default) {
                        OrbitFastJniBridge.compileSvgToOvdl(svg, colors.isDark)
                    }
                    if (compiledOvdl != null && compiledOvdl.commands.isNotEmpty()) {
                        OrbitOvdlDisplayCache.put(ovdlKey, compiledOvdl)
                        ovdlDisplayList = compiledOvdl
                        ovdlForKey = ovdlKey
                        isRasterizing = false
                        rasterFailed = false
                        return@LaunchedEffect
                    }
                    if (rasterRetryNonce == 0) {
                        OrbitDiagramBitmapCache.getMemory(bitmapKey)?.let { hit ->
                            rasterBitmap = hit
                            rasterForKey = bitmapKey
                            isRasterizing = false
                            rasterFailed = false
                            return@LaunchedEffect
                        }
                    } else {
                        rasterBitmap = null
                        rasterForKey = null
                    }
                    isRasterizing = true
                    rasterFailed = false
                    val bmp = OrbitDiagramOffscreenRasterizer.rasterize(
                        context = context,
                        bitmapKey = bitmapKey,
                        svg = svg,
                        widthPx = targetWidthPx,
                        heightPx = targetHeightPx,
                        isDark = colors.isDark,
                        skipDiskLookup = rasterRetryNonce > 0,
                        fgHex = fgHex,
                    )
                    if (bmp != null) {
                        ovdlDisplayList = null
                        ovdlForKey = null
                        rasterBitmap = bmp
                        rasterForKey = bitmapKey
                        isRasterizing = false
                        rasterFailed = false
                    } else if (isStreaming && ((ovdlDisplayList != null && ovdlForKey != null) || (rasterBitmap != null && rasterForKey != null))) {
                        isRasterizing = false
                    } else {
                        ovdlDisplayList = null
                        ovdlForKey = null
                        rasterBitmap = null
                        rasterForKey = null
                        isRasterizing = false
                        rasterFailed = true
                    }
                }

                val readyOvdl = ovdlDisplayList
                val readyBitmap = rasterBitmap
                when {
                    readyOvdl != null -> {
                        // Pure hardware-accelerated Android Canvas vector replay (`OVDL` v1, 0 WebViews).
                        OrbitOvdlComposeCanvas(
                            displayList = readyOvdl,
                            contentDescriptionText = headerTitle,
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(targetHeight)
                                .clip(RoundedCornerShape(OrbitRadius.md))
                                .clickable(
                                    role = Role.Button,
                                    onClickLabel = expandLabel,
                                ) {
                                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    showFullscreen = true
                                },
                        )
                    }

                    readyBitmap != null -> {
                        // Pure native Compose Image inside LazyColumn — ZERO WebViews in Stage (`H-18`).
                        Image(
                            bitmap = readyBitmap,
                            contentDescription = headerTitle,
                            contentScale = ContentScale.Fit,
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(targetHeight)
                                .clip(RoundedCornerShape(OrbitRadius.md))
                                .clickable(
                                    role = Role.Button,
                                    onClickLabel = expandLabel,
                                ) {
                                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    showFullscreen = true
                                },
                        )
                    }

                    isRasterizing -> {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(targetHeight)
                                .semantics { contentDescription = loadingLabel },
                            contentAlignment = Alignment.Center,
                        ) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(20.dp),
                                strokeWidth = 2.dp,
                                color = colors.primary,
                            )
                        }
                    }

                    rasterFailed -> {
                        DisableSelection {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 112.dp)
                                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.md),
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm, Alignment.CenterVertically),
                            ) {
                                Text(
                                    text = stringResource(R.string.stage_w1_diagram_unavailable),
                                    style = typography.meta,
                                    color = colors.fgSecondary,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Row(
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    FilledTonalButton(
                                        onClick = {
                                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            rasterRetryNonce += 1
                                        },
                                        shape = RoundedCornerShape(OrbitRadius.md),
                                        colors = ButtonDefaults.filledTonalButtonColors(
                                            containerColor = colors.tonalContainer,
                                            contentColor = colors.fgPrimary,
                                        ),
                                        border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
                                        contentPadding = PaddingValues(
                                            horizontal = OrbitSpacing.md,
                                            vertical = OrbitSpacing.xs,
                                        ),
                                        modifier = Modifier
                                            .weight(1f, fill = false)
                                            .heightIn(min = 36.dp)
                                            .minimumInteractiveComponentSize(),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.RotateCw,
                                            contentDescription = null,
                                            tint = colors.fgPrimary,
                                            size = 13.dp,
                                        )
                                        Spacer(modifier = Modifier.width(OrbitSpacing.xs))
                                        Text(
                                            text = stringResource(R.string.stage_w1_diagram_retry),
                                            style = typography.metaMedium,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                    Button(
                                        onClick = {
                                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            showFullscreen = true
                                        },
                                        shape = RoundedCornerShape(OrbitRadius.md),
                                        colors = ButtonDefaults.buttonColors(
                                            containerColor = colors.primary,
                                            contentColor = colors.onPrimary,
                                        ),
                                        contentPadding = PaddingValues(
                                            horizontal = OrbitSpacing.md,
                                            vertical = OrbitSpacing.xs,
                                        ),
                                        modifier = Modifier
                                            .weight(1f, fill = false)
                                            .heightIn(min = 36.dp)
                                            .minimumInteractiveComponentSize(),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.Maximize2,
                                            contentDescription = null,
                                            tint = colors.onPrimary,
                                            size = 13.dp,
                                        )
                                        Spacer(modifier = Modifier.width(OrbitSpacing.xs))
                                        Text(
                                            text = expandLabel,
                                            style = typography.metaMedium,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } else if (isLoading && !showCode) {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(96.dp)
                    .semantics { contentDescription = loadingLabel },
                contentAlignment = Alignment.Center,
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(20.dp),
                    strokeWidth = 2.dp,
                    color = colors.primary,
                )
            }
        } else {
            if (errorMsg != null && !showCode && renderer != null) {
                DisableSelection {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.xs),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = errorMsg.ifBlank { stringResource(R.string.stage_w1_diagram_unavailable) },
                            style = typography.meta,
                            color = colors.fgSecondary,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier
                                .weight(1f)
                                .padding(end = OrbitSpacing.sm),
                        )
                        FilledTonalButton(
                            onClick = {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                retryNonce += 1
                            },
                            shape = RoundedCornerShape(OrbitRadius.md),
                            colors = ButtonDefaults.filledTonalButtonColors(
                                containerColor = colors.tonalContainer,
                                contentColor = colors.fgPrimary,
                            ),
                            border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
                            contentPadding = PaddingValues(
                                horizontal = OrbitSpacing.md,
                                vertical = OrbitSpacing.xs,
                            ),
                            modifier = Modifier
                                .heightIn(min = 36.dp)
                                .minimumInteractiveComponentSize(),
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.RotateCw,
                                contentDescription = null,
                                tint = colors.fgPrimary,
                                size = 13.dp,
                            )
                            Spacer(modifier = Modifier.width(OrbitSpacing.xs))
                            Text(
                                text = stringResource(R.string.stage_w1_diagram_retry),
                                style = typography.metaMedium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                    HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                }
            }
            CodeBlockBody(
                block = block,
                showLineNumbers = showLineNumbers,
                enableSelection = enableSelection,
                isStreaming = isStreaming,
            )
        }
    }

    if (showFullscreen && svg != null) {
        OrbitMediaLightboxDialog(
            content = OrbitMediaLightboxContent.Diagram(
                title = headerTitle,
                svg = svg,
                rawCode = block.rawCode,
            ),
            onDismiss = { showFullscreen = false },
        )
    }
}

/**
 * Unified fullscreen lightbox payload for both Diagrams and complex LaTeX / MathML formulas (`H-18`).
 */
@Immutable
internal sealed interface OrbitMediaLightboxContent {
    val title: String
    val copyLabel: String
    val copySource: String

    @Immutable
    data class Diagram(
        override val title: String,
        val svg: String,
        val rawCode: String,
    ) : OrbitMediaLightboxContent {
        override val copyLabel: String get() = "Diagram source"
        override val copySource: String get() = rawCode
    }

    @Immutable
    data class Math(
        override val title: String,
        val tex: String,
        val mathMl: String,
    ) : OrbitMediaLightboxContent {
        override val copyLabel: String get() = "LaTeX"
        override val copySource: String get() = tex
    }
}

/**
 * Unified fullscreen Diagram & Math lightbox modal (`H-18`).
 * Mounts the sole hardened JS-disabled `WebView` (`HtmlStaticWebCanvas`) ONLY on explicit user tap.
 */
@Composable
internal fun OrbitMediaLightboxDialog(
    content: OrbitMediaLightboxContent,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val fgHex = remember(colors.fgPrimary) { colors.fgPrimary.toCssHexRgb() }
    var copied by remember(content) { mutableStateOf(false) }
    var rendererCrashed by remember(content, fgHex) { mutableStateOf(false) }
    var reloadNonce by remember(content, fgHex) { mutableIntStateOf(0) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val htmlTag = remember(content, fgHex) {
        when (content) {
            is OrbitMediaLightboxContent.Diagram ->
                buildDiagramHtml(svg = content.svg, fgHex = fgHex, zoomable = true)
            is OrbitMediaLightboxContent.Math ->
                buildMathLightboxHtml(mathMl = content.mathMl, tex = content.tex, fgHex = fgHex)
        }
    }

    val mathFooterTex = (content as? OrbitMediaLightboxContent.Math)?.tex?.takeIf { it.isNotBlank() }
    val copyDesc = stringResource(if (copied) R.string.nav_copied else R.string.nav_copy)
    val closeDesc = stringResource(R.string.nav_close)

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(colors.canvas),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .statusBarsPadding()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs, top = OrbitSpacing.xs, bottom = OrbitSpacing.xs),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = content.title,
                    style = typography.subheadSemiBold,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier
                        .weight(1f)
                        .padding(end = OrbitSpacing.sm),
                )
                if (content.copySource.isNotBlank()) {
                    OrbitBlockHeaderIconButton(
                        contentDescription = copyDesc,
                        visualSize = 36.dp,
                        onClick = {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                            cm?.setPrimaryClip(ClipData.newPlainText(content.copyLabel, content.copySource))
                            copied = true
                        },
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = null,
                            tint = if (copied) colors.directAdded else colors.fgSecondary,
                            size = 17.dp,
                        )
                    }
                }
                OrbitBlockHeaderIconButton(
                    contentDescription = closeDesc,
                    active = true,
                    visualSize = 36.dp,
                    onClick = onDismiss,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = null,
                        tint = colors.fgPrimary,
                        size = 18.dp,
                    )
                }
            }
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            if (rendererCrashed) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f)
                        .then(if (mathFooterTex == null) Modifier.navigationBarsPadding() else Modifier)
                        .padding(OrbitSpacing.lg),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md, Alignment.CenterVertically),
                ) {
                    Text(
                        text = stringResource(R.string.stage_w1_diagram_unavailable),
                        style = typography.subhead,
                        color = colors.fgSecondary,
                    )
                    FilledTonalButton(
                        onClick = {
                            rendererCrashed = false
                            reloadNonce += 1
                        },
                        shape = RoundedCornerShape(OrbitRadius.md),
                        colors = ButtonDefaults.filledTonalButtonColors(
                            containerColor = colors.tonalContainer,
                            contentColor = colors.fgPrimary,
                        ),
                        border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
                        modifier = Modifier
                            .heightIn(min = 40.dp)
                            .minimumInteractiveComponentSize(),
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.RotateCw,
                            contentDescription = null,
                            tint = colors.fgPrimary,
                            size = 14.dp,
                        )
                        Spacer(modifier = Modifier.width(OrbitSpacing.xs))
                        Text(
                            text = stringResource(R.string.stage_w1_diagram_retry),
                            style = typography.subheadMedium,
                        )
                    }
                }
            } else {
                key(reloadNonce) {
                    HtmlStaticWebCanvas(
                        htmlTag = htmlTag,
                        zoomable = true,
                        onRendererGone = { rendererCrashed = true },
                        modifier = Modifier
                            .fillMaxWidth()
                            .weight(1f)
                            .then(if (mathFooterTex == null) Modifier.navigationBarsPadding() else Modifier),
                    )
                }
            }

            if (mathFooterTex != null) {
                val mathFooterHScroll = rememberScrollState()
                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                SelectionContainer {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .navigationBarsPadding()
                            .background(colors.code)
                            .heightIn(max = 140.dp)
                            .verticalScroll(rememberScrollState())
                            .orbitHorizontalScrollDrawerArbitration(mathFooterHScroll)
                            .horizontalScroll(mathFooterHScroll)
                            .padding(OrbitSpacing.md),
                    ) {
                        Text(
                            text = mathFooterTex.trim(),
                            style = typography.code,
                            color = colors.fgSecondary,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DiagramModeTab(
    label: String,
    active: Boolean,
    isStart: Boolean,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val interactionSource = remember { MutableInteractionSource() }
    val trackShape = if (isStart) {
        RoundedCornerShape(topStart = OrbitRadius.md, bottomStart = OrbitRadius.md)
    } else {
        RoundedCornerShape(topEnd = OrbitRadius.md, bottomEnd = OrbitRadius.md)
    }
    val pillShape = RoundedCornerShape(OrbitRadius.sm)
    Box(
        modifier = Modifier
            .heightIn(min = OrbitSpacing.touchTarget)
            .selectable(
                selected = active,
                interactionSource = interactionSource,
                indication = null,
                role = Role.Tab,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .defaultMinSize(minWidth = OrbitSpacing.touchTarget, minHeight = 32.dp)
                .background(colors.subtleFill, trackShape)
                .padding(
                    start = if (isStart) 2.dp else 1.dp,
                    end = if (isStart) 1.dp else 2.dp,
                    top = 2.dp,
                    bottom = 2.dp,
                ),
            contentAlignment = Alignment.Center,
        ) {
            Box(
                modifier = Modifier
                    .defaultMinSize(minWidth = 45.dp, minHeight = 28.dp)
                    .clip(pillShape)
                    .background(if (active) colors.elevated else Color.Transparent, pillShape)
                    .indication(interactionSource, DiagramTabRipple)
                    .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.xs),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    style = typography.metaMedium,
                    color = if (active) colors.fgPrimary else colors.fgSecondary,
                    maxLines = 1,
                    softWrap = false,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}
