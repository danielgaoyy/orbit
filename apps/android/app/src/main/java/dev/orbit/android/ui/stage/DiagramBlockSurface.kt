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
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import dev.orbit.android.R
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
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

/**
 * Bounded two-tier (in-memory LRU + bounded disk cache under `<cacheDir>/orbit_diagrams/`)
 * SVG diagram render cache (`H-18`) so recycled LazyColumn rows and reopened conversations avoid
 * redundant Rust diagram renderer invocations.
 */
internal object OrbitDiagramCache {
    private const val MAX_MEMORY_ENTRIES = 48
    private const val MAX_DISK_ENTRIES = 48
    private const val MAX_DISK_BYTES = 8L * 1024L * 1024L

    private val lock = Any()
    private val memory = LruCache<String, FfiRenderDiagramView>(MAX_MEMORY_ENTRIES)

    fun buildKey(kind: FfiDiagramKind, isDark: Boolean, rawCode: String): String {
        val digest = MessageDigest.getInstance("SHA-256")
            .digest("${kind.name}|${if (isDark) "dark" else "light"}|$rawCode".toByteArray(Charsets.UTF_8))
        val hex = StringBuilder(digest.size * 2)
        for (b in digest) {
            hex.append(String.format("%02x", b))
        }
        return "${kind.name.lowercase()}_${if (isDark) "d" else "l"}_${hex.substring(0, 24)}"
    }

    fun getMemory(key: String): FfiRenderDiagramView? = synchronized(lock) { memory.get(key) }

    fun putMemory(key: String, view: FfiRenderDiagramView) {
        if (view.svg.isNullOrBlank() || view.error != null) return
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
            svgFile.writeText(svg, Charsets.UTF_8)
            val meta = "${view.width}\n${view.height}\n${view.diagramTypeLabel.orEmpty()}"
            metaFile.writeText(meta, Charsets.UTF_8)
            evictDiskIfNeeded(dir)
        }
    }

    private fun evictDiskIfNeeded(dir: File) {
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
        if (byteCount <= 0) return
        synchronized(lock) {
            memory.put(bitmapKey, CachedBitmapEntry(image = image, byteCount = byteCount))
        }
    }

    fun clearMemory() {
        synchronized(lock) {
            memory.evictAll()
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
            val tmp = File(dir, "$bitmapKey.png.tmp")
            val compressed = FileOutputStream(tmp).use { out ->
                bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
            }
            if (compressed && tmp.length() > 0L) {
                if (target.exists()) target.delete()
                if (!tmp.renameTo(target)) {
                    tmp.copyTo(target, overwrite = true)
                    tmp.delete()
                }
                evictDiskIfNeeded(dir)
            } else {
                tmp.delete()
            }
        }
    }

    private fun evictDiskIfNeeded(dir: File) {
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
    onMainFrameError: ((WebView) -> Unit)? = null,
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
        if (view != null && url != "about:blank") {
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
            onMainFrameError?.invoke(view)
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
 * - Attached transiently behind the Activity root content view (`alpha = 0.01f`, zero touch/focus/a11y)
 *   only while jobs are actively rasterizing, and immediately detached with `MutableContextWrapper`
 *   reset to `applicationContext` when idle so zero Activity references leak.
 * - Serializes and deduplicates concurrent rasterization requests into `OrbitDiagramBitmapCache`.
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
        val isDark: Boolean,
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
    private var activeTimeoutJob: Job? = null
    private var activeCaptureJob: Job? = null

    suspend fun rasterize(
        context: Context,
        bitmapKey: String,
        svg: String,
        widthPx: Int,
        heightPx: Int,
        isDark: Boolean,
        skipDiskLookup: Boolean = false,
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
            val queued = queue.firstOrNull { it.bitmapKey == bitmapKey }
            if (queued != null) {
                queued.waiters.add(waiter)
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
                    isDark = isDark,
                    waiters = mutableListOf(waiter),
                ),
            )
            pumpNextIfIdle()
        }

        return try {
            waiter.await()
        } catch (ce: CancellationException) {
            throw ce
        }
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
                    onMainFrameFinished = { view, _ ->
                        scheduleBitmapCapture(view, activeGeneration)
                    },
                    onMainFrameError = {
                        finishActiveJob(null)
                    },
                    onRendererGone = { broken ->
                        destroyWebViewInstance(broken)
                        finishActiveJob(null)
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

    private fun detachHostContainerIfIdle() {
        if (activeJob != null || queue.isNotEmpty()) return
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

    private fun pumpNextIfIdle() {
        if (activeJob != null) return
        val next = queue.removeFirstOrNull()
        if (next == null) {
            detachHostContainerIfIdle()
            return
        }
        OrbitDiagramBitmapCache.getMemory(next.bitmapKey)?.let { hit ->
            next.waiters.forEach { it.complete(hit) }
            pumpNextIfIdle()
            return
        }

        activeJob = next
        activeGeneration += 1L
        val generation = activeGeneration

        val wv = ensureAttachedWebView(next)
        if (wv == null) {
            finishActiveJob(null)
            return
        }

        val html = buildDiagramHtml(svg = next.svg, isDark = next.isDark, zoomable = false)
        runCatching {
            wv.stopLoading()
            wv.loadDataWithBaseURL(null, html, "text/html", "UTF-8", null)
        }.onFailure {
            finishActiveJob(null)
            return
        }

        activeTimeoutJob?.cancel()
        activeTimeoutJob = mainScope.launch {
            delay(RASTER_TIMEOUT_MS)
            if (activeGeneration == generation && activeJob === next) {
                runCatching { webView?.stopLoading() }
                finishActiveJob(null)
            }
        }
    }

    private fun scheduleBitmapCapture(view: WebView, generation: Long) {
        val job = activeJob ?: return
        if (generation != activeGeneration) return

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
            if (generation != activeGeneration || activeJob !== job) return@launch

            var captured = drawWebViewToBitmap(view, job.widthPx, job.heightPx)
            if (captured != null && !hasVisiblePixels(captured)) {
                captured.recycle()
                delay(150L)
                if (generation != activeGeneration || activeJob !== job) return@launch
                captured = drawWebViewToBitmap(view, job.widthPx, job.heightPx)
            }

            if (captured == null || !hasVisiblePixels(captured)) {
                captured?.recycle()
                finishActiveJob(null)
                return@launch
            }

            val imageBitmap = captured.asImageBitmap()
            OrbitDiagramBitmapCache.putMemory(job.bitmapKey, imageBitmap, captured.byteCount)
            val appCtx = job.appContext
            val key = job.bitmapKey
            val bitmapForDisk = captured
            ioScope.launch {
                OrbitDiagramBitmapCache.putToDisk(appCtx, key, bitmapForDisk)
            }
            finishActiveJob(imageBitmap)
        }
    }

    private fun drawWebViewToBitmap(view: WebView, fallbackW: Int, fallbackH: Int): Bitmap? =
        runCatching {
            val w = view.width.takeIf { it > 0 } ?: fallbackW
            val h = view.height.takeIf { it > 0 } ?: fallbackH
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

    private fun hasVisiblePixels(bitmap: Bitmap): Boolean {
        val w = bitmap.width
        val h = bitmap.height
        if (w <= 0 || h <= 0) return false
        val stepsX = 24.coerceAtMost(w)
        val stepsY = 24.coerceAtMost(h)
        for (iy in 0 until stepsY) {
            val y = ((iy + 0.5f) * h / stepsY).toInt().coerceIn(0, h - 1)
            for (ix in 0 until stepsX) {
                val x = ((ix + 0.5f) * w / stepsX).toInt().coerceIn(0, w - 1)
                if ((bitmap.getPixel(x, y) ushr 24) != 0) {
                    return true
                }
            }
        }
        return false
    }

    private fun finishActiveJob(result: ImageBitmap?) {
        activeTimeoutJob?.cancel()
        activeTimeoutJob = null
        activeCaptureJob?.cancel()
        activeCaptureJob = null
        val finished = activeJob
        activeJob = null
        finished?.waiters?.forEach { it.complete(result) }
        pumpNextIfIdle()
    }
}

private fun buildDiagramHtml(svg: String, isDark: Boolean, zoomable: Boolean): String {
    val fgHex = if (isDark) "#F4F4F5" else "#18181B"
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

private fun buildMathLightboxHtml(mathMl: String, tex: String, isDark: Boolean): String {
    val fgHex = if (isDark) "#ECEFF4" else "#17181E"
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
                webViewClient = buildHardenedStaticWebViewClient()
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

@Composable
internal fun DiagramBlockSurface(
    kind: FfiDiagramKind,
    block: FfiRichBlock.CodeBlock,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val density = LocalDensity.current
    val haptics = LocalHapticFeedback.current
    val renderer = LocalDiagramRenderer.current

    val cacheKey = remember(kind, block.rawCode, colors.isDark) {
        OrbitDiagramCache.buildKey(kind, colors.isDark, block.rawCode)
    }
    var retryNonce by remember(cacheKey) { mutableIntStateOf(0) }
    var rendered by remember(cacheKey) {
        mutableStateOf(OrbitDiagramCache.getMemory(cacheKey))
    }
    var isLoading by remember(cacheKey) {
        mutableStateOf(rendered == null && renderer != null)
    }
    var showCode by remember(block.rawCode) { mutableStateOf(false) }
    var showFullscreen by remember { mutableStateOf(false) }
    var copied by remember(block.rawCode) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    LaunchedEffect(cacheKey, renderer, retryNonce) {
        if (renderer == null) {
            isLoading = false
            return@LaunchedEffect
        }
        if (retryNonce == 0) {
            OrbitDiagramCache.getMemory(cacheKey)?.let { cached ->
                rendered = cached
                isLoading = false
                return@LaunchedEffect
            }
            val diskHit = OrbitDiagramCache.getFromDisk(context, cacheKey, kind, colors.isDark)
            if (diskHit != null) {
                rendered = diskHit
                isLoading = false
                return@LaunchedEffect
            }
        }
        val hadRendered = rendered != null
        isLoading = true
        if (hadRendered && retryNonce == 0) {
            delay(160L)
        }
        val result = renderer(kind, block.rawCode, colors.isDark)
        rendered = result
        isLoading = false
        if (result != null && result.error == null && !result.svg.isNullOrBlank()) {
            OrbitDiagramCache.putMemory(cacheKey, result)
            OrbitDiagramCache.putToDisk(context, cacheKey, result)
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

    val shape = RoundedCornerShape(12.dp)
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
                .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs, top = 6.dp, bottom = 6.dp),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Row(
                modifier = Modifier.weight(1f),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                OrbitLucideIcon(
                    iconRes = headerIconRes,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 14.dp,
                )
                Text(
                    text = headerTitle,
                    style = typography.metaMedium,
                    color = colors.fgMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                if (svg != null) {
                    Row(
                        modifier = Modifier
                            .clip(RoundedCornerShape(7.dp))
                            .background(colors.subtleFill)
                            .padding(2.dp),
                        horizontalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        DiagramModeTab(
                            label = stringResource(R.string.stage_w1_diagram_tab_preview),
                            active = !showCode,
                        ) { showCode = false }
                        DiagramModeTab(
                            label = stringResource(R.string.stage_w1_diagram_tab_code),
                            active = showCode,
                        ) { showCode = true }
                    }

                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                showFullscreen = true
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Maximize2,
                            contentDescription = stringResource(R.string.stage_w1_math_expand),
                            tint = colors.fgMuted,
                            size = 14.dp,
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
                            cm?.setPrimaryClip(ClipData.newPlainText("Diagram source", block.rawCode))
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

        val currentRendered = rendered
        if (!showCode && svg != null && currentRendered != null) {
            val aspectRatio = (currentRendered.width / currentRendered.height.coerceAtLeast(1f)).coerceIn(0.35f, 3.0f)
            BoxWithConstraints(
                modifier = Modifier
                    .fillMaxWidth()
                    .clickable {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        showFullscreen = true
                    }
                    .padding(OrbitSpacing.xs),
            ) {
                val targetHeight = (maxWidth / aspectRatio).coerceIn(130.dp, 400.dp)
                val targetWidthPx = with(density) { maxWidth.toPx().roundToInt().coerceIn(240, 1440) }
                val targetHeightPx = with(density) { targetHeight.toPx().roundToInt().coerceIn(135, 1080) }
                val bitmapKey = remember(cacheKey, targetWidthPx, targetHeightPx) {
                    OrbitDiagramBitmapCache.buildBitmapKey(cacheKey, targetWidthPx, targetHeightPx)
                }
                var rasterRetryNonce by remember(bitmapKey) { mutableIntStateOf(0) }
                var rasterBitmap by remember(bitmapKey) {
                    mutableStateOf(OrbitDiagramBitmapCache.getMemory(bitmapKey))
                }
                var isRasterizing by remember(bitmapKey) {
                    mutableStateOf(rasterBitmap == null)
                }
                var rasterFailed by remember(bitmapKey) {
                    mutableStateOf(false)
                }

                LaunchedEffect(bitmapKey, svg, colors.isDark, rasterRetryNonce) {
                    if (rasterRetryNonce == 0) {
                        OrbitDiagramBitmapCache.getMemory(bitmapKey)?.let { hit ->
                            rasterBitmap = hit
                            isRasterizing = false
                            rasterFailed = false
                            return@LaunchedEffect
                        }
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
                    )
                    rasterBitmap = bmp
                    isRasterizing = false
                    rasterFailed = bmp == null
                }

                val readyBitmap = rasterBitmap
                when {
                    readyBitmap != null -> {
                        // Pure native Compose Image inside LazyColumn — ZERO WebViews in Stage (`H-18`).
                        Image(
                            bitmap = readyBitmap,
                            contentDescription = headerTitle,
                            contentScale = ContentScale.Fit,
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(targetHeight),
                        )
                    }

                    isRasterizing -> {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(targetHeight),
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
                                color = colors.fgMuted,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Row(
                                    modifier = Modifier
                                        .clip(RoundedCornerShape(7.dp))
                                        .background(colors.subtleFill)
                                        .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(7.dp))
                                        .clickable {
                                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            rasterRetryNonce += 1
                                        }
                                        .padding(horizontal = OrbitSpacing.sm, vertical = 5.dp),
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.RotateCw,
                                        contentDescription = null,
                                        tint = colors.fgSecondary,
                                        size = 12.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.stage_w1_diagram_retry),
                                        style = typography.metaMedium,
                                        color = colors.fgSecondary,
                                    )
                                }
                                Row(
                                    modifier = Modifier
                                        .clip(RoundedCornerShape(7.dp))
                                        .background(colors.primary)
                                        .clickable {
                                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                            showFullscreen = true
                                        }
                                        .padding(horizontal = OrbitSpacing.sm, vertical = 5.dp),
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Maximize2,
                                        contentDescription = null,
                                        tint = colors.onPrimary,
                                        size = 12.dp,
                                    )
                                    Text(
                                        text = stringResource(R.string.stage_w1_math_expand),
                                        style = typography.metaMedium,
                                        color = colors.onPrimary,
                                    )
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
                    .height(96.dp),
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
                        color = colors.fgMuted,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier
                            .weight(1f)
                            .padding(end = OrbitSpacing.sm),
                    )
                    Row(
                        modifier = Modifier
                            .clip(RoundedCornerShape(7.dp))
                            .background(colors.subtleFill)
                            .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(7.dp))
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                retryNonce += 1
                            }
                            .padding(horizontal = OrbitSpacing.sm, vertical = 4.dp),
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.RotateCw,
                            contentDescription = null,
                            tint = colors.fgSecondary,
                            size = 12.dp,
                        )
                        Text(
                            text = stringResource(R.string.stage_w1_diagram_retry),
                            style = typography.metaMedium,
                            color = colors.fgSecondary,
                        )
                    }
                }
            }
            CodeBlockSurface(block = block, modifier = Modifier.padding(OrbitSpacing.xs))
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
    var copied by remember(content) { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500L)
            copied = false
        }
    }

    val htmlTag = remember(content, colors.isDark) {
        when (content) {
            is OrbitMediaLightboxContent.Diagram ->
                buildDiagramHtml(svg = content.svg, isDark = colors.isDark, zoomable = true)
            is OrbitMediaLightboxContent.Math ->
                buildMathLightboxHtml(mathMl = content.mathMl, tex = content.tex, isDark = colors.isDark)
        }
    }

    val mathFooterTex = (content as? OrbitMediaLightboxContent.Math)?.tex?.takeIf { it.isNotBlank() }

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
                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.xs),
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
                    Box(
                        modifier = Modifier
                            .size(OrbitSpacing.touchTarget)
                            .clip(CircleShape)
                            .clickable {
                                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                cm?.setPrimaryClip(ClipData.newPlainText(content.copyLabel, content.copySource))
                                copied = true
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = if (copied) OrbitLucideIcons.Check else OrbitLucideIcons.Copy,
                            contentDescription = stringResource(R.string.nav_copy),
                            tint = if (copied) colors.directAdded else colors.fgSecondary,
                            size = 17.dp,
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .size(OrbitSpacing.touchTarget)
                        .clip(CircleShape)
                        .clickable(onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .clip(CircleShape)
                            .background(colors.subtleFill),
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.X,
                            contentDescription = stringResource(R.string.nav_close),
                            tint = colors.fgPrimary,
                            size = 18.dp,
                        )
                    }
                }
            }
            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            HtmlStaticWebCanvas(
                htmlTag = htmlTag,
                zoomable = true,
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .then(if (mathFooterTex == null) Modifier.navigationBarsPadding() else Modifier),
            )

            if (mathFooterTex != null) {
                HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                SelectionContainer {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .navigationBarsPadding()
                            .background(colors.code)
                            .heightIn(max = 140.dp)
                            .verticalScroll(rememberScrollState())
                            .horizontalScroll(rememberScrollState())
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

/**
 * Convenience entry point for Math fullscreen inspection delegating to unified
 * [OrbitMediaLightboxDialog] (`H-18`).
 */
@Composable
internal fun OrbitMathLightboxDialog(
    tex: String,
    mathMl: String,
    onDismiss: () -> Unit,
) {
    OrbitMediaLightboxDialog(
        content = OrbitMediaLightboxContent.Math(
            title = stringResource(R.string.stage_w1_math_label),
            tex = tex,
            mathMl = mathMl,
        ),
        onDismiss = onDismiss,
    )
}

@Composable
private fun DiagramModeTab(
    label: String,
    active: Boolean,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val bg = if (active) colors.elevated else colors.subtleFill
    Box(
        modifier = Modifier
            .clip(RoundedCornerShape(5.dp))
            .background(bg)
            .clickable(onClick = onClick)
            .padding(horizontal = 7.dp, vertical = 3.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = label,
            style = typography.metaMedium,
            color = if (active) colors.fgPrimary else colors.fgMuted,
        )
    }
}
