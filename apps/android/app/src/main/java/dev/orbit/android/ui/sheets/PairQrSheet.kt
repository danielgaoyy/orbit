package dev.orbit.android.ui.sheets

import android.Manifest
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.SystemClock
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ContentPaste
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import dev.orbit.android.R
import dev.orbit.android.notifications.OrbitDeepLinkAction
import dev.orbit.android.notifications.OrbitPushRouter
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import java.util.EnumMap
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

private const val QR_DECODE_THROTTLE_MS = 200L
private val OrbitClipboardPairUriPattern = Regex("(orbit://pair[^\\s\"'<>]+)", RegexOption.IGNORE_CASE)
private val OrbitManualPairUriPattern = Regex("(orbit://(?:pair|sync-login)[^\\s\"'<>]+)", RegexOption.IGNORE_CASE)

private fun isValidOrbitPairingUri(raw: String, allowDeviceLink: Boolean = true): Boolean {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return false
    val action = OrbitPushRouter.parseDeepLink(trimmed)
    val prefix = when (action) {
        is OrbitDeepLinkAction.PairHost -> "orbit://pair"
        is OrbitDeepLinkAction.ImportDeviceLink -> if (allowDeviceLink) "orbit://sync-login" else return false
        else -> return false
    }
    if (!trimmed.lowercase(Locale.ROOT).startsWith(prefix)) return false
    val payload = trimmed.substring(prefix.length).trimStart('/', '?', '#')
    return payload.isNotEmpty()
}

private fun readClipboardPlainText(context: Context): String? {
    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return null
    if (!cm.hasPrimaryClip()) return null
    val desc = cm.primaryClipDescription ?: return null
    val isText = desc.hasMimeType(ClipDescription.MIMETYPE_TEXT_PLAIN) ||
        desc.hasMimeType(ClipDescription.MIMETYPE_TEXT_HTML)
    if (!isText) return null
    return cm.primaryClip
        ?.takeIf { it.itemCount > 0 }
        ?.getItemAt(0)
        ?.coerceToText(context)
        ?.toString()
        ?.trim()
        ?.takeIf { it.isNotEmpty() }
}

private fun extractOrbitPairUriFromClipboard(context: Context): String? {
    val raw = readClipboardPlainText(context) ?: return null
    val matched = OrbitClipboardPairUriPattern.find(raw)?.value?.trim() ?: return null
    return matched.takeIf { isValidOrbitPairingUri(it, allowDeviceLink = false) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PairQrSheet(
    localDaemonAvailable: Boolean,
    lastError: String?,
    onPairUri: (String) -> Unit,
    onDiscoverLocal: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val haptics = rememberOrbitHaptics()
    val keyboardController = LocalSoftwareKeyboardController.current
    val uriFocusRequester = remember { FocusRequester() }
    val uriFieldInteraction = remember { MutableInteractionSource() }
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    var hasCameraPermission by remember {
        mutableStateOf(
            ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
                PackageManager.PERMISSION_GRANTED
        )
    }
    var scannerExpanded by remember { mutableStateOf(hasCameraPermission) }
    var torchEnabled by remember { mutableStateOf(false) }
    var torchAvailable by remember { mutableStateOf(false) }
    var manualUri by remember { mutableStateOf("") }
    var localValidationError by remember { mutableStateOf<String?>(null) }
    var clipboardPairUri by remember { mutableStateOf<String?>(null) }

    // AndroidX Lifecycle delivers ON_RESUME upon registration when already resumed,
    // avoiding duplicate clipboard reads on sheet launch.
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                clipboardPairUri = extractOrbitPairUriFromClipboard(context)
            } else if (event == Lifecycle.Event.ON_PAUSE) {
                torchEnabled = false
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val permissionLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestPermission(),
    ) { granted ->
        hasCameraPermission = granted
        scannerExpanded = granted
        if (!granted) {
            torchEnabled = false
            torchAvailable = false
        }
    }

    fun submitManualUri() {
        val raw = manualUri.trim()
        if (raw.isEmpty()) return
        val extracted = OrbitManualPairUriPattern.find(raw)?.value?.trim() ?: raw
        if (!isValidOrbitPairingUri(extracted, allowDeviceLink = true)) {
            haptics.perform(OrbitHapticTier.WARNING)
            localValidationError = "Enter a valid orbit://pair/... URI"
            return
        }
        localValidationError = null
        keyboardController?.hide()
        haptics.perform(OrbitHapticTier.ACTION)
        onPairUri(extracted)
    }

    val subtitleText = remember(colors.fgPrimary, colors.subtleFill) {
        buildAnnotatedString {
            append("Run ")
            withStyle(
                SpanStyle(
                    fontFamily = FontFamily.Monospace,
                    fontWeight = FontWeight.Medium,
                    color = colors.fgPrimary,
                    background = colors.subtleFill,
                ),
            ) {
                append("orbit pair")
            }
            append(" on your workstation or devbox to generate an encrypted Noise NK pairing QR code.")
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .imePadding()
                .navigationBarsPadding()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.sm),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Text(
                    text = stringResource(R.string.nav_pair_host),
                    style = typography.title,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                OrbitSheetCloseButton(onClick = onDismiss)
            }
            Text(
                text = subtitleText,
                style = typography.subhead,
                color = colors.fgSecondary,
            )

            // 1-Tap Clipboard Pairing Banner when clipboard holds a valid `orbit://pair/...` URI
            clipboardPairUri?.let { detectedUri ->
                val bannerShape = RoundedCornerShape(OrbitSpacing.md)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 56.dp)
                        .clip(bannerShape)
                        .background(colors.elevated, bannerShape)
                        .border(OrbitSpacing.hairline, colors.primary.copy(alpha = 0.55f), bannerShape)
                        .semantics(mergeDescendants = true) {}
                        .clickable(role = Role.Button) {
                            localValidationError = null
                            haptics.perform(OrbitHapticTier.ACTION)
                            onPairUri(detectedUri)
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    Box(
                        modifier = Modifier
                            .size(36.dp)
                            .background(colors.primary, RoundedCornerShape(OrbitSpacing.sm)),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = Icons.Outlined.ContentPaste,
                            contentDescription = null,
                            tint = colors.onPrimary,
                            modifier = Modifier.size(OrbitSpacing.iconMd),
                        )
                    }
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = "Pair from Clipboard",
                            style = typography.bodySemiBold,
                            color = colors.primary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Text(
                            text = detectedUri,
                            style = typography.code,
                            color = colors.fgSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.MiddleEllipsis,
                        )
                    }
                    Box(
                        modifier = Modifier
                            .background(colors.primary, RoundedCornerShape(OrbitSpacing.sm))
                            .padding(horizontal = OrbitSpacing.md, vertical = 6.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = "Pair",
                            style = typography.subheadSemiBold,
                            color = colors.onPrimary,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                }
            }

            // CameraX + ZXing Offline QR Viewfinder
            if (scannerExpanded && hasCameraPermission) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(240.dp)
                        .clip(RoundedCornerShape(OrbitSpacing.lg))
                        .background(Color.Black, RoundedCornerShape(OrbitSpacing.lg))
                        .border(OrbitSpacing.hairline, colors.hairline, RoundedCornerShape(OrbitSpacing.lg)),
                ) {
                    ZxingCameraPreview(
                        onQrDecoded = { decoded ->
                            localValidationError = null
                            haptics.perform(OrbitHapticTier.SUCCESS)
                            onPairUri(decoded)
                        },
                        torchEnabled = torchEnabled,
                        onTorchAvailabilityChanged = { available ->
                            torchAvailable = available
                            if (!available) torchEnabled = false
                        },
                    )
                    // Framing Reticle
                    Box(
                        modifier = Modifier
                            .size(164.dp)
                            .align(Alignment.Center)
                            .border(1.5.dp, Color.White.copy(alpha = 0.72f), RoundedCornerShape(OrbitSpacing.lg)),
                    )
                    if (torchAvailable) {
                        IconButton(
                            onClick = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                torchEnabled = !torchEnabled
                            },
                            modifier = Modifier
                                .align(Alignment.TopStart)
                                .padding(OrbitSpacing.xs)
                                .size(OrbitSpacing.touchTarget),
                        ) {
                            Box(
                                modifier = Modifier
                                    .size(36.dp)
                                    .clip(CircleShape)
                                    .background(Color(0x99000000), CircleShape),
                                contentAlignment = Alignment.Center,
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.Zap,
                                    contentDescription = if (torchEnabled) "Turn off flashlight" else "Turn on flashlight",
                                    tint = if (torchEnabled) colors.warning else Color.White,
                                    size = 16.dp,
                                )
                            }
                        }
                    }
                    IconButton(
                        onClick = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            torchEnabled = false
                            scannerExpanded = false
                        },
                        modifier = Modifier
                            .align(Alignment.TopEnd)
                            .padding(OrbitSpacing.xs)
                            .size(OrbitSpacing.touchTarget),
                    ) {
                        Box(
                            modifier = Modifier
                                .size(36.dp)
                                .clip(CircleShape)
                                .background(Color(0x99000000), CircleShape),
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.X,
                                contentDescription = "Hide QR scanner",
                                tint = Color.White,
                                size = 16.dp,
                            )
                        }
                    }
                    Text(
                        text = "Scan QR Code",
                        style = typography.metaMedium,
                        color = Color.White,
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .padding(bottom = OrbitSpacing.sm)
                            .background(Color(0x99000000), RoundedCornerShape(OrbitSpacing.sm))
                            .padding(horizontal = OrbitSpacing.sm, vertical = OrbitSpacing.xs),
                    )
                }
            } else {
                val btnShape = RoundedCornerShape(OrbitSpacing.md)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(btnShape)
                        .background(colors.elevated, btnShape)
                        .border(OrbitSpacing.hairline, colors.hairline, btnShape)
                        .semantics(mergeDescendants = true) {}
                        .clickable(role = Role.Button) {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            if (hasCameraPermission) {
                                scannerExpanded = true
                            } else {
                                permissionLauncher.launch(Manifest.permission.CAMERA)
                            }
                        }
                        .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = if (hasCameraPermission) OrbitLucideIcons.QrCode else OrbitLucideIcons.Camera,
                        contentDescription = null,
                        tint = colors.primary,
                        size = OrbitSpacing.iconMd,
                    )
                    Spacer(modifier = Modifier.size(OrbitSpacing.sm))
                    Text(
                        text = "Scan QR Code",
                        style = typography.bodySemiBold,
                        color = colors.primary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)

            // Paste `orbit://pair/...` Fallback
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "Pairing URI",
                    style = typography.subheadSemiBold,
                    color = colors.fgSecondary,
                )
                TextButton(
                    onClick = {
                        val clip = readClipboardPlainText(context)
                        if (clip != null) {
                            manualUri = OrbitManualPairUriPattern.find(clip)?.value?.trim() ?: clip
                            localValidationError = null
                            haptics.perform(OrbitHapticTier.SELECTION)
                        }
                    },
                    contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                ) {
                    Icon(
                        imageVector = Icons.Outlined.ContentPaste,
                        contentDescription = null,
                        tint = colors.primary,
                        modifier = Modifier.size(OrbitSpacing.iconSm),
                    )
                    Spacer(modifier = Modifier.size(OrbitSpacing.xs))
                    Text(
                        text = "Paste",
                        style = typography.metaSemiBold,
                        color = colors.primary,
                    )
                }
            }

            val inputShape = RoundedCornerShape(OrbitSpacing.md)
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = OrbitSpacing.touchTarget)
                    .clip(inputShape)
                    .background(colors.elevated, inputShape)
                    .border(OrbitSpacing.hairline, colors.borderDefault, inputShape)
                    .clickable(
                        interactionSource = uriFieldInteraction,
                        indication = null,
                    ) {
                        uriFocusRequester.requestFocus()
                    }
                    .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.md),
                contentAlignment = Alignment.CenterStart,
            ) {
                if (manualUri.isEmpty()) {
                    Text(
                        text = "orbit://pair/...",
                        style = typography.code,
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                BasicTextField(
                    value = manualUri,
                    onValueChange = {
                        manualUri = it
                        if (localValidationError != null) localValidationError = null
                    },
                    textStyle = typography.code.copy(color = colors.fgPrimary),
                    cursorBrush = SolidColor(colors.primary),
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(
                        keyboardType = KeyboardType.Uri,
                        autoCorrectEnabled = false,
                        imeAction = ImeAction.Done,
                    ),
                    keyboardActions = KeyboardActions(
                        onDone = {
                            keyboardController?.hide()
                            submitManualUri()
                        },
                    ),
                    modifier = Modifier
                        .fillMaxWidth()
                        .focusRequester(uriFocusRequester),
                )
            }

            (localValidationError ?: lastError)?.let { err ->
                Text(
                    text = err,
                    style = typography.meta,
                    color = colors.dangerRemoved,
                )
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                if (localDaemonAvailable) {
                    val secShape = RoundedCornerShape(OrbitSpacing.md)
                    Box(
                        modifier = Modifier
                            .heightIn(min = OrbitSpacing.touchTarget)
                            .clip(secShape)
                            .background(colors.elevated, secShape)
                            .border(OrbitSpacing.hairline, colors.hairline, secShape)
                            .clickable(role = Role.Button) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                onDiscoverLocal()
                            }
                            .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = "Local Host",
                            style = typography.subheadMedium,
                            color = colors.fgPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }

                val canPair = manualUri.trim().isNotEmpty()
                val priShape = RoundedCornerShape(OrbitSpacing.md)
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(priShape)
                        .background(if (canPair) colors.primary else colors.subtleFill, priShape)
                        .clickable(enabled = canPair, role = Role.Button) {
                            submitManualUri()
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(R.string.nav_pair_host),
                        style = typography.bodySemiBold,
                        color = if (canPair) colors.onPrimary else colors.fgMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            Spacer(modifier = Modifier.height(OrbitSpacing.xs))
        }
    }
}

@Composable
internal fun ZxingCameraPreview(
    accepts: (String) -> Boolean = { raw ->
        val action = OrbitPushRouter.parseDeepLink(raw)
        action is OrbitDeepLinkAction.PairHost ||
            action is OrbitDeepLinkAction.ImportDeviceLink
    },
    onQrDecoded: (String) -> Unit,
    torchEnabled: Boolean = false,
    onTorchAvailabilityChanged: (Boolean) -> Unit = {},
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val currentAccepts by rememberUpdatedState(accepts)
    val currentOnQrDecoded by rememberUpdatedState(onQrDecoded)
    val currentTorchEnabled by rememberUpdatedState(torchEnabled)
    val currentOnTorchAvailabilityChanged by rememberUpdatedState(onTorchAvailabilityChanged)
    val decodedOnce = remember { AtomicBoolean(false) }
    var activeCamera by remember { mutableStateOf<Camera?>(null) }

    val previewView = remember(context) {
        PreviewView(context).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FILL_CENTER
        }
    }

    LaunchedEffect(activeCamera, torchEnabled) {
        val cam = activeCamera ?: return@LaunchedEffect
        if (cam.cameraInfo.hasFlashUnit()) {
            runCatching { cam.cameraControl.enableTorch(torchEnabled) }
        }
    }

    DisposableEffect(lifecycleOwner) {
        val cameraProviderFuture = ProcessCameraProvider.getInstance(context)
        val mainExecutor = ContextCompat.getMainExecutor(context)
        val analysisExecutor = Executors.newSingleThreadExecutor()
        val disposed = AtomicBoolean(false)
        var boundAnalysis: ImageAnalysis? = null
        var boundCamera: Camera? = null

        val listener = Runnable {
            if (disposed.get() || analysisExecutor.isShutdown) return@Runnable
            val provider = runCatching { cameraProviderFuture.get() }.getOrNull() ?: return@Runnable
            if (disposed.get() || analysisExecutor.isShutdown) {
                runCatching { provider.unbindAll() }
                return@Runnable
            }
            val preview = Preview.Builder().build().also {
                it.surfaceProvider = previewView.surfaceProvider
            }

            val reader = QRCodeReader()
            val hints = EnumMap<DecodeHintType, Any>(DecodeHintType::class.java).apply {
                put(DecodeHintType.POSSIBLE_FORMATS, listOf(BarcodeFormat.QR_CODE))
                put(DecodeHintType.TRY_HARDER, true)
            }
            // Analyzer-owned single-thread state: zero per-frame Y-plane allocation + throttled alternating polarity.
            var reusableYBuffer = ByteArray(0)
            var lastDecodeAtMs = 0L
            var decodeInvertedNext = false

            val analysis = ImageAnalysis.Builder()
                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                .build()
                .also { imageAnalysis ->
                    if (!disposed.get() && !analysisExecutor.isShutdown) {
                        imageAnalysis.setAnalyzer(analysisExecutor) { imageProxy ->
                            try {
                                if (!disposed.get() && !decodedOnce.get()) {
                                    val nowMs = SystemClock.elapsedRealtime()
                                    if (nowMs - lastDecodeAtMs >= QR_DECODE_THROTTLE_MS) {
                                        lastDecodeAtMs = nowMs
                                        val neededSize = imageProxy.width * imageProxy.height
                                        if (neededSize > 0 && reusableYBuffer.size < neededSize) {
                                            reusableYBuffer = ByteArray(neededSize)
                                        }
                                        val tryInverted = decodeInvertedNext
                                        decodeInvertedNext = !decodeInvertedNext
                                        val resultText = decodeOrbitQrFromImageProxy(
                                            imageProxy = imageProxy,
                                            yBytes = reusableYBuffer,
                                            reader = reader,
                                            hints = hints,
                                            inverted = tryInverted,
                                        )
                                        if (
                                            resultText != null &&
                                            currentAccepts(resultText) &&
                                            decodedOnce.compareAndSet(false, true)
                                        ) {
                                            mainExecutor.execute {
                                                if (!disposed.get()) {
                                                    currentOnQrDecoded(resultText)
                                                }
                                            }
                                        }
                                    }
                                }
                            } finally {
                                imageProxy.close()
                            }
                        }
                    }
                }
            boundAnalysis = analysis

            runCatching {
                provider.unbindAll()
                if (!disposed.get()) {
                    val camera = provider.bindToLifecycle(
                        lifecycleOwner,
                        CameraSelector.DEFAULT_BACK_CAMERA,
                        preview,
                        analysis,
                    )
                    boundCamera = camera
                    activeCamera = camera
                    val hasFlash = camera.cameraInfo.hasFlashUnit()
                    currentOnTorchAvailabilityChanged(hasFlash)
                    if (hasFlash && currentTorchEnabled) {
                        camera.cameraControl.enableTorch(true)
                    }
                }
            }
        }

        cameraProviderFuture.addListener(listener, mainExecutor)

        onDispose {
            disposed.set(true)
            runCatching { boundAnalysis?.clearAnalyzer() }
            boundAnalysis = null
            runCatching { boundCamera?.cameraControl?.enableTorch(false) }
            boundCamera = null
            activeCamera = null
            currentOnTorchAvailabilityChanged(false)
            runCatching {
                if (cameraProviderFuture.isDone) {
                    cameraProviderFuture.get().unbindAll()
                }
            }
            analysisExecutor.shutdown()
        }
    }

    AndroidView(
        factory = { previewView },
        modifier = Modifier.fillMaxSize(),
    )
}

private fun decodeOrbitQrFromImageProxy(
    imageProxy: ImageProxy,
    yBytes: ByteArray,
    reader: QRCodeReader,
    hints: Map<DecodeHintType, Any>,
    inverted: Boolean,
): String? {
    val plane = imageProxy.planes.firstOrNull() ?: return null
    val width = imageProxy.width
    val height = imageProxy.height
    val requiredSize = width * height
    if (width <= 0 || height <= 0 || yBytes.size < requiredSize) return null

    val buffer = plane.buffer
    buffer.rewind()
    val rowStride = plane.rowStride

    if (rowStride == width) {
        val count = minOf(buffer.remaining(), requiredSize)
        buffer.get(yBytes, 0, count)
    } else {
        for (row in 0 until height) {
            val pos = row * rowStride
            if (pos + width <= buffer.limit()) {
                buffer.position(pos)
                buffer.get(yBytes, row * width, width)
            }
        }
    }

    val baseSource = PlanarYUVLuminanceSource(
        yBytes,
        width,
        height,
        0,
        0,
        width,
        height,
        false,
    )
    val luminance = if (inverted) baseSource.invert() else baseSource
    return try {
        reader.decode(BinaryBitmap(HybridBinarizer(luminance)), hints).text
    } catch (_: Exception) {
        null
    } finally {
        reader.reset()
    }
}
