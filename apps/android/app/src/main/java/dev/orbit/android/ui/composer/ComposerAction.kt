package dev.orbit.android.ui.composer

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerInputChange
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import dev.orbit.android.R
import dev.orbit.android.store.ComposerActionReducer
import dev.orbit.android.store.ComposerRightActionState
import dev.orbit.android.ui.theme.OrbitCompactDropdownMenu
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuDivider
import dev.orbit.android.ui.theme.OrbitMenuOptionRow
import dev.orbit.android.ui.theme.OrbitMenuSectionHeader
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import uniffi.orbit_ffi_uniffi.FfiActiveTurnBehavior

internal const val COMPOSER_LONG_PRESS_DURATION_MS = 300L

enum class VoiceNavigation(val phrase: Int) {
    OVERVIEW(R.string.voice_open_overview),
    SEARCH(R.string.voice_open_search);

    companion object {
        fun fromTranscript(text: String, phraseFor: (VoiceNavigation) -> String): VoiceNavigation? {
            val phrase = text.trim().trimEnd('.', '。')
            return entries.firstOrNull { phrase.equals(phraseFor(it), ignoreCase = true) }
        }
    }
}

internal fun isBenignSpeechError(error: Int): Boolean =
    error == SpeechRecognizer.ERROR_NO_MATCH ||
        error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT ||
        error == SpeechRecognizer.ERROR_CLIENT

/**
 * Single stationary circular composer right action (`32.dp` visual circle inside `48.dp` touch target).
 *
 * Parity contract with Desktop & HarmonyOS (`H-22`, `H-31`, `H-32`):
 * - `RECORDING_STOP` (`voice_stop`): red circle with white rounded square `■`.
 * - `STOP` (`stop`, busy + empty draft): recessed surface circle with `11.dp` danger-red rounded square `■`.
 * - `QUEUE` (`send_busy`, busy + draft): primary circle with `↑` (`OrbitLucideIcons.ArrowUp`);
 *   short tap dispatches using active delivery behavior (forced to `QUEUE` while awaiting permission/question),
 *   and **`300ms` long-press** opens the compact delivery & stop-generation menu.
 * - `SEND` (`send_idle`, idle + draft): primary circle with `↑`.
 * - `VOICE` (`voice_idle`, idle + empty draft): subtle surface circle with `OrbitLucideIcons.Mic`.
 *
 * Recognition supplies an editable draft. Sending always requires a separate user gesture.
 */
@Composable
internal fun ComposerAction(
    hasDraft: Boolean,
    running: Boolean,
    enabled: Boolean,
    onDictated: (String) -> Unit,
    onListening: (Boolean) -> Unit,
    onSubmit: () -> Unit,
    onInterrupt: () -> Unit,
    onNavigate: (VoiceNavigation) -> Unit,
    isAwaitingPermission: Boolean = false,
    activeBehavior: FfiActiveTurnBehavior = FfiActiveTurnBehavior.QUEUE,
    onSubmitWithBehavior: ((FfiActiveTurnBehavior) -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val haptics = LocalHapticFeedback.current

    val navigate by rememberUpdatedState(onNavigate)
    val dictated by rememberUpdatedState(onDictated)
    val listening by rememberUpdatedState(onListening)
    val latestOnSubmit by rememberUpdatedState(onSubmit)
    val latestOnInterrupt by rememberUpdatedState(onInterrupt)
    val latestOnSubmitWithBehavior by rememberUpdatedState(onSubmitWithBehavior)

    var session by remember { mutableStateOf<SpeechRecognizer?>(null) }
    var recording by remember { mutableStateOf(false) }
    var deliveryMenuExpanded by remember { mutableStateOf(false) }

    val isAgentBusy = running || isAwaitingPermission

    fun finish() {
        val previous = session
        session = null
        previous?.destroy()
        recording = false
        listening(false)
    }

    fun unavailable() {
        Toast.makeText(context, R.string.composer_voice_unavailable, Toast.LENGTH_SHORT).show()
    }

    fun start() {
        if (session != null || !owner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))
            return
        if (!SpeechRecognizer.isRecognitionAvailable(context)) {
            unavailable()
            return
        }
        try {
            val recognizer = SpeechRecognizer.createSpeechRecognizer(context)
            session = recognizer
            recognizer.setRecognitionListener(
                object : RecognitionListener {
                    override fun onReadyForSpeech(params: Bundle?) {
                        if (session === recognizer) {
                            recording = true
                            listening(true)
                        }
                    }

                    override fun onResults(results: Bundle?) {
                        if (session !== recognizer) return
                        finish()
                        results
                            ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                            ?.firstOrNull()
                            ?.trim()
                            ?.takeIf(String::isNotEmpty)
                            ?.let { text ->
                                val command =
                                    VoiceNavigation.fromTranscript(text) {
                                        context.getString(it.phrase)
                                    }
                                if (command != null) navigate(command) else dictated(text)
                            }
                    }

                    override fun onEndOfSpeech() {
                        if (session === recognizer) {
                            recording = false
                            listening(false)
                        }
                    }

                    override fun onError(error: Int) {
                        if (session === recognizer) {
                            finish()
                            if (!isBenignSpeechError(error)) {
                                unavailable()
                            }
                        }
                    }

                    override fun onBeginningOfSpeech() = Unit

                    override fun onRmsChanged(rmsdB: Float) = Unit

                    override fun onBufferReceived(buffer: ByteArray?) = Unit

                    override fun onPartialResults(partialResults: Bundle?) = Unit

                    override fun onEvent(eventType: Int, params: Bundle?) = Unit
                }
            )
            recognizer.startListening(
                Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(
                        RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                        RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
                    )
                }
            )
        } catch (_: RuntimeException) {
            finish()
            unavailable()
        }
    }

    // Auto-cancel any active/pending speech session as soon as the user starts typing or agent runs
    LaunchedEffect(hasDraft, isAgentBusy) {
        if ((hasDraft || isAgentBusy) && session != null) {
            finish()
        }
    }

    val permission =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (granted && enabled && !hasDraft && !isAgentBusy) start()
            else if (!granted)
                Toast.makeText(
                        context,
                        R.string.composer_voice_permission_denied,
                        Toast.LENGTH_SHORT,
                    )
                    .show()
        }

    DisposableEffect(owner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) finish()
        }
        owner.lifecycle.addObserver(observer)
        onDispose {
            owner.lifecycle.removeObserver(observer)
            finish()
        }
    }

    val voiceSessionActive = session != null
    val action = ComposerActionReducer.resolve(voiceSessionActive, isAgentBusy, hasDraft)
    val effectiveBehavior = if (isAwaitingPermission) FfiActiveTurnBehavior.QUEUE else activeBehavior
    val supportsDeliveryMenu = action == ComposerRightActionState.QUEUE && onSubmitWithBehavior != null

    LaunchedEffect(action) {
        if (action != ComposerRightActionState.QUEUE) {
            deliveryMenuExpanded = false
        }
    }

    val actionLabelRes = when (action) {
        ComposerRightActionState.VOICE -> R.string.composer_voice_start
        ComposerRightActionState.RECORDING_STOP ->
            if (recording) R.string.composer_voice_stop else R.string.composer_voice_cancel
        ComposerRightActionState.STOP -> R.string.composer_stop
        ComposerRightActionState.QUEUE -> R.string.composer_queue
        ComposerRightActionState.SEND -> R.string.composer_send
    }
    val actionLabel = stringResource(actionLabelRes)
    val longPressA11y = stringResource(R.string.composer_delivery_long_press_a11y)

    fun performShortTap() {
        if (!enabled) return
        when (action) {
            ComposerRightActionState.VOICE -> {
                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                if (
                    ContextCompat.checkSelfPermission(
                        context,
                        Manifest.permission.RECORD_AUDIO,
                    ) == PackageManager.PERMISSION_GRANTED
                ) {
                    start()
                } else {
                    permission.launch(Manifest.permission.RECORD_AUDIO)
                }
            }
            ComposerRightActionState.RECORDING_STOP -> {
                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                if (recording) {
                    recording = false
                    listening(false)
                    runCatching { session?.stopListening() }.onFailure { finish() }
                } else {
                    finish()
                }
            }
            ComposerRightActionState.STOP -> {
                haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                latestOnInterrupt()
            }
            ComposerRightActionState.QUEUE -> {
                if (deliveryMenuExpanded) return
                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                val behaviorSubmit = latestOnSubmitWithBehavior
                if (behaviorSubmit != null) {
                    behaviorSubmit(effectiveBehavior)
                } else {
                    latestOnSubmit()
                }
            }
            ComposerRightActionState.SEND -> {
                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                latestOnSubmit()
            }
        }
    }

    val latestPerformShortTap by rememberUpdatedState<() -> Unit> { performShortTap() }
    val latestTriggerLongPress by rememberUpdatedState<() -> Unit> {
        if (enabled && supportsDeliveryMenu) {
            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
            deliveryMenuExpanded = true
        }
    }

    Box(contentAlignment = Alignment.Center) {
        val touchModifier = if (supportsDeliveryMenu) {
            Modifier
                .minimumInteractiveComponentSize()
                .size(48.dp)
                .clip(CircleShape)
                .pointerInput(enabled, supportsDeliveryMenu) {
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false)
                        if (!enabled) return@awaitEachGesture
                        val touchSlop = viewConfiguration.touchSlop
                        var cancelled = false
                        var upChange: PointerInputChange? = null

                        val completedBeforeTimeout = withTimeoutOrNull(COMPOSER_LONG_PRESS_DURATION_MS) {
                            while (true) {
                                val event = awaitPointerEvent()
                                val change = event.changes.firstOrNull { it.id == down.id }
                                if (change == null) {
                                    cancelled = true
                                    break
                                }
                                if (!change.pressed) {
                                    if (change.isConsumed) {
                                        cancelled = true
                                    } else {
                                        upChange = change
                                    }
                                    break
                                }
                                if (
                                    change.isConsumed ||
                                    (change.position - down.position).getDistance() > touchSlop
                                ) {
                                    cancelled = true
                                    break
                                }
                            }
                            Unit
                        }

                        if (completedBeforeTimeout == null && !cancelled) {
                            latestTriggerLongPress()
                            waitForUpOrCancellation()
                        } else if (!cancelled && upChange != null) {
                            upChange?.consume()
                            latestPerformShortTap()
                        }
                    }
                }
                .semantics(mergeDescendants = true) {
                    contentDescription = actionLabel
                    role = Role.Button
                    onClick(label = actionLabel) {
                        latestPerformShortTap()
                        true
                    }
                    onLongClick(label = longPressA11y) {
                        latestTriggerLongPress()
                        true
                    }
                }
        } else {
            Modifier
                .minimumInteractiveComponentSize()
                .size(48.dp)
                .clip(CircleShape)
                .clickable(
                    enabled = enabled,
                    role = Role.Button,
                    onClickLabel = actionLabel,
                    onClick = { latestPerformShortTap() },
                )
                .semantics(mergeDescendants = true) {
                    contentDescription = actionLabel
                    role = Role.Button
                }
        }

        Box(
            modifier = touchModifier,
            contentAlignment = Alignment.Center,
        ) {
            // Strictly ONE stationary 32.dp circular control inside the 48.dp hit target
            when (action) {
                ComposerRightActionState.RECORDING_STOP -> {
                    Box(
                        modifier = Modifier
                            .size(32.dp)
                            .clip(CircleShape)
                            .background(colors.dangerRemoved, CircleShape),
                        contentAlignment = Alignment.Center,
                    ) {
                        Box(
                            modifier = Modifier
                                .size(10.dp)
                                .clip(RoundedCornerShape(2.5.dp))
                                .background(Color.White, RoundedCornerShape(2.5.dp)),
                        )
                    }
                }

                ComposerRightActionState.STOP -> {
                    Box(
                        modifier = Modifier
                            .size(32.dp)
                            .clip(CircleShape)
                            .background(colors.subtleFill, CircleShape)
                            .border(OrbitSpacing.hairline, colors.hairline, CircleShape),
                        contentAlignment = Alignment.Center,
                    ) {
                        Box(
                            modifier = Modifier
                                .size(11.dp)
                                .clip(RoundedCornerShape(2.5.dp))
                                .background(colors.dangerRemoved, RoundedCornerShape(2.5.dp)),
                        )
                    }
                }

                ComposerRightActionState.QUEUE, ComposerRightActionState.SEND -> {
                    Box(
                        modifier = Modifier
                            .size(32.dp)
                            .clip(CircleShape)
                            .background(
                                if (enabled) colors.primary else colors.subtleFill,
                                CircleShape,
                            ),
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.ArrowUp,
                            contentDescription = null,
                            tint = if (enabled) colors.onPrimary else colors.fgMuted,
                            size = 16.dp,
                        )
                    }
                }

                ComposerRightActionState.VOICE -> {
                    Box(
                        modifier = Modifier
                            .size(32.dp)
                            .clip(CircleShape)
                            .background(colors.subtleFill, CircleShape)
                            .border(OrbitSpacing.hairline, colors.hairline, CircleShape),
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Mic,
                            contentDescription = null,
                            tint = if (enabled) colors.fgPrimary else colors.fgMuted,
                            size = 15.dp,
                        )
                    }
                }
            }
        }

        // 300ms Long-Press Delivery & Stop Generation Menu (send_busy only)
        if (supportsDeliveryMenu) {
            OrbitCompactDropdownMenu(
                expanded = deliveryMenuExpanded,
                onDismissRequest = { deliveryMenuExpanded = false },
                width = 276.dp,
            ) {
                OrbitMenuSectionHeader(
                    title = stringResource(
                        if (isAwaitingPermission) R.string.composer_delivery_waiting_queue
                        else R.string.composer_delivery_header
                    ),
                )

                OrbitMenuOptionRow(
                    title = stringResource(R.string.composer_delivery_queue_title),
                    subtitle = stringResource(R.string.composer_delivery_queue_hint),
                    selected = effectiveBehavior == FfiActiveTurnBehavior.QUEUE,
                    leading = {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.ArrowUpToLine,
                            contentDescription = null,
                            tint = if (effectiveBehavior == FfiActiveTurnBehavior.QUEUE) {
                                colors.fgPrimary
                            } else {
                                colors.fgSecondary
                            },
                            size = 15.dp,
                        )
                    },
                    onClick = {
                        deliveryMenuExpanded = false
                        latestOnSubmitWithBehavior?.invoke(FfiActiveTurnBehavior.QUEUE)
                    },
                )

                if (!isAwaitingPermission) {
                    OrbitMenuOptionRow(
                        title = stringResource(R.string.composer_delivery_steer_title),
                        subtitle = stringResource(R.string.composer_delivery_steer_hint),
                        selected = effectiveBehavior == FfiActiveTurnBehavior.STEER,
                        leading = {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.ArrowRight,
                                contentDescription = null,
                                tint = if (effectiveBehavior == FfiActiveTurnBehavior.STEER) {
                                    colors.fgPrimary
                                } else {
                                    colors.fgSecondary
                                },
                                size = 15.dp,
                            )
                        },
                        onClick = {
                            deliveryMenuExpanded = false
                            latestOnSubmitWithBehavior?.invoke(FfiActiveTurnBehavior.STEER)
                        },
                    )

                    OrbitMenuOptionRow(
                        title = stringResource(R.string.composer_delivery_interrupt_title),
                        subtitle = stringResource(R.string.composer_delivery_interrupt_hint),
                        selected = effectiveBehavior == FfiActiveTurnBehavior.INTERRUPT,
                        leading = {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Zap,
                                contentDescription = null,
                                tint = colors.warning,
                                size = 15.dp,
                            )
                        },
                        onClick = {
                            deliveryMenuExpanded = false
                            latestOnSubmitWithBehavior?.invoke(FfiActiveTurnBehavior.INTERRUPT)
                        },
                    )
                }

                if (running) {
                    OrbitMenuDivider()
                    ComposerMenuDestructiveRow(
                        title = stringResource(R.string.composer_delivery_stop_only),
                        subtitle = stringResource(R.string.composer_delivery_stop_only_hint),
                        iconRes = OrbitLucideIcons.CircleStop,
                        onClick = {
                            deliveryMenuExpanded = false
                            latestOnInterrupt()
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun ComposerMenuDestructiveRow(
    title: String,
    subtitle: String,
    iconRes: Int,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current
    val rowShape = RoundedCornerShape(10.dp)

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 8.dp)
            .clip(rowShape)
            .clickable {
                haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                onClick()
            }
            .heightIn(min = 46.dp)
            .padding(horizontal = 10.dp, vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier.size(18.dp),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = iconRes,
                contentDescription = null,
                tint = colors.dangerRemoved,
                size = 16.dp,
            )
        }
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(1.dp),
        ) {
            Text(
                text = title,
                style = typography.subheadMedium,
                color = colors.dangerRemoved,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = subtitle,
                style = typography.meta,
                color = colors.fgMuted,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}
